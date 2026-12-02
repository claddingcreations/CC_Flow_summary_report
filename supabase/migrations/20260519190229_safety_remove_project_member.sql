-- Soft-remove project members (managers/admin only)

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
    AND pm.is_active = TRUE
  ORDER BY
    CASE pm.role WHEN 'manager' THEN 0 ELSE 1 END,
    p.full_name NULLS LAST,
    p.email NULLS LAST;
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

  IF NOT public.safety_user_can_manage_project(v_project) THEN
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

GRANT EXECUTE ON FUNCTION public.safety_remove_project_member(uuid) TO authenticated;;
