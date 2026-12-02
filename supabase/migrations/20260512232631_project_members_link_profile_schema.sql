-- project_members link profile parte 1/2: columnas, backfill, FK, unique
ALTER TABLE public.project_members
  ADD COLUMN IF NOT EXISTS profile_id UUID REFERENCES public.profiles(profile_id) ON DELETE CASCADE;

UPDATE public.project_members pm
SET profile_id = p.profile_id
FROM public.profiles p
WHERE pm.profile_id IS NULL
  AND p.user_id = pm.user_id;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.profile_id IS NULL) THEN
    RAISE EXCEPTION
      'project_members: quedaron filas sin profile_id tras backfill. Corregir o crear profiles antes de reintentar.';
  END IF;
END $$;

ALTER TABLE public.project_members
  ALTER COLUMN profile_id SET NOT NULL;

CREATE INDEX IF NOT EXISTS idx_project_members_profile_id
  ON public.project_members (profile_id);

ALTER TABLE public.project_members
  DROP CONSTRAINT IF EXISTS project_members_user_id_fkey;

ALTER TABLE public.project_members
  ALTER COLUMN user_id DROP NOT NULL;

ALTER TABLE public.project_members
  ADD CONSTRAINT project_members_user_id_fkey
  FOREIGN KEY (user_id)
  REFERENCES auth.users(id)
  ON DELETE CASCADE;

ALTER TABLE public.project_members
  DROP CONSTRAINT IF EXISTS uq_project_members_project_user;

ALTER TABLE public.project_members
  ADD CONSTRAINT uq_project_members_project_profile UNIQUE (project_name, profile_id);;
