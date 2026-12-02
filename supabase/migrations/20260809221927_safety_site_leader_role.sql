-- Site Leader project role (coexists with manager).
-- site_leader: same schedule/pre-start powers as manager; Manage members = manager|admin only.
-- AppSheet sync unchanged (still inserts manager).

SET check_function_bodies = off;

-- ---------------------------------------------------------------------------
-- 1) CHECK: allow site_leader
-- ---------------------------------------------------------------------------

ALTER TABLE public.project_members
  DROP CONSTRAINT IF EXISTS chk_project_members_role;

ALTER TABLE public.project_members
  ADD CONSTRAINT chk_project_members_role
  CHECK (role = ANY (ARRAY['manager'::text, 'site_leader'::text, 'worker'::text]));

-- ---------------------------------------------------------------------------
-- 2) Helpers: manager array also matches site_leader (RLS + most RPCs)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.has_project_role(project_name_param TEXT, allowed_roles TEXT[])
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.project_members pm
    JOIN public.profiles pr ON pr.profile_id = pm.profile_id
    WHERE pm.project_name = project_name_param
      AND pr.user_id = auth.uid()
      AND pr.is_active = TRUE
      AND pm.is_active = TRUE
      AND (
        allowed_roles IS NULL
        OR pm.role = ANY (allowed_roles)
        OR (
          'manager' = ANY (allowed_roles)
          AND pm.role = 'site_leader'
        )
      )
  )
$$;

CREATE OR REPLACE FUNCTION public.has_any_project_role(allowed_roles TEXT[])
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT
  public.is_global_admin()
  OR EXISTS (
    SELECT 1
    FROM public.project_members pm
    JOIN public.profiles pr ON pr.profile_id = pm.profile_id
    WHERE pr.user_id = auth.uid()
      AND pr.is_active = TRUE
      AND pm.is_active = TRUE
      AND (
        allowed_roles IS NULL
        OR pm.role = ANY (allowed_roles)
        OR (
          'manager' = ANY (allowed_roles)
          AND pm.role = 'site_leader'
        )
      )
  )
$$;

-- ---------------------------------------------------------------------------
-- 3) can_manage_project (schedules / pre-start) vs can_manage_members
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_user_can_manage_project(p_project_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.user_id = auth.uid()
      AND p.global_role = 'admin'
      AND p.is_active = TRUE
  )
  OR EXISTS (
    SELECT 1
    FROM public.project_members pm
    WHERE pm.project_name = btrim(p_project_name)
      AND pm.user_id = auth.uid()
      AND pm.role IN ('manager', 'site_leader')
      AND pm.is_active = TRUE
  );
$$;

CREATE OR REPLACE FUNCTION public.safety_user_can_manage_project_members(p_project_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.user_id = auth.uid()
      AND p.global_role = 'admin'
      AND p.is_active = TRUE
  )
  OR EXISTS (
    SELECT 1
    FROM public.project_members pm
    WHERE pm.project_name = btrim(p_project_name)
      AND pm.user_id = auth.uid()
      AND pm.role = 'manager'
      AND pm.is_active = TRUE
  );
$$;

COMMENT ON FUNCTION public.safety_user_can_manage_project_members(text) IS
  'TRUE when auth user is global admin or active manager on the project (not site_leader).';

GRANT EXECUTE ON FUNCTION public.safety_user_can_manage_project_members(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.safety_can_manage_schedule(p_schedule_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH target_schedule AS (
    SELECT s.project_name
    FROM public.schedules s
    WHERE s.schedule_id = p_schedule_id
    LIMIT 1
  )
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.user_id = auth.uid()
      AND p.global_role = 'admin'
      AND p.is_active = true
  )
  OR EXISTS (
    SELECT 1
    FROM target_schedule ts
    JOIN public.project_members pm
      ON pm.project_name = ts.project_name
    WHERE pm.user_id = auth.uid()
      AND pm.role IN ('manager', 'site_leader')
      AND pm.is_active = true
  );
$$;

-- ---------------------------------------------------------------------------
-- 4) Escalation list: managers on a project (site_leader may call)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_list_project_managers(p_project_name text)
RETURNS TABLE (
  member_id uuid,
  full_name text,
  email text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project text := btrim(p_project_name);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  -- Site leaders (and managers/admin) can see who to ask for Manage members.
  IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers, site leaders, or admin can view project managers';
  END IF;

  RETURN QUERY
  SELECT
    pm.member_id,
    p.full_name,
    p.email
  FROM public.project_members pm
  JOIN public.profiles p ON p.profile_id = pm.profile_id
  WHERE pm.project_name = v_project
    AND pm.is_active = TRUE
    AND pm.role = 'manager'
  ORDER BY
    p.full_name NULLS LAST,
    p.email NULLS LAST;
END;
$$;

COMMENT ON FUNCTION public.safety_list_project_managers(text) IS
  'Lists active Managers on a project for Site Leader escalation (Manage members denied).';

GRANT EXECUTE ON FUNCTION public.safety_list_project_managers(text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 5) Member RPCs: members gate + accept site_leader role value
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_list_project_members(p_project_name text)
RETURNS TABLE (
  member_id uuid,
  project_name text,
  profile_id uuid,
  user_id uuid,
  full_name text,
  email text,
  job_title text,
  role text,
  source_role text,
  is_active boolean,
  created_at timestamptz,
  updated_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project text := btrim(p_project_name);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF NOT public.safety_user_can_manage_project_members(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can view project members';
  END IF;

  RETURN QUERY
  SELECT
    pm.member_id,
    pm.project_name,
    pm.profile_id,
    pm.user_id,
    p.full_name,
    p.email,
    p.job_title,
    pm.role,
    pm.source_role,
    pm.is_active,
    pm.created_at,
    pm.updated_at
  FROM public.project_members pm
  JOIN public.profiles p ON p.profile_id = pm.profile_id
  WHERE pm.project_name = v_project
    AND pm.is_active = TRUE
  ORDER BY
    CASE pm.role
      WHEN 'manager' THEN 0
      WHEN 'site_leader' THEN 1
      ELSE 2
    END,
    p.full_name NULLS LAST,
    p.email NULLS LAST;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_update_project_member_role(
  p_member_id uuid,
  p_role text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text := lower(btrim(COALESCE(p_role, '')));
  v_project text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_member_id IS NULL THEN
    RAISE EXCEPTION 'Member id is required';
  END IF;

  IF v_role NOT IN ('manager', 'site_leader', 'worker') THEN
    RAISE EXCEPTION 'Invalid role';
  END IF;

  SELECT pm.project_name
  INTO v_project
  FROM public.project_members pm
  WHERE pm.member_id = p_member_id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Project member not found';
  END IF;

  IF NOT public.safety_user_can_manage_project_members(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can update project members';
  END IF;

  UPDATE public.project_members pm
  SET
    role = v_role,
    is_active = TRUE,
    updated_at = timezone('utc'::text, now())
  WHERE pm.member_id = p_member_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_remove_project_member(p_member_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project text;
  v_role text;
  v_active_manager_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_member_id IS NULL THEN
    RAISE EXCEPTION 'Member id is required';
  END IF;

  SELECT pm.project_name, pm.role
  INTO v_project, v_role
  FROM public.project_members pm
  WHERE pm.member_id = p_member_id
    AND pm.is_active = TRUE
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active project member not found';
  END IF;

  IF NOT public.safety_user_can_manage_project_members(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can remove project members';
  END IF;

  IF v_role = 'manager' THEN
    SELECT COUNT(*)
    INTO v_active_manager_count
    FROM public.project_members pm
    WHERE pm.project_name = v_project
      AND pm.role = 'manager'
      AND pm.is_active = TRUE;

    IF v_active_manager_count <= 1 THEN
      RAISE EXCEPTION 'Cannot remove the last manager for this project';
    END IF;
  END IF;

  UPDATE public.project_members pm
  SET
    is_active = FALSE,
    updated_at = timezone('utc'::text, now())
  WHERE pm.member_id = p_member_id;
END;
$$;

-- Upsert: keep invite/allowlist behavior; gate = members; role may be site_leader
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

  IF NOT public.safety_user_can_manage_project_members(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can manage project members';
  END IF;

  IF v_role NOT IN ('manager', 'site_leader', 'worker') THEN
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
      WHEN excluded.role IN ('manager', 'site_leader') THEN coalesce(public.project_members.source_role, 'manual')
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
    'should_notify', v_should_notify,
    'allowlist_added', v_allowlist_added
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.safety_upsert_project_member(text, uuid, text, text, text) TO authenticated;

-- Member invite notification SELECT: managers only (not site_leader)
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
    AND public.safety_user_can_manage_project_members(project_name)
  )
);

-- ---------------------------------------------------------------------------
-- 6) schedule_workers SELECT: site_leader sees roster
-- ---------------------------------------------------------------------------

DROP POLICY IF EXISTS schedule_workers_select_safety ON public.schedule_workers;

CREATE POLICY schedule_workers_select_safety
  ON public.schedule_workers
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      LEFT JOIN public.project_members pm
        ON pm.project_name = s.project_name
       AND pm.user_id = auth.uid()
       AND pm.is_active = TRUE
      LEFT JOIN public.profiles p
        ON p.user_id = auth.uid()
      WHERE s.schedule_id = schedule_workers.schedule_id
        AND (
          schedule_workers.recipient_user_id = auth.uid()
          OR (
            schedule_workers.recipient_user_id IS NULL
            AND schedule_workers.profile_id IS NOT NULL
            AND EXISTS (
              SELECT 1
              FROM public.profiles pr
              WHERE pr.profile_id = schedule_workers.profile_id
                AND pr.user_id = auth.uid()
            )
          )
          OR pm.role IN ('manager', 'site_leader')
          OR (p.global_role = 'admin' AND p.is_active = TRUE)
        )
    )
  );

-- ---------------------------------------------------------------------------
-- 7) Create schedule / series: use can_manage_project; preserve site_leader
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_create_schedule_with_recipients(
  p_project_name text,
  p_document_version_id uuid,
  p_due_at timestamp with time zone,
  p_allow_late_sign boolean,
  p_notes text,
  p_recipients jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_schedule_id UUID;
  v_uid UUID := auth.uid();
  v_project TEXT := btrim(p_project_name);
  v_inserted INTEGER := 0;
  item JSONB;
  v_r_uid UUID;
  v_p_id UUID;
  v_email TEXT;
  v_full_name TEXT;
  v_ms public.safety_membership_state;
  v_inv public.safety_invitation_status;
  v_prof_uid UUID;
  v_prof_email TEXT;
BEGIN
  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF p_document_version_id IS NULL THEN
    RAISE EXCEPTION 'Document version is required';
  END IF;

  IF p_recipients IS NULL OR jsonb_typeof(p_recipients) <> 'array' OR jsonb_array_length(p_recipients) = 0 THEN
    RAISE EXCEPTION 'At least one recipient is required';
  END IF;

  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can create schedules';
  END IF;

  INSERT INTO public.schedules (
    project_name,
    document_version_id,
    status,
    due_at,
    allow_late_sign,
    notes,
    created_by,
    updated_by
  ) VALUES (
    v_project,
    p_document_version_id,
    'active',
    p_due_at,
    COALESCE(p_allow_late_sign, TRUE),
    NULLIF(btrim(COALESCE(p_notes, '')), ''),
    v_uid,
    v_uid
  )
  RETURNING schedule_id INTO v_schedule_id;

  DROP TABLE IF EXISTS tmp_safety_schedule_recipients;
  CREATE TEMP TABLE tmp_safety_schedule_recipients (
    recipient_user_id UUID,
    profile_id UUID,
    recipient_email TEXT,
    recipient_full_name TEXT,
    membership_state public.safety_membership_state,
    invitation_status public.safety_invitation_status
  ) ON COMMIT DROP;

  FOR item IN SELECT elem FROM jsonb_array_elements(p_recipients) AS t(elem)
  LOOP
    v_r_uid := NULL;
    v_p_id := NULL;
    v_email := NULL;
    v_full_name := NULL;

    IF (item->>'recipient_user_id') ~* '^[0-9a-fA-F-]{36}$' THEN
      v_r_uid := (item->>'recipient_user_id')::uuid;
    END IF;

    IF (item->>'profile_id') ~* '^[0-9a-fA-F-]{36}$' THEN
      v_p_id := (item->>'profile_id')::uuid;
    END IF;

    v_email := NULLIF(lower(btrim(item->>'recipient_email')), '');
    v_full_name := NULLIF(btrim(item->>'recipient_full_name'), '');

    IF item->>'membership_state' IN ('project_member', 'non_member') THEN
      v_ms := (item->>'membership_state')::public.safety_membership_state;
    ELSE
      v_ms := 'non_member'::public.safety_membership_state;
    END IF;

    IF item->>'invitation_status' IN ('requested', 'invited', 'joined', 'signed', 'failed', 'cancelled') THEN
      v_inv := (item->>'invitation_status')::public.safety_invitation_status;
    ELSE
      v_inv := 'requested'::public.safety_invitation_status;
    END IF;

    IF v_p_id IS NOT NULL THEN
      SELECT p.user_id, lower(btrim(p.email))
      INTO v_prof_uid, v_prof_email
      FROM public.profiles p
      WHERE p.profile_id = v_p_id
      LIMIT 1;
      IF NOT FOUND THEN
        CONTINUE;
      END IF;
      v_r_uid := COALESCE(v_r_uid, v_prof_uid);
      v_email := COALESCE(v_email, v_prof_email);
    ELSIF v_r_uid IS NOT NULL THEN
      SELECT p.profile_id, lower(btrim(p.email))
      INTO v_p_id, v_prof_email
      FROM public.profiles p
      WHERE p.user_id = v_r_uid
      LIMIT 1;
      IF NOT FOUND THEN
        CONTINUE;
      END IF;
      v_email := COALESCE(v_email, v_prof_email);
    ELSIF v_email IS NOT NULL AND position('@' IN v_email) > 1 THEN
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
        NULLIF(v_full_name, ''),
        'Recent Labourer',
        'user',
        TRUE
      )
      ON CONFLICT ((lower(email)))
      DO UPDATE SET
        is_active = TRUE,
        full_name = COALESCE(NULLIF(EXCLUDED.full_name, ''), public.profiles.full_name),
        updated_at = timezone('utc'::text, now())
      RETURNING profile_id INTO v_p_id;

      SELECT p.user_id, lower(btrim(p.email))
      INTO v_prof_uid, v_prof_email
      FROM public.profiles p
      WHERE p.profile_id = v_p_id
      LIMIT 1;

      v_r_uid := v_prof_uid;
      v_email := COALESCE(v_email, v_prof_email);
    ELSE
      CONTINUE;
    END IF;

    IF v_p_id IS NULL THEN
      CONTINUE;
    END IF;

    INSERT INTO tmp_safety_schedule_recipients (
      recipient_user_id,
      profile_id,
      recipient_email,
      recipient_full_name,
      membership_state,
      invitation_status
    )
    VALUES (
      v_r_uid,
      v_p_id,
      v_email,
      v_full_name,
      v_ms,
      v_inv
    );
  END LOOP;

  DELETE FROM tmp_safety_schedule_recipients d
  WHERE d.ctid IN (
    SELECT x.ctid
    FROM (
      SELECT ctid,
        row_number() OVER (PARTITION BY profile_id ORDER BY ctid) AS rn
      FROM tmp_safety_schedule_recipients
    ) x
    WHERE x.rn > 1
  );

  INSERT INTO public.project_members (
    project_name,
    profile_id,
    user_id,
    role,
    source_role,
    is_active
  )
  SELECT DISTINCT ON (sr.profile_id)
    v_project,
    sr.profile_id,
    p.user_id,
    'worker',
    'schedule_invite',
    TRUE
  FROM tmp_safety_schedule_recipients sr
  JOIN public.profiles p ON p.profile_id = sr.profile_id
  ON CONFLICT (project_name, profile_id) DO UPDATE
  SET
    is_active = TRUE,
    user_id = COALESCE(public.project_members.user_id, excluded.user_id),
    role = CASE
      WHEN public.project_members.role IN ('manager', 'site_leader') THEN public.project_members.role
      ELSE 'worker'
    END,
    source_role = CASE
      WHEN public.project_members.role IN ('manager', 'site_leader') THEN public.project_members.source_role
      WHEN public.project_members.source_role = 'manual' THEN public.project_members.source_role
      ELSE COALESCE(public.project_members.source_role, excluded.source_role)
    END,
    updated_at = timezone('utc'::text, now());

  WITH upsert_allowlist AS (
    INSERT INTO public.allowed_emails (email, is_active, note)
    SELECT DISTINCT
      lower(btrim(COALESCE(sr.recipient_email, p.email))),
      TRUE,
      format('Safety Request Signature invite for project %s', v_project)
    FROM tmp_safety_schedule_recipients sr
    JOIN public.profiles p ON p.profile_id = sr.profile_id
    WHERE COALESCE(sr.recipient_email, p.email) IS NOT NULL
      AND btrim(COALESCE(sr.recipient_email, p.email)) <> ''
      AND public.allowed_email_row_needed(lower(btrim(COALESCE(sr.recipient_email, p.email))))
    ON CONFLICT (email) DO UPDATE
      SET is_active = TRUE,
          note = excluded.note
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
      v_schedule_id,
      COALESCE(sr.recipient_user_id, p.user_id),
      sr.profile_id,
      lower(btrim(COALESCE(sr.recipient_email, p.email))),
      sr.recipient_full_name,
      CASE
        WHEN EXISTS (
          SELECT 1
          FROM public.project_members pm
          WHERE pm.project_name = v_project
            AND pm.is_active = TRUE
            AND pm.role = 'worker'
            AND (
              (COALESCE(sr.recipient_user_id, p.user_id) IS NOT NULL
                AND pm.user_id IS NOT DISTINCT FROM COALESCE(sr.recipient_user_id, p.user_id))
              OR (sr.profile_id IS NOT NULL AND pm.profile_id = sr.profile_id)
            )
        ) THEN 'project_member'::public.safety_membership_state
        ELSE sr.membership_state
      END AS resolved_membership_state,
      CASE
        WHEN sr.invitation_status = 'requested' AND COALESCE(sr.recipient_user_id, p.user_id) IS NULL THEN 'invited'::public.safety_invitation_status
        ELSE sr.invitation_status
      END AS invitation_status,
      CASE
        WHEN sr.invitation_status = 'signed' THEN 'signed'
        ELSE 'pending'
      END AS status,
      v_uid,
      CASE
        WHEN (COALESCE(sr.recipient_user_id, p.user_id) IS NULL) OR sr.invitation_status IN ('invited', 'joined', 'signed')
          THEN timezone('utc'::text, now())
        ELSE NULL
      END AS invited_at,
      CASE
        WHEN sr.invitation_status IN ('joined', 'signed') THEN timezone('utc'::text, now())
        ELSE NULL
      END AS joined_at
    FROM tmp_safety_schedule_recipients sr
    JOIN public.profiles p ON p.profile_id = sr.profile_id
    ON CONFLICT DO NOTHING
    RETURNING schedule_worker_id
  )
  SELECT COUNT(*) INTO v_inserted
  FROM inserted;

  IF v_inserted = 0 THEN
    DELETE FROM public.schedules WHERE schedule_id = v_schedule_id;
    RAISE EXCEPTION 'No valid recipients found';
  END IF;

  RETURN v_schedule_id;
END;
$function$;

-- Patch series create auth check only via full replace of the auth block:
-- load and replace function body would be huge; use a thin wrapper pattern by
-- recreating with safety_user_can_manage_project — dump current and patch.

DO $$
DECLARE
  v_def text;
  v_new text;
BEGIN
  SELECT pg_get_functiondef(p.oid)
  INTO v_def
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'safety_create_schedule_series_with_recipients'
  LIMIT 1;

  IF v_def IS NULL THEN
    RAISE NOTICE 'safety_create_schedule_series_with_recipients not found — skip';
    RETURN;
  END IF;

  v_new := regexp_replace(
    v_def,
    $re$IF NOT \(\s*EXISTS \(\s*SELECT 1\s*FROM public\.profiles p\s*WHERE p\.user_id = v_uid\s*AND p\.global_role = 'admin'\s*AND p\.is_active = TRUE\s*\)\s*OR EXISTS \(\s*SELECT 1\s*FROM public\.project_members pm\s*WHERE pm\.project_name = v_project\s*AND pm\.user_id = v_uid\s*AND pm\.role = 'manager'\s*AND pm\.is_active = TRUE\s*\)\s*\) THEN\s*RAISE EXCEPTION 'Only managers/admin can create recurring programs';\s*END IF;$re$,
    $re$IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can create recurring programs';
  END IF;$re$,
    'n'
  );

  IF v_new = v_def THEN
    -- Fallback: simpler replace of role check line
    v_new := replace(
      v_def,
      'AND pm.role = ''manager''',
      'AND pm.role IN (''manager'', ''site_leader'')'
    );
  END IF;

  IF v_new IS DISTINCT FROM v_def THEN
    EXECUTE v_new;
  END IF;
END;
$$;
