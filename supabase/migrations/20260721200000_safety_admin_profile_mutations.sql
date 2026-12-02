-- CC Flow Web Platform — Safety People directory: admin profile update RPCs

SET check_function_bodies = off;

CREATE OR REPLACE FUNCTION public.safety_admin_update_profile(
  p_profile_id uuid,
  p_full_name text DEFAULT NULL,
  p_job_title text DEFAULT NULL,
  p_phone text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Only global admins can update profiles';
  END IF;

  IF p_profile_id IS NULL THEN
    RAISE EXCEPTION 'Profile id is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.profile_id = p_profile_id
  ) THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;

  UPDATE public.profiles p
  SET
    full_name = nullif(btrim(coalesce(p_full_name, '')), ''),
    job_title = nullif(btrim(coalesce(p_job_title, '')), ''),
    phone = nullif(btrim(coalesce(p_phone, '')), ''),
    updated_at = timezone('utc'::text, now())
  WHERE p.profile_id = p_profile_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_admin_set_profile_active(
  p_profile_id uuid,
  p_is_active boolean
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Only global admins can update profile status';
  END IF;

  IF p_profile_id IS NULL THEN
    RAISE EXCEPTION 'Profile id is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.profile_id = p_profile_id
  ) THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;

  IF coalesce(p_is_active, FALSE) = FALSE AND EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.profile_id = p_profile_id
      AND p.user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Cannot deactivate your own profile';
  END IF;

  UPDATE public.profiles p
  SET
    is_active = coalesce(p_is_active, FALSE),
    updated_at = timezone('utc'::text, now())
  WHERE p.profile_id = p_profile_id;
END;
$$;

COMMENT ON FUNCTION public.safety_admin_update_profile(uuid, text, text, text) IS
  'Global admin: update profile name, job title, and phone.';

COMMENT ON FUNCTION public.safety_admin_set_profile_active(uuid, boolean) IS
  'Global admin: activate or deactivate a Safety profile.';

GRANT EXECUTE ON FUNCTION public.safety_admin_update_profile(uuid, text, text, text) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_admin_set_profile_active(uuid, boolean) TO authenticated;
