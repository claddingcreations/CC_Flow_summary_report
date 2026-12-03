-- Order service v0.2 (3 Dec 2026): the order trail and the request log.
--
--   cc_service.order_events  one row per step of every call the order service
--                            makes (who, what, which order, result, detail).
--                            Read it by Order ID: the whole life of an order.
--   cc_service.requests      one row per write request (create_order,
--                            release_order, record_event). A program sends a
--                            request_id with every write; sending the same
--                            request again (a retry after a network drop) gets
--                            the first answer back and writes nothing new.
--
-- Nothing outside the order service can read or write these: the cc_service
-- schema is not exposed to the website, and the functions below can only be
-- called with the service key (service_role). Idempotent: safe to run twice.

CREATE SCHEMA IF NOT EXISTS cc_service;
REVOKE ALL ON SCHEMA cc_service FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS cc_service.requests (
  request_id   text PRIMARY KEY CHECK (request_id ~ '^[A-Za-z0-9._:-]{8,80}$'),
  program      text NOT NULL,
  action       text NOT NULL,
  order_id     text,
  payload_hash text NOT NULL CHECK (payload_hash ~ '^[0-9a-f]{64}$'),
  status       text NOT NULL CHECK (status IN ('running', 'done', 'failed')),
  response     jsonb,
  attempts     integer NOT NULL DEFAULT 1,
  created_at   timestamptz NOT NULL DEFAULT now(),
  finished_at  timestamptz
);
CREATE INDEX IF NOT EXISTS requests_order_idx ON cc_service.requests (order_id, action);

CREATE TABLE IF NOT EXISTS cc_service.order_events (
  event_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at         timestamptz NOT NULL DEFAULT clock_timestamp(),
  program    text NOT NULL,
  action     text NOT NULL,
  order_id   text,
  request_id text,
  step       text NOT NULL,
  result     text NOT NULL CHECK (result IN ('ok', 'refused', 'error', 'undone', 'dry_run', 'replay')),
  detail     jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX IF NOT EXISTS order_events_order_idx ON cc_service.order_events (order_id, at);
CREATE INDEX IF NOT EXISTS order_events_request_idx ON cc_service.order_events (request_id);

ALTER TABLE cc_service.requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE cc_service.order_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cc_service.requests, cc_service.order_events FROM PUBLIC, anon, authenticated;

-- Start a write request. Answers one of:
--   {"state":"new"}                      go ahead (first time, or a retry of a request that failed and was undone)
--   {"state":"done","response":{...}}    already done: send this answer back, write nothing
--   {"state":"running"}                  the same request is still running
--   {"state":"mismatch"}                 this request_id was used for a different request
CREATE OR REPLACE FUNCTION public.order_service_begin_request(
  p_request_id text, p_program text, p_action text, p_order_id text, p_payload_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r cc_service.requests%ROWTYPE;
BEGIN
  INSERT INTO cc_service.requests (request_id, program, action, order_id, payload_hash, status)
  VALUES (p_request_id, p_program, p_action, p_order_id, p_payload_hash, 'running')
  ON CONFLICT (request_id) DO NOTHING;
  IF FOUND THEN
    RETURN jsonb_build_object('state', 'new');
  END IF;

  SELECT * INTO r FROM cc_service.requests WHERE request_id = p_request_id FOR UPDATE;
  IF r.program IS DISTINCT FROM p_program OR r.action IS DISTINCT FROM p_action
     OR r.payload_hash IS DISTINCT FROM p_payload_hash THEN
    RETURN jsonb_build_object('state', 'mismatch');
  END IF;
  IF r.status = 'done' THEN
    RETURN jsonb_build_object('state', 'done', 'response', r.response);
  END IF;
  IF r.status = 'running' THEN
    RETURN jsonb_build_object('state', 'running', 'since', r.created_at);
  END IF;
  -- failed (and undone): allow another attempt
  UPDATE cc_service.requests
     SET status = 'running', attempts = attempts + 1, response = NULL, finished_at = NULL
   WHERE request_id = p_request_id;
  RETURN jsonb_build_object('state', 'new', 'attempt', r.attempts + 1);
END;
$$;

CREATE OR REPLACE FUNCTION public.order_service_finish_request(
  p_request_id text, p_status text, p_response jsonb)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE cc_service.requests
     SET status = p_status, response = p_response, finished_at = now()
   WHERE request_id = p_request_id AND p_status IN ('done', 'failed');
$$;

-- Add trail rows: p_events is a JSON list of
--   {"program","action","order_id","request_id","step","result","detail"}
CREATE OR REPLACE FUNCTION public.order_service_log(p_events jsonb)
RETURNS integer
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH ins AS (
    INSERT INTO cc_service.order_events (program, action, order_id, request_id, step, result, detail)
    SELECT e.program, e.action, NULLIF(e.order_id, ''), NULLIF(e.request_id, ''), e.step, e.result,
           COALESCE(e.detail, '{}'::jsonb)
      FROM jsonb_to_recordset(p_events) AS e(program text, action text, order_id text, request_id text,
                                             step text, result text, detail jsonb)
    RETURNING 1
  )
  SELECT count(*)::integer FROM ins;
$$;

-- The trail of one order, oldest first.
CREATE OR REPLACE FUNCTION public.order_service_trail(p_order_id text, p_limit integer DEFAULT 500)
RETURNS TABLE (at timestamptz, program text, action text, request_id text, step text, result text, detail jsonb)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT e.at, e.program, e.action, e.request_id, e.step, e.result, e.detail
    FROM cc_service.order_events e
   WHERE e.order_id = p_order_id
   ORDER BY e.at, e.event_id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 5000);
$$;

-- Which of these orders were created through the order service (create_order, done).
-- The Dashboard uses this to tell a Launcher_Pro order from a fallback one.
CREATE OR REPLACE FUNCTION public.order_service_created_orders(p_order_ids text[])
RETURNS TABLE (order_id text, program text, created_at timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT r.order_id, r.program, r.finished_at
    FROM cc_service.requests r
   WHERE r.action = 'create_order' AND r.status = 'done' AND r.order_id = ANY (p_order_ids);
$$;

REVOKE ALL ON FUNCTION public.order_service_begin_request(text, text, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.order_service_finish_request(text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.order_service_log(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.order_service_trail(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.order_service_created_orders(text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.order_service_begin_request(text, text, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.order_service_finish_request(text, text, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.order_service_log(jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.order_service_trail(text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.order_service_created_orders(text[]) TO service_role;
