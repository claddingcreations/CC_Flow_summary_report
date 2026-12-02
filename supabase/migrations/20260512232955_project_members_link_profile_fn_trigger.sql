CREATE OR REPLACE FUNCTION public.identity_profiles_push_user_id_to_members()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.user_id IS NULL THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE'
     AND NEW.user_id IS NOT DISTINCT FROM OLD.user_id THEN
    RETURN NEW;
  END IF;

  UPDATE public.project_members pm
  SET
    user_id = NEW.user_id,
    updated_at = now()
  WHERE pm.profile_id = NEW.profile_id
    AND (pm.user_id IS NULL OR pm.user_id IS DISTINCT FROM NEW.user_id);

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_identity_profiles_user_id_to_members ON public.profiles;
CREATE TRIGGER trg_identity_profiles_user_id_to_members
AFTER INSERT OR UPDATE OF user_id ON public.profiles
FOR EACH ROW
EXECUTE FUNCTION public.identity_profiles_push_user_id_to_members();;
