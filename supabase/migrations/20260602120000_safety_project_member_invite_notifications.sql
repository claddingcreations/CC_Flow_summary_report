-- CC Flow Web Platform — Safety: allowlist + invitation email on Manage members
--
-- Extends safety_upsert_project_member to:
-- 1) upsert allowed_emails for external emails without auth.users
-- 2) queue project_member_invited notification when onboarding applies

SET check_function_bodies = off;

ALTER TABLE IF EXISTS public.notification_logs
  ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.project_members(member_id) ON DELETE CASCADE,
  ADD COLUMN IF NOT EXISTS project_name TEXT;

CREATE INDEX IF NOT EXISTS notification_logs_member_idx
  ON public.notification_logs(member_id, created_at DESC);

CREATE INDEX IF NOT EXISTS notification_logs_project_name_idx
  ON public.notification_logs(project_name, status, created_at DESC)
  WHERE project_name IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Allowlist helper (single entry point for Manage members)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_ensure_member_allowlist(
  p_email TEXT,
  p_project_name TEXT,
  p_source TEXT DEFAULT 'manage_members'
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_email TEXT := lower(btrim(coalesce(p_email, '')));
  v_project TEXT := btrim(coalesce(p_project_name, ''));
  v_source TEXT := coalesce(nullif(btrim(p_source), ''), 'manage_members');
BEGIN
  IF v_email = '' OR position('@' IN v_email) <= 1 THEN
    RETURN FALSE;
  END IF;

  IF NOT public.allowed_email_row_needed(v_email) THEN
    RETURN FALSE;
  END IF;

  INSERT INTO public.allowed_emails (email, is_active, note)
  VALUES (
    v_email,
    TRUE,
    format(
      'Safety project member invite (%s) for project %s',
      v_source,
      coalesce(nullif(v_project, ''), 'unknown')
    )
  )
  ON CONFLICT (email) DO UPDATE
  SET
    is_active = TRUE,
    note = excluded.note,
    updated_at = timezone('utc'::text, now());

  RETURN TRUE;
END;
$$;

COMMENT ON FUNCTION public.safety_ensure_member_allowlist(TEXT, TEXT, TEXT) IS
  'Upserts allowed_emails when allowed_email_row_needed; used by Manage members and related Safety onboarding flows.';

-- ---------------------------------------------------------------------------
-- Should we queue an invitation email?
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_member_invite_should_notify(
  p_profile_id UUID,
  p_user_id UUID,
  p_was_active BOOLEAN,
  p_member_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_was_active THEN
    RETURN FALSE;
  END IF;

  IF p_user_id IS NULL THEN
    RETURN TRUE;
  END IF;

  RETURN NOT EXISTS (
    SELECT 1
    FROM public.project_members pm
    WHERE pm.profile_id = p_profile_id
      AND pm.is_active = TRUE
      AND pm.member_id IS DISTINCT FROM p_member_id
  );
END;
$$;

COMMENT ON FUNCTION public.safety_member_invite_should_notify(UUID, UUID, BOOLEAN, UUID) IS
  'TRUE when a Manage members upsert should queue project_member_invited (new/reactivated without account, or first Safety membership).';

-- ---------------------------------------------------------------------------
-- Extend notification_logs RLS for member notifications
-- ---------------------------------------------------------------------------

DROP POLICY IF EXISTS notification_logs_select_policy ON public.notification_logs;

CREATE POLICY notification_logs_select_policy
ON public.notification_logs
FOR SELECT
TO authenticated
USING (
  (
    schedule_id IS NOT NULL
    AND (
      public.safety_can_manage_schedule(schedule_id)
      OR worker_user_id = auth.uid()
    )
  )
  OR (
    member_id IS NOT NULL
    AND project_name IS NOT NULL
    AND public.safety_user_can_manage_project(project_name)
  )
);

-- ---------------------------------------------------------------------------
-- Manage members upsert: allowlist + optional invitation notification
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS public.safety_upsert_project_member(text, uuid, text, text, text);

CREATE OR REPLACE FUNCTION public.safety_upsert_project_member(
  p_project_name text,
  p_profile_id uuid DEFAULT NULL,
  p_email text DEFAULT NULL,
  p_full_name text DEFAULT NULL,
  p_role text DEFAULT 'worker'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_project text := btrim(p_project_name);
  v_role text := lower(btrim(coalesce(p_role, 'worker')));
  v_p_id uuid := p_profile_id;
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
  v_full_name text := nullif(btrim(coalesce(p_full_name, '')), '');
  v_user_id uuid;
  v_profile_email text;
  v_member_id uuid;
  v_was_active boolean := false;
  v_allowlist_added boolean := false;
  v_should_notify boolean := false;
  v_notification_id uuid;
  v_idempotency_key text;
  v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can manage project members';
  END IF;

  IF v_role NOT IN ('manager', 'worker') THEN
    RAISE EXCEPTION 'Invalid role';
  END IF;

  IF v_p_id IS NULL THEN
    IF v_email IS NULL OR position('@' IN v_email) <= 1 THEN
      RAISE EXCEPTION 'Profile or valid email is required';
    END IF;

    INSERT INTO public.profiles (
      user_id,
      email,
      full_name,
      job_title,
      global_role,
      is_active
    )
    VALUES (
      NULL,
      v_email,
      v_full_name,
      'Recent Labourer',
      'user',
      TRUE
    )
    ON CONFLICT ((lower(email)))
    DO UPDATE SET
      is_active = TRUE,
      full_name = coalesce(nullif(excluded.full_name, ''), public.profiles.full_name),
      updated_at = timezone('utc'::text, now())
    RETURNING profile_id INTO v_p_id;
  END IF;

  SELECT pm.member_id, pm.is_active
  INTO v_member_id, v_was_active
  FROM public.project_members pm
  WHERE pm.project_name = v_project
    AND pm.profile_id = v_p_id
  LIMIT 1;

  v_was_active := coalesce(v_was_active, false);

  SELECT p.user_id, lower(btrim(p.email))
  INTO v_user_id, v_profile_email
  FROM public.profiles p
  WHERE p.profile_id = v_p_id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;

  INSERT INTO public.project_members (
    project_name,
    profile_id,
    user_id,
    role,
    source_role,
    is_active
  )
  VALUES (
    v_project,
    v_p_id,
    v_user_id,
    v_role,
    'manual',
    TRUE
  )
  ON CONFLICT (project_name, profile_id) DO UPDATE
  SET
    is_active = TRUE,
    user_id = coalesce(excluded.user_id, public.project_members.user_id),
    role = excluded.role,
    source_role = CASE
      WHEN public.project_members.source_role = 'manual' THEN 'manual'
      WHEN excluded.role = 'manager' THEN coalesce(public.project_members.source_role, 'manual')
      ELSE public.project_members.source_role
    END,
    updated_at = timezone('utc'::text, now())
  RETURNING member_id INTO v_member_id;

  IF v_profile_email IS NOT NULL AND btrim(v_profile_email) <> '' THEN
    v_allowlist_added := public.safety_ensure_member_allowlist(
      v_profile_email,
      v_project,
      'manage_members'
    );
  END IF;

  v_should_notify := public.safety_member_invite_should_notify(
    v_p_id,
    v_user_id,
    v_was_active,
    v_member_id
  );

  IF v_should_notify AND v_profile_email IS NOT NULL AND btrim(v_profile_email) <> '' THEN
    v_idempotency_key := format('member:%s:project_member_invited', v_member_id);

    SELECT nl.notification_id
    INTO v_notification_id
    FROM public.notification_logs nl
    WHERE nl.idempotency_key = v_idempotency_key
      AND nl.status IN ('queued', 'sent')
      AND nl.created_at > timezone('utc'::text, now()) - interval '24 hours'
    ORDER BY nl.created_at DESC
    LIMIT 1;

    IF NOT FOUND THEN
      INSERT INTO public.notification_logs (
        notification_id,
        schedule_id,
        schedule_worker_id,
        worker_user_id,
        member_id,
        project_name,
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
        NULL,
        NULL,
        v_user_id,
        v_member_id,
        v_project,
        v_profile_email,
        'email',
        'project_member_invited',
        'queued',
        v_actor,
        v_idempotency_key,
        timezone('utc'::text, now())
      )
      RETURNING notification_id INTO v_notification_id;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'member_id', v_member_id,
    'notification_id', v_notification_id,
    'allowlist_added', v_allowlist_added,
    'invitation_queued', v_notification_id IS NOT NULL
  );
END;
$$;

COMMENT ON FUNCTION public.safety_upsert_project_member(text, uuid, text, text, text) IS
  'Upsert project member; external emails -> allowed_emails; queues project_member_invited when onboarding applies. Returns JSON payload for dashboard dispatch.';

GRANT EXECUTE ON FUNCTION public.safety_ensure_member_allowlist(TEXT, TEXT, TEXT) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_member_invite_should_notify(UUID, UUID, BOOLEAN, UUID) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_upsert_project_member(text, uuid, text, text, text) TO authenticated;
