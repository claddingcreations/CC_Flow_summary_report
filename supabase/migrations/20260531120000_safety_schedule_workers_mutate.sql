-- Add / remove schedule workers on existing active schedules (managers/admin)

CREATE OR REPLACE FUNCTION public.safety_add_schedule_recipients(
  p_schedule_id UUID,
  p_recipients JSONB
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_project_name TEXT;
  v_schedule_status TEXT;
  v_inserted INTEGER := 0;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_schedule_id IS NULL THEN
    RAISE EXCEPTION 'Schedule id is required';
  END IF;

  IF p_recipients IS NULL OR jsonb_typeof(p_recipients) <> 'array' OR jsonb_array_length(p_recipients) = 0 THEN
    RAISE EXCEPTION 'At least one recipient is required';
  END IF;

  SELECT s.project_name, s.status
  INTO v_project_name, v_schedule_status
  FROM public.schedules s
  WHERE s.schedule_id = p_schedule_id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Schedule not found';
  END IF;

  IF v_schedule_status <> 'active' THEN
    RAISE EXCEPTION 'Workers can only be added to active schedules';
  END IF;

  IF NOT public.safety_user_can_manage_project(v_project_name) THEN
    RAISE EXCEPTION 'Only managers/admin can add schedule workers';
  END IF;

  WITH raw_recipients AS (
    SELECT DISTINCT
      CASE
        WHEN (item->>'recipient_user_id') ~* '^[0-9a-fA-F-]{36}$' THEN (item->>'recipient_user_id')::uuid
        ELSE NULL
      END AS recipient_user_id,
      CASE
        WHEN (item->>'profile_id') ~* '^[0-9a-fA-F-]{36}$' THEN (item->>'profile_id')::uuid
        ELSE NULL
      END AS profile_id,
      NULLIF(lower(btrim(item->>'recipient_email')), '') AS recipient_email,
      NULLIF(btrim(item->>'recipient_full_name'), '') AS recipient_full_name,
      CASE
        WHEN item->>'membership_state' IN ('project_member', 'non_member')
          THEN (item->>'membership_state')::public.safety_membership_state
        ELSE 'non_member'::public.safety_membership_state
      END AS membership_state,
      CASE
        WHEN item->>'invitation_status' IN ('requested', 'invited', 'joined', 'signed', 'failed', 'cancelled')
          THEN (item->>'invitation_status')::public.safety_invitation_status
        ELSE 'requested'::public.safety_invitation_status
      END AS invitation_status
    FROM jsonb_array_elements(p_recipients) AS item
  ),
  valid_recipients AS (
    SELECT
      rr.*,
      CASE
        WHEN EXISTS (
          SELECT 1
          FROM public.project_members pm
          WHERE pm.project_name = v_project_name
            AND pm.user_id = rr.recipient_user_id
            AND pm.role = 'worker'
            AND pm.is_active = true
        ) THEN 'project_member'::public.safety_membership_state
        ELSE rr.membership_state
      END AS resolved_membership_state
    FROM raw_recipients rr
    WHERE rr.recipient_user_id IS NOT NULL
       OR rr.profile_id IS NOT NULL
       OR rr.recipient_email IS NOT NULL
  ),
  upsert_allowlist AS (
    INSERT INTO public.allowed_emails (email, is_active, note)
    SELECT DISTINCT
      vr.recipient_email,
      TRUE,
      format('Safety schedule worker invite for project %s', v_project_name)
    FROM valid_recipients vr
    WHERE vr.recipient_email IS NOT NULL
    ON CONFLICT (email) DO UPDATE
      SET is_active = TRUE,
          note = EXCLUDED.note
    RETURNING email
  ),
  inserted AS (
    INSERT INTO public.schedule_workers (
      schedule_id,
      recipient_user_id,
      profile_id,
      recipient_email,
      recipient_full_name,
      membership_state,
      invitation_status,
      status,
      assigned_by,
      invited_at,
      joined_at
    )
    SELECT
      p_schedule_id,
      vr.recipient_user_id,
      vr.profile_id,
      vr.recipient_email,
      vr.recipient_full_name,
      vr.resolved_membership_state,
      CASE
        WHEN vr.invitation_status = 'requested' AND vr.recipient_user_id IS NULL THEN 'invited'::public.safety_invitation_status
        ELSE vr.invitation_status
      END AS invitation_status,
      'pending'::text AS status,
      v_uid,
      CASE
        WHEN (vr.recipient_user_id IS NULL) OR vr.invitation_status IN ('invited', 'joined', 'signed')
          THEN NOW()
        ELSE NULL
      END AS invited_at,
      CASE
        WHEN vr.invitation_status IN ('joined', 'signed') THEN NOW()
        ELSE NULL
      END AS joined_at
    FROM valid_recipients vr
    ON CONFLICT DO NOTHING
    RETURNING schedule_worker_id
  )
  SELECT COUNT(*) INTO v_inserted
  FROM inserted;

  UPDATE public.schedules
  SET updated_by = v_uid,
      updated_at = NOW()
  WHERE schedule_id = p_schedule_id;

  IF v_inserted = 0 THEN
    RAISE EXCEPTION 'No new workers were added (they may already be on this schedule)';
  END IF;

  RETURN v_inserted;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_remove_schedule_worker(
  p_schedule_worker_id UUID
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_project_name TEXT;
  v_schedule_status TEXT;
  v_worker_status TEXT;
  v_schedule_id UUID;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_schedule_worker_id IS NULL THEN
    RAISE EXCEPTION 'Schedule worker id is required';
  END IF;

  SELECT s.project_name, s.status, sw.status, sw.schedule_id
  INTO v_project_name, v_schedule_status, v_worker_status, v_schedule_id
  FROM public.schedule_workers sw
  JOIN public.schedules s ON s.schedule_id = sw.schedule_id
  WHERE sw.schedule_worker_id = p_schedule_worker_id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Schedule worker not found';
  END IF;

  IF v_schedule_status <> 'active' THEN
    RAISE EXCEPTION 'Workers can only be removed from active schedules';
  END IF;

  IF NOT public.safety_user_can_manage_project(v_project_name) THEN
    RAISE EXCEPTION 'Only managers/admin can remove schedule workers';
  END IF;

  IF v_worker_status = 'signed' THEN
    RAISE EXCEPTION 'Cannot remove a worker who has already signed';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.signatures sig
    WHERE sig.schedule_worker_id = p_schedule_worker_id
  ) THEN
    RAISE EXCEPTION 'Cannot remove a worker with signature evidence on record';
  END IF;

  DELETE FROM public.schedule_workers
  WHERE schedule_worker_id = p_schedule_worker_id;

  UPDATE public.schedules
  SET updated_by = v_uid,
      updated_at = NOW()
  WHERE schedule_id = v_schedule_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.safety_add_schedule_recipients(UUID, JSONB) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_remove_schedule_worker(UUID) TO authenticated;
