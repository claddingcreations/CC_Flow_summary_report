-- Safety/SWMS Wave 2 — M1: series RPCs (evaluator, materialize, create, daily job)
-- Depends on: 20260526130000_wave2_series_foundation.sql

CREATE OR REPLACE FUNCTION public.safety_series_applies_on_date(
  p_frequency TEXT,
  p_instance_date DATE,
  p_start_date DATE,
  p_weekdays_only BOOLEAN DEFAULT FALSE,
  p_days_of_week INTEGER[] DEFAULT NULL,
  p_interval_weeks INTEGER DEFAULT 1
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  v_dow INTEGER;
  v_weeks INTEGER;
BEGIN
  IF p_start_date IS NULL OR p_instance_date < p_start_date THEN
    RETURN FALSE;
  END IF;

  v_dow := EXTRACT(ISODOW FROM p_instance_date)::INTEGER;

  IF p_frequency = 'daily' THEN
    RETURN TRUE;
  END IF;

  IF p_frequency = 'weekdays' OR (p_frequency = 'daily' AND p_weekdays_only) THEN
    RETURN v_dow BETWEEN 1 AND 5;
  END IF;

  IF p_frequency = 'weekly' THEN
    IF p_days_of_week IS NULL OR array_length(p_days_of_week, 1) IS NULL THEN
      RETURN EXTRACT(ISODOW FROM p_instance_date) = EXTRACT(ISODOW FROM p_start_date);
    END IF;
    RETURN v_dow = ANY (p_days_of_week);
  END IF;

  IF p_frequency = 'biweekly' THEN
    v_weeks := FLOOR(
      EXTRACT(EPOCH FROM (p_instance_date::TIMESTAMP - p_start_date::TIMESTAMP)) / 604800
    )::INTEGER;
    RETURN MOD(v_weeks, GREATEST(COALESCE(p_interval_weeks, 2), 1)) = 0;
  END IF;

  RETURN FALSE;
END;
$$;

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
    NULL,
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

  UPDATE public.schedule_instances
  SET schedule_id = v_schedule_id,
      status = 'materialized',
      updated_at = NOW()
  WHERE instance_id = v_instance.instance_id;

  instance_id := v_instance.instance_id;
  schedule_id := v_schedule_id;
  created := TRUE;
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_materialize_due_series_for_date(
  p_date_local DATE
)
RETURNS TABLE (
  schedule_id UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_series public.schedule_series%ROWTYPE;
  v_row RECORD;
BEGIN
  FOR v_series IN
    SELECT *
    FROM public.schedule_series
    WHERE status = 'active'
  LOOP
    IF public.safety_series_applies_on_date(
      v_series.frequency,
      p_date_local,
      v_series.start_date_local,
      v_series.weekdays_only,
      v_series.days_of_week::INTEGER[],
      v_series.interval_weeks
    ) THEN
      FOR v_row IN
        SELECT m.schedule_id
        FROM public.safety_materialize_series_instance(v_series.series_id, p_date_local) m
        WHERE m.schedule_id IS NOT NULL
      LOOP
        schedule_id := v_row.schedule_id;
        RETURN NEXT;
      END LOOP;
    END IF;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_queue_notifications_for_schedules(
  p_schedule_ids UUID[]
)
RETURNS UUID[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_schedule_id UUID;
  v_rows UUID[];
  v_all UUID[] := '{}'::UUID[];
BEGIN
  IF p_schedule_ids IS NULL OR array_length(p_schedule_ids, 1) IS NULL THEN
    RETURN v_all;
  END IF;

  FOREACH v_schedule_id IN ARRAY p_schedule_ids LOOP
    SELECT COALESCE(array_agg(x), '{}'::UUID[])
    INTO v_rows
    FROM public.safety_queue_schedule_notifications(v_schedule_id) AS x;

    v_all := v_all || COALESCE(v_rows, '{}'::UUID[]);
  END LOOP;

  RETURN v_all;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_create_schedule_series_with_recipients(
  p_project_name TEXT,
  p_document_id UUID,
  p_frequency TEXT,
  p_due_time_local TIME,
  p_time_zone TEXT,
  p_start_date_local DATE,
  p_end_date_local DATE DEFAULT NULL,
  p_notes TEXT DEFAULT NULL,
  p_allow_late_sign BOOLEAN DEFAULT TRUE,
  p_materialize_today BOOLEAN DEFAULT TRUE,
  p_recipients JSONB DEFAULT '[]'::JSONB
)
RETURNS TABLE (
  series_id UUID,
  schedule_id UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_series_id UUID;
  v_uid UUID := auth.uid();
  v_project TEXT := btrim(p_project_name);
  v_today DATE := (NOW() AT TIME ZONE COALESCE(NULLIF(p_time_zone, ''), 'Australia/Brisbane'))::DATE;
  v_row JSONB;
  v_materialized RECORD;
  v_is_template BOOLEAN;
BEGIN
  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF p_document_id IS NULL THEN
    RAISE EXCEPTION 'Document is required';
  END IF;

  IF p_start_date_local IS NULL THEN
    RAISE EXCEPTION 'Start date is required';
  END IF;

  IF p_recipients IS NULL OR jsonb_typeof(p_recipients) <> 'array' OR jsonb_array_length(p_recipients) = 0 THEN
    RAISE EXCEPTION 'At least one recipient is required';
  END IF;

  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.user_id = v_uid
        AND p.global_role = 'admin'
        AND p.is_active = TRUE
    )
    OR EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.project_name = v_project
        AND pm.user_id = v_uid
        AND pm.role = 'manager'
        AND pm.is_active = TRUE
    )
  ) THEN
    RAISE EXCEPTION 'Only managers/admin can create recurring programs';
  END IF;

  SELECT COALESCE(d.is_template, FALSE)
  INTO v_is_template
  FROM public.safety_documents d
  WHERE d.document_id = p_document_id;

  IF COALESCE(v_is_template, FALSE) THEN
    RAISE EXCEPTION 'Template masters cannot be assigned to recurring programs';
  END IF;

  INSERT INTO public.schedule_series (
    project_name,
    document_id,
    frequency,
    due_time_local,
    time_zone,
    start_date_local,
    end_date_local,
    allow_late_sign,
    notes,
    status,
    created_by,
    updated_by
  )
  VALUES (
    v_project,
    p_document_id,
    p_frequency,
    p_due_time_local,
    COALESCE(NULLIF(p_time_zone, ''), 'Australia/Brisbane'),
    p_start_date_local,
    p_end_date_local,
    COALESCE(p_allow_late_sign, TRUE),
    NULLIF(btrim(COALESCE(p_notes, '')), ''),
    'active',
    v_uid,
    v_uid
  )
  RETURNING schedule_series.series_id INTO v_series_id;

  FOR v_row IN SELECT * FROM jsonb_array_elements(COALESCE(p_recipients, '[]'::JSONB))
  LOOP
    INSERT INTO public.schedule_series_recipients (
      series_id,
      recipient_user_id,
      profile_id,
      recipient_email,
      recipient_full_name,
      membership_state,
      invitation_status
    )
    VALUES (
      v_series_id,
      NULLIF(v_row ->> 'recipient_user_id', '')::UUID,
      NULLIF(v_row ->> 'profile_id', '')::UUID,
      NULLIF(v_row ->> 'recipient_email', ''),
      NULLIF(v_row ->> 'recipient_full_name', ''),
      CASE
        WHEN v_row ->> 'membership_state' IN ('project_member', 'non_member')
          THEN (v_row ->> 'membership_state')::public.safety_membership_state
        ELSE 'non_member'::public.safety_membership_state
      END,
      CASE
        WHEN v_row ->> 'invitation_status' IN ('requested', 'invited', 'joined', 'signed', 'failed', 'cancelled')
          THEN (v_row ->> 'invitation_status')::public.safety_invitation_status
        ELSE 'requested'::public.safety_invitation_status
      END
    );
  END LOOP;

  IF p_materialize_today
     AND public.safety_series_applies_on_date(
       p_frequency,
       v_today,
       p_start_date_local,
       FALSE,
       NULL,
       1
     ) THEN
    SELECT * INTO v_materialized
    FROM public.safety_materialize_series_instance(v_series_id, v_today)
    LIMIT 1;
  END IF;

  series_id := v_series_id;
  schedule_id := COALESCE(v_materialized.schedule_id, NULL);
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_run_daily_series_job()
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
  VALUES ('safety-daily-series', 'running', NOW(), v_today)
  RETURNING run_id INTO v_run_id;

  SELECT COALESCE(array_agg(m.schedule_id), '{}'::UUID[])
  INTO v_schedule_ids
  FROM public.safety_materialize_due_series_for_date(v_today) m;

  v_notification_ids := public.safety_queue_notifications_for_schedules(v_schedule_ids);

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

GRANT EXECUTE ON FUNCTION public.safety_create_schedule_series_with_recipients(
  TEXT, UUID, TEXT, TIME, TEXT, DATE, DATE, TEXT, BOOLEAN, BOOLEAN, JSONB
) TO authenticated;

COMMENT ON FUNCTION public.safety_create_schedule_series_with_recipients(
  TEXT, UUID, TEXT, TIME, TEXT, DATE, DATE, TEXT, BOOLEAN, BOOLEAN, JSONB
) IS 'Wave 2: crea schedule_series + recipients; materializa hoy si aplica. Manager/admin only.';
