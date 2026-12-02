-- CC Flow Web Platform — Deactivate profile also revokes Supabase Auth access
--
-- When a global admin deactivates a profile:
--   - profiles.is_active = false
--   - auth.users banned + sessions / refresh tokens cleared
--   - allowed_emails.is_active = false when a row exists (external allowlist)
--
-- Reactivate reverses auth ban and allowlist row (if present).
-- Does not delete auth.users (re-signup would reactivate profile via identity_upsert_profile_minimal).

SET check_function_bodies = off;

CREATE OR REPLACE FUNCTION public.identity_set_auth_user_platform_access(
  p_user_id uuid,
  p_email text,
  p_allow_access boolean
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
BEGIN
  IF p_user_id IS NULL THEN
    RETURN;
  END IF;

  IF coalesce(p_allow_access, false) THEN
    UPDATE auth.users u
    SET banned_until = NULL
    WHERE u.id = p_user_id;

    IF v_email IS NOT NULL THEN
      UPDATE public.allowed_emails ae
      SET
        is_active = TRUE,
        updated_at = timezone('utc'::text, now())
      WHERE ae.email = v_email;
    END IF;

    RETURN;
  END IF;

  UPDATE auth.users u
  SET banned_until = 'infinity'::timestamptz
  WHERE u.id = p_user_id;

  DELETE FROM auth.sessions s
  WHERE s.user_id = p_user_id;

  DELETE FROM auth.refresh_tokens rt
  WHERE rt.user_id = p_user_id::text;

  IF v_email IS NOT NULL THEN
    UPDATE public.allowed_emails ae
    SET
      is_active = FALSE,
      updated_at = timezone('utc'::text, now())
    WHERE ae.email = v_email;
  END IF;
END;
$$;

COMMENT ON FUNCTION public.identity_set_auth_user_platform_access(uuid, text, boolean) IS
  'Internal: ban/unban auth.users, clear sessions, sync allowed_emails.is_active when row exists.';

REVOKE ALL ON FUNCTION public.identity_set_auth_user_platform_access(uuid, text, boolean) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.identity_set_auth_user_platform_access(uuid, text, boolean) FROM authenticated, anon;

CREATE OR REPLACE FUNCTION public.safety_admin_set_profile_active(
  p_profile_id uuid,
  p_is_active boolean
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_is_active boolean := coalesce(p_is_active, false);
  v_user_id uuid;
  v_email text;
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

  SELECT p.user_id, nullif(lower(btrim(coalesce(p.email, ''))), '')
  INTO v_user_id, v_email
  FROM public.profiles p
  WHERE p.profile_id = p_profile_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;

  IF NOT v_is_active AND v_user_id IS NOT DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Cannot deactivate your own profile';
  END IF;

  UPDATE public.profiles p
  SET
    is_active = v_is_active,
    updated_at = timezone('utc'::text, now())
  WHERE p.profile_id = p_profile_id;

  PERFORM public.identity_set_auth_user_platform_access(
    v_user_id,
    v_email,
    v_is_active
  );
END;
$$;

COMMENT ON FUNCTION public.safety_admin_set_profile_active(uuid, boolean) IS
  'Global admin: activate/deactivate profile; deactivate also bans auth, clears sessions, and disables allowlist row when present.';

GRANT EXECUTE ON FUNCTION public.safety_admin_set_profile_active(uuid, boolean) TO authenticated;
