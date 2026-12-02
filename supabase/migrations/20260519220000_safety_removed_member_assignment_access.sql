-- Option A: removed project members keep access to their own pending SWMS assignments.
-- - schedules SELECT: assigned recipients (by schedule_workers), even if project_members.is_active = false
-- - RPC: count unsigned assignments before soft-remove (manager warning)

CREATE OR REPLACE FUNCTION public.safety_user_is_schedule_recipient(p_schedule_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.schedule_workers sw
    WHERE sw.schedule_id = p_schedule_id
      AND (
        sw.recipient_user_id = auth.uid()
        OR (
          sw.recipient_user_id IS NULL
          AND sw.profile_id IS NOT NULL
          AND EXISTS (
            SELECT 1
            FROM public.profiles pr
            WHERE pr.profile_id = sw.profile_id
              AND pr.user_id = auth.uid()
          )
        )
      )
  );
$$;

DROP POLICY IF EXISTS "schedules: select project_members" ON public.schedules;

CREATE POLICY "schedules: select project_members"
  ON public.schedules
  FOR SELECT
  TO authenticated
  USING (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager', 'worker'])
    OR public.safety_user_is_schedule_recipient(schedule_id)
  );

CREATE OR REPLACE FUNCTION public.safety_count_unsigned_assignments_for_member(p_member_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project text;
  v_profile_id uuid;
  v_user_id uuid;
  v_email text;
  v_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_member_id IS NULL THEN
    RAISE EXCEPTION 'Member id is required';
  END IF;

  SELECT pm.project_name, pm.profile_id, pm.user_id
  INTO v_project, v_profile_id, v_user_id
  FROM public.project_members pm
  WHERE pm.member_id = p_member_id
    AND pm.is_active = TRUE
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active project member not found';
  END IF;

  IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers/admin can view assignment counts';
  END IF;

  SELECT lower(p.email)
  INTO v_email
  FROM public.profiles p
  WHERE p.profile_id = v_profile_id
  LIMIT 1;

  SELECT COUNT(*)::integer
  INTO v_count
  FROM public.schedule_workers sw
  JOIN public.schedules s
    ON s.schedule_id = sw.schedule_id
  WHERE s.project_name = v_project
    AND s.status = 'active'
    AND sw.status IN ('pending', 'overdue')
    AND (
      sw.profile_id = v_profile_id
      OR (v_user_id IS NOT NULL AND sw.recipient_user_id = v_user_id)
      OR (
        v_email IS NOT NULL
        AND sw.recipient_email IS NOT NULL
        AND lower(btrim(sw.recipient_email)) = v_email
      )
    );

  RETURN COALESCE(v_count, 0);
END;
$$;

GRANT EXECUTE ON FUNCTION public.safety_user_is_schedule_recipient(uuid) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_count_unsigned_assignments_for_member(uuid) TO authenticated;
