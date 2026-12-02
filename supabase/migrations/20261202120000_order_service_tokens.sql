-- =============================================================================
-- ORDER SERVICE: PROGRAM TOKENS (2 Dec 2026)
-- Programs (Launcher_Pro on each drafter PC, the CC Dashboard) can't receive
-- sign-in email codes, so each one gets its own token instead. Only a hash of
-- each token is stored. Every token can be switched off on its own.
--
--   cc_service.tokens                      the tokens (private schema, not on the Data API)
--   cc_service.create_token(name, scopes)  makes a token and shows it ONCE (SQL Editor only)
--   cc_service.revoke_token(name)          switches a token off
--   public.order_service_check_token(hash) used by the order-service function only
--
-- Scopes: 'read' (checks) now; 'write' (create orders) later.
-- Safe to run twice: everything is IF NOT EXISTS / OR REPLACE.
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS cc_service;
REVOKE ALL ON SCHEMA cc_service FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS cc_service.tokens (
  token_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name         text NOT NULL UNIQUE CHECK (name ~ '^[a-z0-9][a-z0-9_.-]{2,63}$'),
  token_hash   text NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  token_hint   text NOT NULL,
  scopes       text[] NOT NULL DEFAULT ARRAY['read']
               CHECK (cardinality(scopes) > 0 AND scopes <@ ARRAY['read', 'write']),
  note         text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz,
  revoked_at   timestamptz
);
COMMENT ON TABLE cc_service.tokens IS
  'Order service program tokens. Only SHA-256 hashes are stored; token_hint is the last 4 characters.';
ALTER TABLE cc_service.tokens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cc_service.tokens FROM PUBLIC, anon, authenticated;

-- Make a token. Run in the SQL Editor; copy the token straight into the program's
-- setting. It is not stored anywhere and can't be shown again.
CREATE OR REPLACE FUNCTION cc_service.create_token(
  p_name   text,
  p_scopes text[] DEFAULT ARRAY['read'],
  p_note   text DEFAULT NULL
)
RETURNS TABLE (name text, token text, scopes text[], copy_it_now text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, cc_service
AS $$
DECLARE
  v_name  text := lower(btrim(coalesce(p_name, '')));
  v_token text := 'cctok_' || encode(extensions.gen_random_bytes(24), 'hex');
BEGIN
  INSERT INTO cc_service.tokens (name, token_hash, token_hint, scopes, note)
  VALUES (v_name, encode(extensions.digest(v_token, 'sha256'), 'hex'), right(v_token, 4),
          coalesce(p_scopes, ARRAY['read']), p_note);
  RETURN QUERY SELECT v_name, v_token, coalesce(p_scopes, ARRAY['read']),
    'Copy this token now. Only its hash is kept, so it cannot be shown again.'::text;
END;
$$;
REVOKE ALL ON FUNCTION cc_service.create_token(text, text[], text) FROM PUBLIC, anon, authenticated, service_role;

-- Switch a token off (takes effect within a minute).
CREATE OR REPLACE FUNCTION cc_service.revoke_token(p_name text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, cc_service
AS $$
BEGIN
  UPDATE cc_service.tokens SET revoked_at = now()
  WHERE name = lower(btrim(coalesce(p_name, ''))) AND revoked_at IS NULL;
  IF FOUND THEN
    RETURN 'Token ' || lower(btrim(p_name)) || ' switched off.';
  END IF;
  RETURN 'No active token named ' || coalesce(p_name, '') || '.';
END;
$$;
REVOKE ALL ON FUNCTION cc_service.revoke_token(text) FROM PUBLIC, anon, authenticated, service_role;

-- Used only by the order-service Edge Function (secret key). Returns the token's
-- name and scopes if it is active, and notes when it was last used.
CREATE OR REPLACE FUNCTION public.order_service_check_token(p_token_hash text)
RETURNS TABLE (name text, scopes text[])
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, cc_service
AS $$
BEGIN
  RETURN QUERY
  WITH used AS (
    UPDATE cc_service.tokens t
    SET last_used_at = now()
    WHERE t.token_hash = lower(btrim(coalesce(p_token_hash, '')))
      AND t.revoked_at IS NULL
    RETURNING t.name, t.scopes
  )
  SELECT used.name, used.scopes FROM used;
END;
$$;
COMMENT ON FUNCTION public.order_service_check_token(text) IS
  'Order service only: is this token hash active? Callable with the secret key only.';
REVOKE ALL ON FUNCTION public.order_service_check_token(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.order_service_check_token(text) TO service_role;
