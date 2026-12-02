-- Fix: RETURNS TABLE output names (instance_id, schedule_id) shadow table columns in UPDATE/WHERE.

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
