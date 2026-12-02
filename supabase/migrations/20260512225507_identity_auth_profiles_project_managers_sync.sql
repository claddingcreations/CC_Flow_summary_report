-- Identidad plataforma: perfiles al alta en auth y managers por proyecto (operación continua)
-- CC Flow Web Platform
--
-- 0) Schema profiles: PK profile_id; user_id nullable (pre-registro sin fila en auth.users).
--    Al crear auth.users, identity_upsert_profile_minimal enlaza por lower(email) (ON CONFLICT).
--
-- 1) AFTER INSERT auth.users -> upsert en profiles; si el nombre coincide con PM o Site Supervisor en Projects, manager activo.
-- 2) AFTER INSERT OR UPDATE public."Projects" -> sincroniza project_members (manager) por nombre; desactiva managers previos del sync.
--
-- PM y Site Supervisor en Projects son nombres (texto), no emails: se resuelven contra profiles.full_name (normalizado).
-- Homonimia (mismo nombre en dos profiles con user_id no nulo): se usa el user_id menor (determinístico).

-- ---------------------------------------------------------------------------
-- 0) Alter profiles: PK profile_id, user_id nullable + FK
-- ---------------------------------------------------------------------------

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS profile_id UUID;

UPDATE public.profiles p
SET profile_id = p.user_id
WHERE p.profile_id IS NULL
  AND p.user_id IS NOT NULL;

UPDATE public.profiles p
SET profile_id = gen_random_uuid()
WHERE p.profile_id IS NULL;

ALTER TABLE public.profiles
  ALTER COLUMN profile_id SET DEFAULT gen_random_uuid();

ALTER TABLE public.profiles
  ALTER COLUMN profile_id SET NOT NULL;

ALTER TABLE public.profiles
  DROP CONSTRAINT IF EXISTS profiles_pkey;

ALTER TABLE public.profiles
  ALTER COLUMN user_id DROP NOT NULL;

ALTER TABLE public.profiles
  ADD CONSTRAINT profiles_pkey PRIMARY KEY (profile_id);

ALTER TABLE public.profiles
  DROP CONSTRAINT IF EXISTS profiles_user_id_fkey;

ALTER TABLE public.profiles
  ADD CONSTRAINT profiles_user_id_fkey
  FOREIGN KEY (user_id)
  REFERENCES auth.users(id)
  ON DELETE CASCADE;

CREATE UNIQUE INDEX IF NOT EXISTS uq_profiles_user_id_linked
  ON public.profiles (user_id)
  WHERE user_id IS NOT NULL;

COMMENT ON COLUMN public.profiles.profile_id IS 'Surrogate PK. Filas con user_id NULL = pre-registro hasta que exista auth.users.';
COMMENT ON COLUMN public.profiles.user_id IS 'FK a auth.users; NULL permitido antes de que el usuario exista en Auth.';

CREATE OR REPLACE FUNCTION public.identity_norm_display_name(value TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
    WHEN value IS NULL OR btrim(value) = '' THEN NULL
    ELSE lower(regexp_replace(btrim(value), '\s+', ' ', 'g'))
  END
$$;

CREATE OR REPLACE FUNCTION public.identity_resolve_user_id_by_profile_name(p_name TEXT)
RETURNS UUID
LANGUAGE sql
STABLE
AS $$
  SELECT p.user_id
  FROM public.profiles p
  WHERE p.is_active = TRUE
    AND p.user_id IS NOT NULL
    AND public.identity_norm_display_name(p.full_name) = public.identity_norm_display_name(p_name)
  ORDER BY p.user_id
  LIMIT 1
$$;

CREATE OR REPLACE FUNCTION public.identity_upsert_profile_minimal(
  p_user_id UUID,
  p_email TEXT,
  p_full_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_email TEXT := NULLIF(lower(btrim(coalesce(p_email, ''))), '');
  v_full_name TEXT := NULLIF(btrim(coalesce(p_full_name, '')), '');
  v_fallback_name TEXT;
BEGIN
  IF p_user_id IS NULL OR v_email IS NULL THEN
    RETURN;
  END IF;

  v_fallback_name := initcap(replace(split_part(v_email, '@', 1), '.', ' '));

  INSERT INTO public.profiles (
    user_id,
    email,
    full_name,
    job_title,
    global_role,
    is_active
  )
  VALUES (
    p_user_id,
    v_email,
    coalesce(v_full_name, v_fallback_name),
    NULL,
    'user',
    TRUE
  )
  ON CONFLICT ((lower(email))) DO UPDATE
  SET
    user_id = coalesce(public.profiles.user_id, excluded.user_id),
    email = excluded.email,
    full_name = coalesce(nullif(btrim(excluded.full_name), ''), profiles.full_name),
    is_active = TRUE,
    updated_at = now();
END;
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
  v_pm_uid UUID;
  v_sv_uid UUID;
BEGIN
  IF v_project IS NULL THEN
    RETURN;
  END IF;

  v_pm_uid := public.identity_resolve_user_id_by_profile_name(p_pm_name);
  v_sv_uid := public.identity_resolve_user_id_by_profile_name(p_supervisor_name);

  UPDATE public.project_members pm
  SET
    is_active = FALSE,
    updated_at = now()
  WHERE pm.project_name = v_project
    AND pm.role = 'manager'
    AND pm.source_role = 'project_sync'
    AND (
      (v_pm_uid IS NULL AND v_sv_uid IS NULL)
      OR pm.user_id NOT IN (
        SELECT DISTINCT x
        FROM unnest(ARRAY[v_pm_uid, v_sv_uid]) AS t(x)
        WHERE x IS NOT NULL
      )
    );

  INSERT INTO public.project_members (
    project_name,
    user_id,
    role,
    source_role,
    is_active
  )
  SELECT DISTINCT
    v_project,
    uid,
    'manager',
    'project_sync',
    TRUE
  FROM unnest(ARRAY[v_pm_uid, v_sv_uid]) AS u(uid)
  WHERE uid IS NOT NULL
  ON CONFLICT (project_name, user_id) DO UPDATE
  SET
    role = 'manager',
    source_role = CASE
      WHEN project_members.source_role = 'manual' THEN project_members.source_role
      ELSE 'project_sync'
    END,
    is_active = TRUE,
    updated_at = now();
END;
$$;

CREATE OR REPLACE FUNCTION public.identity_on_projects_row_sync_managers()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_name TEXT;
  v_pm TEXT;
  v_sv TEXT;
BEGIN
  v_name := to_jsonb(NEW) ->> 'Name';
  v_pm := to_jsonb(NEW) ->> 'PM';
  v_sv := to_jsonb(NEW) ->> 'Site Supervisor';

  PERFORM public.identity_sync_project_managers_from_names(v_name, v_pm, v_sv);
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_identity_projects_sync_managers
AFTER INSERT OR UPDATE ON public."Projects"
FOR EACH ROW
EXECUTE FUNCTION public.identity_on_projects_row_sync_managers();

CREATE OR REPLACE FUNCTION public.identity_on_auth_user_created()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_email TEXT := NULLIF(lower(btrim(coalesce(NEW.email, ''))), '');
  v_display TEXT;
BEGIN
  IF v_email IS NULL THEN
    RETURN NEW;
  END IF;

  v_display := coalesce(
    nullif(btrim(coalesce(NEW.raw_user_meta_data ->> 'full_name', NEW.raw_user_meta_data ->> 'name')), ''),
    initcap(replace(split_part(v_email, '@', 1), '.', ' '))
  );

  PERFORM public.identity_upsert_profile_minimal(NEW.id, NEW.email, v_display);

  PERFORM public.identity_sync_project_managers_from_names(p."Name", p."PM", p."Site Supervisor")
  FROM public."Projects" p
  WHERE public.identity_norm_display_name(p."PM") = public.identity_norm_display_name(v_display)
     OR public.identity_norm_display_name(p."Site Supervisor") = public.identity_norm_display_name(v_display);

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_identity_auth_user_created_profile
AFTER INSERT ON auth.users
FOR EACH ROW
EXECUTE FUNCTION public.identity_on_auth_user_created();;
