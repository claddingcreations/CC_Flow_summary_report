-- CC Flow Web Platform - Safety/SWMS Worker signature flow (Etapa 3)
-- - Extiende SELECT worker para casos profile_id enlazado a auth.uid()
-- - Agrega RPC atómica para firmar assignment y actualizar schedule_workers

DROP POLICY IF EXISTS schedule_workers_select_safety ON public.schedule_workers;

CREATE POLICY schedule_workers_select_safety
  ON public.schedule_workers
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      LEFT JOIN public.project_members pm
        ON pm.project_name = s.project_name
       AND pm.user_id = auth.uid()
       AND pm.is_active = true
      LEFT JOIN public.profiles p
        ON p.user_id = auth.uid()
      WHERE s.schedule_id = schedule_workers.schedule_id
        AND (
          schedule_workers.recipient_user_id = auth.uid()
          OR (
            schedule_workers.recipient_user_id IS NULL
            AND schedule_workers.profile_id IS NOT NULL
            AND EXISTS (
              SELECT 1
              FROM public.profiles pr
              WHERE pr.profile_id = schedule_workers.profile_id
                AND pr.user_id = auth.uid()
            )
          )
          OR (pm.role IN ('manager', 'worker'))
          OR (p.global_role = 'admin' AND p.is_active = true)
        )
    )
  );

CREATE OR REPLACE FUNCTION public.safety_sign_schedule_worker(
  p_schedule_worker_id UUID,
  p_signed_name TEXT,
  p_consent_accepted BOOLEAN DEFAULT TRUE,
  p_signature_payload JSONB DEFAULT '{}'::jsonb,
  p_metadata JSONB DEFAULT '{}'::jsonb
)
RETURNS TABLE (
  signature_id UUID,
  schedule_worker_id UUID,
  schedule_id UUID,
  recipient_user_id UUID,
  signed_at TIMESTAMPTZ,
  is_late BOOLEAN,
  status TEXT,
  invitation_status public.safety_invitation_status
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_now TIMESTAMPTZ := timezone('utc'::text, now());
  v_signed_name TEXT := NULLIF(btrim(coalesce(p_signed_name, '')), '');
  v_schedule_worker public.schedule_workers%ROWTYPE;
  v_schedule public.schedules%ROWTYPE;
  v_assigned BOOLEAN := FALSE;
  v_is_late BOOLEAN := FALSE;
  v_signature_id UUID;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_schedule_worker_id IS NULL THEN
    RAISE EXCEPTION 'Schedule worker id is required';
  END IF;

  IF v_signed_name IS NULL THEN
    RAISE EXCEPTION 'Signed name is required';
  END IF;

  IF NOT COALESCE(p_consent_accepted, FALSE) THEN
    RAISE EXCEPTION 'Consent must be accepted';
  END IF;

  SELECT *
  INTO v_schedule_worker
  FROM public.schedule_workers sw
  WHERE sw.schedule_worker_id = p_schedule_worker_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Assignment not found';
  END IF;

  SELECT *
  INTO v_schedule
  FROM public.schedules s
  WHERE s.schedule_id = v_schedule_worker.schedule_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Schedule not found';
  END IF;

  v_assigned := (
    v_schedule_worker.recipient_user_id = v_uid
    OR (
      v_schedule_worker.recipient_user_id IS NULL
      AND v_schedule_worker.profile_id IS NOT NULL
      AND EXISTS (
        SELECT 1
        FROM public.profiles pr
        WHERE pr.profile_id = v_schedule_worker.profile_id
          AND pr.user_id = v_uid
      )
    )
  );

  IF NOT v_assigned THEN
    RAISE EXCEPTION 'You are not assigned to this schedule';
  END IF;

  IF v_schedule.status <> 'active' THEN
    RAISE EXCEPTION 'Schedule is not active';
  END IF;

  v_is_late := v_schedule.due_at IS NOT NULL AND v_now > v_schedule.due_at;
  IF v_is_late AND NOT COALESCE(v_schedule.allow_late_sign, TRUE) THEN
    RAISE EXCEPTION 'Late signatures are not allowed for this schedule';
  END IF;

  SELECT s.signature_id
  INTO v_signature_id
  FROM public.signatures s
  WHERE s.schedule_worker_id = v_schedule_worker.schedule_worker_id
    AND s.recipient_user_id = COALESCE(v_schedule_worker.recipient_user_id, v_uid)
  ORDER BY s.created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF v_signature_id IS NULL THEN
    INSERT INTO public.signatures (
      schedule_id,
      schedule_worker_id,
      recipient_user_id,
      document_version_id,
      signed_name,
      consent_accepted,
      signature_payload,
      signed_at,
      is_late,
      metadata
    )
    VALUES (
      v_schedule_worker.schedule_id,
      v_schedule_worker.schedule_worker_id,
      COALESCE(v_schedule_worker.recipient_user_id, v_uid),
      v_schedule.document_version_id,
      v_signed_name,
      TRUE,
      COALESCE(p_signature_payload, '{}'::jsonb),
      v_now,
      v_is_late,
      COALESCE(p_metadata, '{}'::jsonb)
    )
    RETURNING signatures.signature_id INTO v_signature_id;
  ELSE
    UPDATE public.signatures
    SET
      signed_name = v_signed_name,
      consent_accepted = TRUE,
      signature_payload = COALESCE(p_signature_payload, '{}'::jsonb),
      signed_at = v_now,
      is_late = v_is_late,
      metadata = COALESCE(p_metadata, '{}'::jsonb)
    WHERE signatures.signature_id = v_signature_id;
  END IF;

  UPDATE public.schedule_workers sw
  SET
    recipient_user_id = COALESCE(sw.recipient_user_id, v_uid),
    status = 'signed',
    signed_at = COALESCE(sw.signed_at, v_now),
    invitation_status = CASE
      WHEN sw.invitation_status IN ('requested', 'invited', 'joined', 'signed')
        THEN 'signed'::public.safety_invitation_status
      ELSE sw.invitation_status
    END
  WHERE sw.schedule_worker_id = v_schedule_worker.schedule_worker_id
  RETURNING sw.signed_at, sw.invitation_status
  INTO signed_at, invitation_status;

  signature_id := v_signature_id;
  schedule_worker_id := v_schedule_worker.schedule_worker_id;
  schedule_id := v_schedule_worker.schedule_id;
  recipient_user_id := COALESCE(v_schedule_worker.recipient_user_id, v_uid);
  is_late := v_is_late;
  status := 'signed';

  RETURN NEXT;
END;
$$;

GRANT EXECUTE ON FUNCTION public.safety_sign_schedule_worker(UUID, TEXT, BOOLEAN, JSONB, JSONB) TO authenticated;

COMMENT ON FUNCTION public.safety_sign_schedule_worker(UUID, TEXT, BOOLEAN, JSONB, JSONB) IS
  'Firma assignment worker de forma atómica: guarda evidencia en signatures y actualiza schedule_workers a signed.';
