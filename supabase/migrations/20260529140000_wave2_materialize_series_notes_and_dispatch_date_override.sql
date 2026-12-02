-- Wave 2: copy schedule_series.notes into materialized schedules.
-- Add optional target date override on dispatch job for manual E2E (cron unchanged).

CREATE OR REPLACE FUNCTION public.safety_materialize_series_instance(
  p_series_id UUID,
  p_date_local DATE
)
RETURNS TABLE (
  instance_id UUID,
  schedule_id UUID,
  created BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_series public.schedule_series%ROWTYPE;
  v_instance public.schedule_instances%ROWTYPE;
  v_document_version_id UUID;
  v_schedule_id UUID;
  v_actor UUID;
BEGIN
  SELECT *
  INTO v_series
  FROM public.schedule_series
  WHERE series_id = p_series_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Series not found: %', p_series_id;
  END IF;

  IF v_series.status <> 'active' THEN
    RETURN;
  END IF;

  IF v_series.end_date_local IS NOT NULL AND p_date_local > v_series.end_date_local THEN
    RETURN;
  END IF;

  v_actor := COALESCE(auth.uid(), v_series.created_by);

  INSERT INTO public.schedule_instances (
    series_id,
    instance_date_local,
    due_at,
    status
  )
  VALUES (
    v_series.series_id,
    p_date_local,
    ((p_date_local::TEXT || ' ' || v_series.due_time_local::TEXT)::TIMESTAMP AT TIME ZONE v_series.time_zone),
    'pending'
  )
  ON CONFLICT (series_id, instance_date_local) DO NOTHING;

  SELECT *
  INTO v_instance
  FROM public.schedule_instances
  WHERE series_id = v_series.series_id
    AND instance_date_local = p_date_local
  FOR UPDATE;

  IF v_instance.schedule_id IS NOT NULL THEN
    instance_id := v_instance.instance_id;
    schedule_id := v_instance.schedule_id;
    created := FALSE;
    RETURN NEXT;
    RETURN;
  END IF;

  SELECT sdv.document_version_id
  INTO v_document_version_id
  FROM public.safety_document_versions sdv
  JOIN public.safety_documents sd ON sd.document_id = sdv.document_id
  WHERE sd.document_id = v_series.document_id
    AND sd.status = 'available'
    AND COALESCE(sd.is_template, FALSE) = FALSE
  ORDER BY sdv.version_number DESC
  LIMIT 1;

  IF v_document_version_id IS NULL THEN
    RAISE EXCEPTION 'No available document version for series %', v_series.series_id;
  END IF;

  INSERT INTO public.schedules (
    project_name,
    document_version_id,
    status,
    due_at,
    allow_late_sign,
    notes,
    series_id,
    instance_id,
    created_by,
    updated_by
  )
  VALUES (
    v_series.project_name,
    v_document_version_id,
    'active',
    v_instance.due_at,
    v_series.allow_late_sign,
    v_series.notes,
    v_series.series_id,
    v_instance.instance_id,
    v_actor,
    v_actor
  )
  RETURNING schedules.schedule_id INTO v_schedule_id;

  INSERT INTO public.schedule_workers (
    schedule_id,
    recipient_user_id,
    profile_id,
    recipient_email,
    recipient_full_name,
    membership_state,
    invitation_status,
    status,
    assigned_by
  )
  SELECT
    v_schedule_id,
    sr.recipient_user_id,
    sr.profile_id,
    sr.recipient_email,
    sr.recipient_full_name,
    sr.membership_state,
    sr.invitation_status,
    'pending',
    v_actor
  FROM public.schedule_series_recipients sr
  WHERE sr.series_id = v_series.series_id;

  UPDATE public.schedule_instances si
  SET schedule_id = v_schedule_id,
      status = 'materialized',
      updated_at = NOW()
  WHERE si.instance_id = v_instance.instance_id;

  instance_id := v_instance.instance_id;
  schedule_id := v_schedule_id;
  created := TRUE;
  RETURN NEXT;
END;
$$;

-- pg_cron invokes zero-arg form; DEFAULT NULL preserves existing job definition.
DROP FUNCTION IF EXISTS public.safety_run_daily_series_job_with_dispatch();

CREATE OR REPLACE FUNCTION public.safety_run_daily_series_job_with_dispatch(
  p_target_date_local DATE DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_run_id UUID;
  v_today DATE := COALESCE(
    p_target_date_local,
    (NOW() AT TIME ZONE 'Australia/Brisbane')::DATE
  );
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

COMMENT ON FUNCTION public.safety_run_daily_series_job_with_dispatch(DATE) IS
  'Wave 2 cron orchestrator. p_target_date_local optional for manual E2E; cron uses Brisbane today when omitted.';

-- pg_cron invokes zero-arg form; DEFAULT NULL preserves existing job definition.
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

SELECT cron.schedule(
  'safety-wave2-daily-series',
  '0 19 * * *',
  $$SELECT public.safety_run_daily_series_job_with_dispatch();$$
);
