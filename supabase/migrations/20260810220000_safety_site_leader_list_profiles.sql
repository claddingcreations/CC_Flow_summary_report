-- Site Leader: allow listing active profiles and project roster for schedule recipients.
-- Root cause: safety_list_active_profiles gated on can_manage_any_project() which only
-- checked manager|admin; site_leader could create schedules but saw an empty picker.

SET check_function_bodies = off;

-- ---------------------------------------------------------------------------
-- 1) can_manage_any_project: include site_leader (allowed_emails + profile list gate)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.can_manage_any_project()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.user_id = auth.uid()
        AND p.global_role = 'admin'
        AND p.is_active = TRUE
    )
    OR EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.user_id = auth.uid()
        AND pm.role IN ('manager', 'site_leader')
        AND pm.is_active = TRUE
    );
$$;

COMMENT ON FUNCTION public.can_manage_any_project() IS
  'TRUE when auth user is global admin or active manager/site_leader on at least one project.';

-- ---------------------------------------------------------------------------
-- 2) safety_list_active_profiles: project-scoped auth + is_project_member flag
-- ---------------------------------------------------------------------------

-- Return type changes require DROP (CREATE OR REPLACE cannot alter OUT columns).
DROP FUNCTION IF EXISTS public.safety_list_active_profiles(TEXT, TEXT, TEXT, INTEGER);

CREATE OR REPLACE FUNCTION public.safety_list_active_profiles(
  p_project_name TEXT,
  p_search TEXT DEFAULT NULL,
  p_job_title TEXT DEFAULT NULL,
  p_limit INTEGER DEFAULT 300
)
RETURNS TABLE (
  profile_id UUID,
  user_id UUID,
  email TEXT,
  full_name TEXT,
  job_title TEXT,
  is_project_worker BOOLEAN,
  is_project_member BOOLEAN
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH params AS (
    SELECT
      NULLIF(btrim(p_project_name), '') AS project_name,
      NULLIF(lower(btrim(COALESCE(p_search, ''))), '') AS q,
      NULLIF(lower(btrim(COALESCE(p_job_title, ''))), '') AS jt,
      LEAST(GREATEST(COALESCE(p_limit, 300), 1), 500) AS lim
  )
  SELECT
    p.profile_id,
    p.user_id,
    p.email,
    p.full_name,
    p.job_title,
    EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.project_name = pr.project_name
        AND pm.is_active = TRUE
        AND pm.role = 'worker'
        AND (
          (pm.profile_id IS NOT NULL AND pm.profile_id = p.profile_id)
          OR (
            pm.user_id IS NOT NULL
            AND p.user_id IS NOT NULL
            AND pm.user_id = p.user_id
          )
        )
    ) AS is_project_worker,
    EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.project_name = pr.project_name
        AND pm.is_active = TRUE
        AND (
          (pm.profile_id IS NOT NULL AND pm.profile_id = p.profile_id)
          OR (
            pm.user_id IS NOT NULL
            AND p.user_id IS NOT NULL
            AND pm.user_id = p.user_id
          )
        )
    ) AS is_project_member
  FROM public.profiles p
  CROSS JOIN params pr
  WHERE pr.project_name IS NOT NULL
    AND (
      public.is_global_admin()
      OR public.safety_user_can_manage_project(pr.project_name)
    )
    AND p.is_active = TRUE
    AND p.email IS NOT NULL
    AND btrim(p.email) <> ''
    AND (
      pr.q IS NULL
      OR lower(coalesce(p.full_name, '')) LIKE '%' || pr.q || '%'
      OR lower(p.email) LIKE '%' || pr.q || '%'
    )
    AND (
      pr.jt IS NULL
      OR lower(coalesce(p.job_title, '')) LIKE '%' || pr.jt || '%'
    )
  ORDER BY coalesce(nullif(btrim(p.full_name), ''), p.email)
  LIMIT (SELECT lim FROM params);
$$;

COMMENT ON FUNCTION public.safety_list_active_profiles(text, text, text, integer) IS
  'Active profiles for schedule recipient picker; requires admin or can_manage_project on the project.';

GRANT EXECUTE ON FUNCTION public.safety_list_active_profiles(TEXT, TEXT, TEXT, INTEGER) TO authenticated;

-- ---------------------------------------------------------------------------
-- 3) safety_list_project_members: site_leader may read roster (mutations still gated)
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

  IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers, site leaders, or admin can view project members';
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

COMMENT ON FUNCTION public.safety_list_project_members(text) IS
  'Lists active project members for schedule/member UIs; read allowed for manager, site_leader, admin.';
