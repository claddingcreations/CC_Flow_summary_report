CREATE OR REPLACE FUNCTION public.identity_resolve_profile_id_by_profile_name(p_name TEXT)
RETURNS UUID
LANGUAGE sql
STABLE
AS $$
  SELECT p.profile_id
  FROM public.profiles p
  WHERE p.is_active = TRUE
    AND public.identity_norm_display_name(p.full_name) = public.identity_norm_display_name(p_name)
  ORDER BY p.profile_id
  LIMIT 1
$$;

CREATE OR REPLACE FUNCTION public.identity_sync_project_managers_from_names(
  p_project_name TEXT,
  p_pm_name TEXT,
  p_supervisor_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_project TEXT := nullif(btrim(p_project_name), '');
  v_pm_pid UUID;
  v_sv_pid UUID;
BEGIN
  IF v_project IS NULL THEN
    RETURN;
  END IF;

  v_pm_pid := public.identity_resolve_profile_id_by_profile_name(p_pm_name);
  v_sv_pid := public.identity_resolve_profile_id_by_profile_name(p_supervisor_name);

  UPDATE public.project_members pm
  SET
    is_active = FALSE,
    updated_at = now()
  WHERE pm.project_name = v_project
    AND pm.role = 'manager'
    AND pm.source_role = 'project_sync'
    AND (
      NOT EXISTS (
        SELECT 1
        FROM unnest(ARRAY[v_pm_pid, v_sv_pid]) AS t(pid)
        WHERE pid IS NOT NULL
      )
      OR pm.profile_id NOT IN (
        SELECT pid
        FROM unnest(ARRAY[v_pm_pid, v_sv_pid]) AS t(pid)
        WHERE pid IS NOT NULL
      )
    );

  INSERT INTO public.project_members (
    project_name,
    profile_id,
    user_id,
    role,
    source_role,
    is_active
  )
  SELECT DISTINCT
    v_project,
    pr.profile_id,
    pr.user_id,
    'manager',
    'project_sync',
    TRUE
  FROM public.profiles pr
  WHERE pr.is_active = TRUE
    AND pr.profile_id IN (
      SELECT pid
      FROM unnest(ARRAY[v_pm_pid, v_sv_pid]) AS t(pid)
      WHERE pid IS NOT NULL
    )
  ON CONFLICT (project_name, profile_id) DO UPDATE
  SET
    user_id = coalesce(public.project_members.user_id, excluded.user_id),
    role = 'manager',
    source_role = CASE
      WHEN project_members.source_role = 'manual' THEN project_members.source_role
      ELSE 'project_sync'
    END,
    is_active = TRUE,
    updated_at = now();
END;
$$;;
