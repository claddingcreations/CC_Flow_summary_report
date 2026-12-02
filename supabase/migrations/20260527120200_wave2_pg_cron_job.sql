-- Safety/SWMS Wave 2 — M2: pg_cron + pg_net dispatch to safety-send-notification
-- Depends on: 20260527120100_wave2_series_rpcs.sql
--
-- Pre-requisito manual (Vault, no versionar secrets):
--   safety_project_url      -> https://<project-ref>.supabase.co
--   safety_service_role_key -> <service_role_jwt>
--
-- Pre-requisito deploy: Edge Function safety-send-notification activa.

CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;

CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions;

CREATE OR REPLACE FUNCTION public.safety_dispatch_notifications_batch(
  p_notification_ids UUID[]
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project_url TEXT;
  v_service_role TEXT;
BEGIN
  IF p_notification_ids IS NULL OR array_length(p_notification_ids, 1) IS NULL THEN
    RETURN;
  END IF;

  SELECT decrypted_secret
  INTO v_project_url
  FROM vault.decrypted_secrets
  WHERE name = 'safety_project_url'
  LIMIT 1;

  SELECT decrypted_secret
  INTO v_service_role
  FROM vault.decrypted_secrets
  WHERE name = 'safety_service_role_key'
  LIMIT 1;

  IF COALESCE(v_project_url, '') = '' OR COALESCE(v_service_role, '') = '' THEN
    RAISE EXCEPTION 'Missing Vault secrets: safety_project_url / safety_service_role_key';
  END IF;

  PERFORM net.http_post(
    url := v_project_url || '/functions/v1/safety-send-notification',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || v_service_role,
      'Content-Type', 'application/json'
    ),
    body := jsonb_build_object('notification_ids', p_notification_ids)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_run_daily_series_job_with_dispatch()
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_run_id UUID;
  v_today DATE := (NOW() AT TIME ZONE 'Australia/Brisbane')::DATE;
  v_schedule_ids UUID[];
  v_notification_ids UUID[];
BEGIN
  INSERT INTO public.safety_cron_runs (job_name, status, started_at, target_date_local)
  VALUES ('safety-daily-series-dispatch', 'running', NOW(), v_today)
  RETURNING run_id INTO v_run_id;

  SELECT COALESCE(array_agg(m.schedule_id), '{}'::UUID[])
  INTO v_schedule_ids
  FROM public.safety_materialize_due_series_for_date(v_today) m;

  v_notification_ids := public.safety_queue_notifications_for_schedules(v_schedule_ids);
  PERFORM public.safety_dispatch_notifications_batch(v_notification_ids);

  UPDATE public.safety_cron_runs
  SET status = 'success',
      finished_at = NOW(),
      schedules_created = COALESCE(array_length(v_schedule_ids, 1), 0),
      notifications_queued = COALESCE(array_length(v_notification_ids, 1), 0)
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
$$;

DO $$
DECLARE
  v_job_id BIGINT;
BEGIN
  SELECT jobid
  INTO v_job_id
  FROM cron.job
  WHERE jobname = 'safety-wave2-daily-series'
  LIMIT 1;

  IF v_job_id IS NOT NULL THEN
    PERFORM cron.unschedule(v_job_id);
  END IF;
END $$;

-- ~05:00 Australia/Brisbane (AEST, UTC+10) => 19:00 UTC del día previo.
SELECT cron.schedule(
  'safety-wave2-daily-series',
  '0 19 * * *',
  $$SELECT public.safety_run_daily_series_job_with_dispatch();$$
);

COMMENT ON FUNCTION public.safety_run_daily_series_job_with_dispatch() IS
  'Wave 2 cron orchestrator: materialize + queue + pg_net POST to safety-send-notification.';
