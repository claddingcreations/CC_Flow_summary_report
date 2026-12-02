-- 1. Add close_reason to public.schedules
ALTER TABLE public.schedules
  ADD COLUMN IF NOT EXISTS close_reason TEXT;

ALTER TABLE public.schedules
  DROP CONSTRAINT IF EXISTS chk_schedules_close_reason;

ALTER TABLE public.schedules
  ADD CONSTRAINT chk_schedules_close_reason
  CHECK (
    close_reason IS NULL
    OR close_reason = ANY (ARRAY[
      'completed'::text,
      'recovered_completed'::text,
      'expired_pending'::text,
      'manual'::text
    ])
  );

COMMENT ON COLUMN public.schedules.close_reason IS
  'Reason why a schedule was closed: completed (normal auto-close with email), recovered_completed (cron closed fully-signed schedule without email), expired_pending (cron closed stale schedule with pending signatures after 7 days), manual.';

-- Backfill already-closed schedules as 'completed'
UPDATE public.schedules
SET close_reason = 'completed'
WHERE status = 'closed'
  AND close_reason IS NULL;

-- 2. Guard completion notification against already-closed schedules and set close_reason = 'completed'
CREATE OR REPLACE FUNCTION public.safety_queue_schedule_completion_notification(p_schedule_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_schedule public.schedules%ROWTYPE;
  v_idempotency_key TEXT;
  v_existing_id UUID;
  v_notification_id UUID;
BEGIN
  IF p_schedule_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT *
  INTO v_schedule
  FROM public.schedules s
  WHERE s.schedule_id = p_schedule_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  -- Never enqueue retroactive completion emails for already-closed schedules (e.g. cron-recovered)
  IF v_schedule.status <> 'active' THEN
    RETURN NULL;
  END IF;

  IF v_schedule.completion_notified_at IS NOT NULL THEN
    RETURN NULL;
  END IF;

  IF NOT public.safety_schedule_is_fully_signed(p_schedule_id) THEN
    RETURN NULL;
  END IF;

  v_idempotency_key := format('%s:schedule_completed_pack', p_schedule_id);

  SELECT nl.notification_id
  INTO v_existing_id
  FROM public.notification_logs nl
  WHERE nl.idempotency_key = v_idempotency_key
    AND nl.status IN ('queued', 'sent')
  ORDER BY nl.created_at DESC
  LIMIT 1;

  IF FOUND THEN
    RETURN v_existing_id;
  END IF;

  INSERT INTO public.notification_logs (
    notification_id,
    schedule_id,
    schedule_worker_id,
    worker_user_id,
    recipient_email,
    channel,
    template_key,
    status,
    requested_by,
    idempotency_key,
    created_at
  )
  VALUES (
    gen_random_uuid(),
    p_schedule_id,
    NULL,
    NULL,
    NULL,
    'email',
    'schedule_completed_pack',
    'queued',
    v_schedule.created_by,
    v_idempotency_key,
    timezone('utc', now())
  )
  RETURNING notification_id INTO v_notification_id;

  UPDATE public.schedules s
  SET
    completion_notified_at = timezone('utc', now()),
    status = 'closed',
    closed_at = coalesce(s.closed_at, timezone('utc', now())),
    close_reason = coalesce(s.close_reason, 'completed'),
    updated_at = timezone('utc', now())
  WHERE s.schedule_id = p_schedule_id
    AND s.status = 'active';

  RETURN v_notification_id;
END;
$function$;

-- 3. Helper to sweep stuck fully-signed schedules (no email) and stale pending schedules (>= p_stale_days past due, no email)
CREATE OR REPLACE FUNCTION public.safety_sweep_stale_and_completed_schedules(
  p_stale_days integer DEFAULT 7
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_now TIMESTAMPTZ := timezone('utc', now());
  v_days INTEGER := GREATEST(1, COALESCE(p_stale_days, 7));
  v_recovered_ids UUID[] := '{}'::UUID[];
  v_expired_ids UUID[] := '{}'::UUID[];
BEGIN
  -- Pass A: Active schedules that are already fully signed -> close silently (no email)
  WITH recovered AS (
    UPDATE public.schedules s
    SET
      status = 'closed',
      closed_at = COALESCE(s.closed_at, v_now),
      close_reason = 'recovered_completed',
      updated_at = v_now
    WHERE s.status = 'active'
      AND public.safety_schedule_is_fully_signed(s.schedule_id)
    RETURNING s.schedule_id
  )
  SELECT COALESCE(array_agg(schedule_id), '{}'::UUID[])
  INTO v_recovered_ids
  FROM recovered;

  -- Pass B: Active schedules with pending signatures older than threshold -> close as expired_pending (no manager notification)
  WITH expired AS (
    UPDATE public.schedules s
    SET
      status = 'closed',
      closed_at = COALESCE(s.closed_at, v_now),
      close_reason = 'expired_pending',
      updated_at = v_now
    WHERE s.status = 'active'
      AND NOT public.safety_schedule_is_fully_signed(s.schedule_id)
      AND COALESCE(s.due_at, s.created_at) <= (v_now - make_interval(days => v_days))
    RETURNING s.schedule_id
  )
  SELECT COALESCE(array_agg(schedule_id), '{}'::UUID[])
  INTO v_expired_ids
  FROM expired;

  RETURN jsonb_build_object(
    'stale_threshold_days', v_days,
    'recovered_completed_count', COALESCE(array_length(v_recovered_ids, 1), 0),
    'recovered_completed_ids', to_jsonb(v_recovered_ids),
    'expired_pending_count', COALESCE(array_length(v_expired_ids, 1), 0),
    'expired_pending_ids', to_jsonb(v_expired_ids)
  );
END;
$function$;

-- 4. Extend existing daily cron function to run the sweep and record metrics in safety_cron_runs.details
CREATE OR REPLACE FUNCTION public.safety_run_daily_series_job_with_dispatch(
  p_target_date_local date DEFAULT NULL::date
)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_run_id UUID;
  v_today DATE := COALESCE(
    p_target_date_local,
    (NOW() AT TIME ZONE 'Australia/Brisbane')::DATE
  );
  v_schedule_ids UUID[];
  v_notification_ids UUID[];
  v_sweep_details JSONB;
BEGIN
  INSERT INTO public.safety_cron_runs (job_name, status, started_at, target_date_local)
  VALUES ('safety-daily-series-dispatch', 'running', NOW(), v_today)
  RETURNING run_id INTO v_run_id;

  SELECT COALESCE(array_agg(m.schedule_id), '{}'::UUID[])
  INTO v_schedule_ids
  FROM public.safety_materialize_due_series_for_date(v_today) m;

  v_notification_ids := public.safety_queue_notifications_for_schedules(v_schedule_ids);
  PERFORM public.safety_dispatch_notifications_batch(v_notification_ids);

  -- Sweep stuck fully-signed (silent close) and stale pending schedules (>= 7 days past due, silent close)
  v_sweep_details := public.safety_sweep_stale_and_completed_schedules(7);

  UPDATE public.safety_cron_runs
  SET status = 'success',
      finished_at = NOW(),
      schedules_created = COALESCE(array_length(v_schedule_ids, 1), 0),
      notifications_queued = COALESCE(array_length(v_notification_ids, 1), 0),
      details = COALESCE(details, '{}'::jsonb) || jsonb_build_object('schedule_sweep', v_sweep_details)
  WHERE run_id = v_run_id;

  RETURN v_run_id;
EXCEPTION
  WHEN OTHERS THEN
    UPDATE public.safety_cron_runs
    SET status = 'failed',
        finished_at = NOW(),
        error_message = SQLERRM
    WHERE run_id = v_run_id;
    RAISE;
END;
$function$;

-- 5. Expose close_reason in safety_list_schedules_by_project and safety_get_schedule_detail
DROP FUNCTION IF EXISTS public.safety_list_schedules_by_project(text);

CREATE OR REPLACE FUNCTION public.safety_list_schedules_by_project(p_project_name text)
 RETURNS TABLE(
   schedule_id uuid,
   project_name text,
   status text,
   close_reason text,
   due_at timestamp with time zone,
   allow_late_sign boolean,
   notes text,
   created_by uuid,
   updated_by uuid,
   created_at timestamp with time zone,
   updated_at timestamp with time zone,
   closed_at timestamp with time zone,
   document_version_id uuid,
   document_id uuid,
   document_title text,
   version_number integer,
   pending_count integer,
   signed_count integer,
   overdue_count integer,
   total_count integer
 )
 LANGUAGE sql
 STABLE
AS $function$
  WITH sw_base AS (
    SELECT
      s.schedule_id,
      sw.status AS worker_status,
      CASE
        WHEN sw.status = 'signed' THEN 'signed'
        WHEN sw.status = 'overdue' THEN 'overdue'
        WHEN s.due_at IS NOT NULL AND s.due_at < NOW() THEN 'overdue'
        ELSE 'pending'
      END AS derived_status
    FROM public.schedules s
    LEFT JOIN public.schedule_workers sw
      ON sw.schedule_id = s.schedule_id
    WHERE s.project_name = p_project_name
  ),
  sw_counts AS (
    SELECT
      schedule_id,
      COUNT(*) FILTER (WHERE worker_status IS NOT NULL) AS total_count,
      COUNT(*) FILTER (WHERE derived_status = 'pending') AS pending_count,
      COUNT(*) FILTER (WHERE derived_status = 'signed') AS signed_count,
      COUNT(*) FILTER (WHERE derived_status = 'overdue') AS overdue_count
    FROM sw_base
    GROUP BY schedule_id
  )
  SELECT
    s.schedule_id,
    s.project_name,
    s.status,
    s.close_reason,
    s.due_at,
    s.allow_late_sign,
    s.notes,
    s.created_by,
    s.updated_by,
    s.created_at,
    s.updated_at,
    s.closed_at,
    s.document_version_id,
    d.document_id,
    d.title AS document_title,
    v.version_number,
    COALESCE(c.pending_count, 0)::INTEGER AS pending_count,
    COALESCE(c.signed_count, 0)::INTEGER AS signed_count,
    COALESCE(c.overdue_count, 0)::INTEGER AS overdue_count,
    COALESCE(c.total_count, 0)::INTEGER AS total_count
  FROM public.schedules s
  JOIN public.safety_document_versions v
    ON v.document_version_id = s.document_version_id
  JOIN public.safety_documents d
    ON d.document_id = v.document_id
  LEFT JOIN sw_counts c
    ON c.schedule_id = s.schedule_id
  WHERE s.project_name = p_project_name
  ORDER BY s.created_at DESC;
$function$;

GRANT EXECUTE ON FUNCTION public.safety_list_schedules_by_project(text) TO anon, authenticated, service_role;

DROP FUNCTION IF EXISTS public.safety_get_schedule_detail(uuid);

CREATE OR REPLACE FUNCTION public.safety_get_schedule_detail(p_schedule_id uuid)
 RETURNS TABLE(
   schedule_id uuid,
   series_id uuid,
   instance_id uuid,
   project_name text,
   status text,
   close_reason text,
   due_at timestamp with time zone,
   allow_late_sign boolean,
   notes text,
   created_by uuid,
   updated_by uuid,
   created_at timestamp with time zone,
   updated_at timestamp with time zone,
   closed_at timestamp with time zone,
   signed_pack_storage_path text,
   signed_pack_updated_at timestamp with time zone,
   completion_notified_at timestamp with time zone,
   document_version_id uuid,
   document_id uuid,
   document_title text,
   version_number integer,
   pending_count integer,
   signed_count integer,
   overdue_count integer,
   total_count integer,
   schedule_worker_id uuid,
   recipient_user_id uuid,
   profile_id uuid,
   recipient_email text,
   recipient_full_name text,
   membership_state safety_membership_state,
   invitation_status safety_invitation_status,
   worker_status text,
   assigned_at timestamp with time zone,
   assigned_by uuid,
   invited_at timestamp with time zone,
   joined_at timestamp with time zone,
   signed_at timestamp with time zone
 )
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH target_schedule AS (
    SELECT *
    FROM public.schedules s
    WHERE s.schedule_id = p_schedule_id
  ),
  worker_rows AS (
    SELECT
      sw.*,
      CASE
        WHEN sw.status = 'signed' THEN 'signed'
        WHEN sw.status = 'overdue' THEN 'overdue'
        WHEN ts.due_at IS NOT NULL AND ts.due_at < NOW() THEN 'overdue'
        ELSE 'pending'
      END AS derived_status
    FROM public.schedule_workers sw
    JOIN target_schedule ts
      ON ts.schedule_id = sw.schedule_id
  ),
  counters AS (
    SELECT
      COUNT(*) AS total_count,
      COUNT(*) FILTER (WHERE derived_status = 'pending') AS pending_count,
      COUNT(*) FILTER (WHERE derived_status = 'signed') AS signed_count,
      COUNT(*) FILTER (WHERE derived_status = 'overdue') AS overdue_count
    FROM worker_rows
  )
  SELECT
    ts.schedule_id,
    ts.series_id,
    ts.instance_id,
    ts.project_name,
    ts.status,
    ts.close_reason,
    ts.due_at,
    ts.allow_late_sign,
    ts.notes,
    ts.created_by,
    ts.updated_by,
    ts.created_at,
    ts.updated_at,
    ts.closed_at,
    ts.signed_pack_storage_path,
    ts.signed_pack_updated_at,
    ts.completion_notified_at,
    ts.document_version_id,
    d.document_id,
    d.title AS document_title,
    v.version_number,
    COALESCE(c.pending_count, 0)::INTEGER AS pending_count,
    COALESCE(c.signed_count, 0)::INTEGER AS signed_count,
    COALESCE(c.overdue_count, 0)::INTEGER AS overdue_count,
    COALESCE(c.total_count, 0)::INTEGER AS total_count,
    wr.schedule_worker_id,
    wr.recipient_user_id,
    wr.profile_id,
    wr.recipient_email,
    wr.recipient_full_name,
    wr.membership_state,
    wr.invitation_status,
    wr.derived_status AS worker_status,
    wr.assigned_at,
    wr.assigned_by,
    wr.invited_at,
    wr.joined_at,
    wr.signed_at
  FROM target_schedule ts
  JOIN public.safety_document_versions v
    ON v.document_version_id = ts.document_version_id
  JOIN public.safety_documents d
    ON d.document_id = v.document_id
  LEFT JOIN worker_rows wr
    ON wr.schedule_id = ts.schedule_id
  CROSS JOIN counters c;
$function$;

GRANT EXECUTE ON FUNCTION public.safety_get_schedule_detail(uuid) TO anon, authenticated, service_role;;
