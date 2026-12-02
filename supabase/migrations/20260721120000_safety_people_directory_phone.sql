-- CC Flow Web Platform — People directory: phone column + RPC extension

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS phone text;

-- Postgres cannot change RETURNS TABLE shape via CREATE OR REPLACE alone.
DROP FUNCTION IF EXISTS public.safety_admin_list_profiles_with_memberships(text, text, boolean, boolean);

CREATE FUNCTION public.safety_admin_list_profiles_with_memberships(
  p_search text DEFAULT NULL,
  p_project_name text DEFAULT NULL,
  p_managers_only boolean DEFAULT FALSE,
  p_include_inactive boolean DEFAULT FALSE
)
RETURNS TABLE (
  profile_id uuid,
  user_id uuid,
  email text,
  full_name text,
  job_title text,
  phone text,
  is_active boolean,
  memberships jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_search text := NULLIF(btrim(coalesce(p_search, '')), '');
  v_project text := NULLIF(btrim(coalesce(p_project_name, '')), '');
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Only global admins can access the people directory';
  END IF;

  RETURN QUERY
  SELECT
    p.profile_id,
    p.user_id,
    p.email,
    p.full_name,
    p.job_title,
    p.phone,
    p.is_active,
    COALESCE(
      (
        SELECT jsonb_agg(
          jsonb_build_object(
            'member_id', pm.member_id,
            'project_name', pm.project_name,
            'role', pm.role,
            'source_role', pm.source_role,
            'is_active', pm.is_active
          )
          ORDER BY pm.project_name
        )
        FROM public.project_members pm
        WHERE pm.profile_id = p.profile_id
          AND pm.is_active = TRUE
      ),
      '[]'::jsonb
    ) AS memberships
  FROM public.profiles p
  WHERE (p_include_inactive OR p.is_active = TRUE)
    AND (
      v_search IS NULL
      OR p.email ILIKE '%' || v_search || '%'
      OR coalesce(p.full_name, '') ILIKE '%' || v_search || '%'
      OR coalesce(p.job_title, '') ILIKE '%' || v_search || '%'
      OR coalesce(p.phone, '') ILIKE '%' || v_search || '%'
    )
    AND (
      v_project IS NULL
      OR EXISTS (
        SELECT 1
        FROM public.project_members pmf
        WHERE pmf.profile_id = p.profile_id
          AND pmf.project_name = v_project
          AND pmf.is_active = TRUE
      )
    )
    AND (
      NOT coalesce(p_managers_only, FALSE)
      OR EXISTS (
        SELECT 1
        FROM public.project_members pmm
        WHERE pmm.profile_id = p.profile_id
          AND pmm.role = 'manager'
          AND pmm.is_active = TRUE
      )
    )
  ORDER BY
    p.full_name NULLS LAST,
    p.email NULLS LAST;
END;
$$;

COMMENT ON FUNCTION public.safety_admin_list_profiles_with_memberships(text, text, boolean, boolean) IS
  'Admin-only: list Safety profiles (incl. phone) with active project_members memberships as JSON array.';

GRANT EXECUTE ON FUNCTION public.safety_admin_list_profiles_with_memberships(text, text, boolean, boolean) TO authenticated;
