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
        OR pm.role = ANY(allowed_roles)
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
        OR pm.role = ANY(allowed_roles)
      )
  )
$$;;
