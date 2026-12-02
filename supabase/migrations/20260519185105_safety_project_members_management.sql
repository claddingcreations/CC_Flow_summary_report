-- Project members management (managers/admin): list, add, update role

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
      AND pm.role = 'manager'
      AND pm.is_active = TRUE
  );
$$;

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

  IF NOT public.safety_user_can_manage_project(v_project) THEN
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
  ORDER BY
    CASE pm.role WHEN 'manager' THEN 0 ELSE 1 END,
    p.full_name NULLS LAST,
    p.email NULLS LAST;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_upsert_project_member(
  p_project_name text,
  p_profile_id uuid DEFAULT NULL,
  p_email text DEFAULT NULL,
  p_full_name text DEFAULT NULL,
  p_role text DEFAULT 'worker'
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project text := btrim(p_project_name);
  v_role text := lower(btrim(COALESCE(p_role, 'worker')));
  v_p_id uuid := p_profile_id;
  v_email text := NULLIF(lower(btrim(COALESCE(p_email, ''))), '');
  v_full_name text := NULLIF(btrim(COALESCE(p_full_name, '')), '');
  v_user_id uuid;
  v_member_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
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
      full_name = COALESCE(NULLIF(EXCLUDED.full_name, ''), public.profiles.full_name),
      updated_at = timezone('utc'::text, now())
    RETURNING profile_id INTO v_p_id;
  END IF;

  SELECT p.user_id
  INTO v_user_id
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
    user_id = COALESCE(EXCLUDED.user_id, public.project_members.user_id),
    role = EXCLUDED.role,
    source_role = CASE
      WHEN public.project_members.source_role = 'manual' THEN 'manual'
      WHEN EXCLUDED.role = 'manager' THEN COALESCE(public.project_members.source_role, 'manual')
      ELSE public.project_members.source_role
    END,
    updated_at = timezone('utc'::text, now())
  RETURNING member_id INTO v_member_id;

  RETURN v_member_id;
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

  IF v_role NOT IN ('manager', 'worker') THEN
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

  IF NOT public.safety_user_can_manage_project(v_project) THEN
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

GRANT EXECUTE ON FUNCTION public.safety_user_can_manage_project(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.safety_list_project_members(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.safety_upsert_project_member(text, uuid, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.safety_update_project_member_role(uuid, text) TO authenticated;;
