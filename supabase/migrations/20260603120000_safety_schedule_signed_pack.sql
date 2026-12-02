-- CC Flow Web Platform — Safety: signed pack PDF + completion email on full sign-off

SET check_function_bodies = off;

ALTER TABLE public.schedules
  ADD COLUMN IF NOT EXISTS signed_pack_storage_path TEXT,
  ADD COLUMN IF NOT EXISTS signed_pack_updated_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS completion_notified_at TIMESTAMPTZ;

COMMENT ON COLUMN public.schedules.signed_pack_storage_path IS
  'Storage path in safety-documents bucket: signed-docs/{project_slug}/{schedule_id}/{document_slug}.pdf';

COMMENT ON COLUMN public.schedules.signed_pack_updated_at IS
  'UTC timestamp when signed_pack_storage_path was last regenerated.';

COMMENT ON COLUMN public.schedules.completion_notified_at IS
  'UTC timestamp when schedule_completed_pack email was queued (idempotent).';

-- ---------------------------------------------------------------------------
-- Storage path helpers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_slug_storage_segment(p_value TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT coalesce(
    nullif(
      regexp_replace(
        lower(btrim(coalesce(p_value, ''))),
        '[^a-z0-9]+',
        '-',
        'g'
      ),
      ''
    ),
    'unknown'
  );
$$;

CREATE OR REPLACE FUNCTION public.safety_build_signed_pack_storage_path(
  p_project_name TEXT,
  p_schedule_id UUID,
  p_document_title TEXT
)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT format(
    'signed-docs/%s/%s/%s.pdf',
    public.safety_slug_storage_segment(p_project_name),
    p_schedule_id::text,
    public.safety_slug_storage_segment(p_document_title)
  );
$$;

-- ---------------------------------------------------------------------------
-- Completion helpers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.safety_schedule_is_fully_signed(p_schedule_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.schedule_workers sw
    WHERE sw.schedule_id = p_schedule_id
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.schedule_workers sw
    WHERE sw.schedule_id = p_schedule_id
      AND sw.status <> 'signed'
  );
$$;

CREATE OR REPLACE FUNCTION public.safety_queue_schedule_completion_notification(p_schedule_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_schedule public.schedules%ROWTYPE;
  v_idempotency_key TEXT;
  v_existing_id UUID;
  v_notification_id UUID;
BEGIN
  IF p_schedule_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT *
  INTO v_schedule
  FROM public.schedules s
  WHERE s.schedule_id = p_schedule_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  IF v_schedule.completion_notified_at IS NOT NULL THEN
    RETURN NULL;
  END IF;

  IF NOT public.safety_schedule_is_fully_signed(p_schedule_id) THEN
    RETURN NULL;
  END IF;

  v_idempotency_key := format('%s:schedule_completed_pack', p_schedule_id);

  SELECT nl.notification_id
  INTO v_existing_id
  FROM public.notification_logs nl
  WHERE nl.idempotency_key = v_idempotency_key
    AND nl.status IN ('queued', 'sent')
  ORDER BY nl.created_at DESC
  LIMIT 1;

  IF FOUND THEN
    RETURN v_existing_id;
  END IF;

  INSERT INTO public.notification_logs (
    notification_id,
    schedule_id,
    schedule_worker_id,
    worker_user_id,
    recipient_email,
    channel,
    template_key,
    status,
    requested_by,
    idempotency_key,
    created_at
  )
  VALUES (
    gen_random_uuid(),
    p_schedule_id,
    NULL,
    NULL,
    NULL,
    'email',
    'schedule_completed_pack',
    'queued',
    v_schedule.created_by,
    v_idempotency_key,
    timezone('utc', now())
  )
  RETURNING notification_id INTO v_notification_id;

  UPDATE public.schedules s
  SET
    completion_notified_at = timezone('utc', now()),
    status = 'closed',
    closed_at = coalesce(s.closed_at, timezone('utc', now())),
    updated_at = timezone('utc', now())
  WHERE s.schedule_id = p_schedule_id
    AND s.status = 'active';

  RETURN v_notification_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_dispatch_schedule_signed_pack(p_schedule_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project_url TEXT;
  v_secret_key TEXT;
BEGIN
  IF p_schedule_id IS NULL THEN
    RETURN;
  END IF;

  SELECT decrypted_secret
  INTO v_project_url
  FROM vault.decrypted_secrets
  WHERE name = 'safety_project_url'
  LIMIT 1;

  SELECT decrypted_secret
  INTO v_secret_key
  FROM vault.decrypted_secrets
  WHERE name = 'safety_service_role_key'
  LIMIT 1;

  IF coalesce(v_project_url, '') = '' OR coalesce(v_secret_key, '') = '' THEN
    RETURN;
  END IF;

  PERFORM net.http_post(
    url := v_project_url || '/functions/v1/safety-generate-schedule-signed-pack',
    headers := jsonb_build_object(
      'apikey', v_secret_key,
      'Content-Type', 'application/json'
    ),
    body := jsonb_build_object('schedule_id', p_schedule_id)
  );
END;
$$;

COMMENT ON FUNCTION public.safety_dispatch_schedule_signed_pack(UUID) IS
  'Async invoke safety-generate-schedule-signed-pack via pg_net after worker signature.';

-- ---------------------------------------------------------------------------
-- Extend sign RPC: dispatch signed pack regeneration
-- ---------------------------------------------------------------------------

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

  PERFORM public.safety_dispatch_schedule_signed_pack(v_schedule_worker.schedule_id);

  signature_id := v_signature_id;
  schedule_worker_id := v_schedule_worker.schedule_worker_id;
  schedule_id := v_schedule_worker.schedule_id;
  recipient_user_id := COALESCE(v_schedule_worker.recipient_user_id, v_uid);
  is_late := v_is_late;
  status := 'signed';

  RETURN NEXT;
END;
$$;

GRANT EXECUTE ON FUNCTION public.safety_schedule_is_fully_signed(UUID) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_build_signed_pack_storage_path(TEXT, UUID, TEXT) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_sign_schedule_worker(UUID, TEXT, BOOLEAN, JSONB, JSONB) TO authenticated;

-- ---------------------------------------------------------------------------
-- Schedule detail RPC — include signed pack path
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS public.safety_get_schedule_detail(UUID);

CREATE FUNCTION public.safety_get_schedule_detail(p_schedule_id UUID)
RETURNS TABLE (
  schedule_id UUID,
  series_id UUID,
  instance_id UUID,
  project_name TEXT,
  status TEXT,
  due_at TIMESTAMPTZ,
  allow_late_sign BOOLEAN,
  notes TEXT,
  created_by UUID,
  updated_by UUID,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ,
  closed_at TIMESTAMPTZ,
  signed_pack_storage_path TEXT,
  signed_pack_updated_at TIMESTAMPTZ,
  completion_notified_at TIMESTAMPTZ,
  document_version_id UUID,
  document_id UUID,
  document_title TEXT,
  version_number INTEGER,
  pending_count INTEGER,
  signed_count INTEGER,
  overdue_count INTEGER,
  total_count INTEGER,
  schedule_worker_id UUID,
  recipient_user_id UUID,
  profile_id UUID,
  recipient_email TEXT,
  recipient_full_name TEXT,
  membership_state public.safety_membership_state,
  invitation_status public.safety_invitation_status,
  worker_status TEXT,
  assigned_at TIMESTAMPTZ,
  assigned_by UUID,
  invited_at TIMESTAMPTZ,
  joined_at TIMESTAMPTZ,
  signed_at TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH target_schedule AS (
    SELECT *
    FROM public.schedules s
    WHERE s.schedule_id = p_schedule_id
  ),
  worker_rows AS (
    SELECT
      sw.*,
      CASE
        WHEN sw.status = 'signed' THEN 'signed'
        WHEN sw.status = 'overdue' THEN 'overdue'
        WHEN ts.due_at IS NOT NULL AND ts.due_at < NOW() THEN 'overdue'
        ELSE 'pending'
      END AS derived_status
    FROM public.schedule_workers sw
    JOIN target_schedule ts
      ON ts.schedule_id = sw.schedule_id
  ),
  counters AS (
    SELECT
      COUNT(*) AS total_count,
      COUNT(*) FILTER (WHERE derived_status = 'pending') AS pending_count,
      COUNT(*) FILTER (WHERE derived_status = 'signed') AS signed_count,
      COUNT(*) FILTER (WHERE derived_status = 'overdue') AS overdue_count
    FROM worker_rows
  )
  SELECT
    ts.schedule_id,
    ts.series_id,
    ts.instance_id,
    ts.project_name,
    ts.status,
    ts.due_at,
    ts.allow_late_sign,
    ts.notes,
    ts.created_by,
    ts.updated_by,
    ts.created_at,
    ts.updated_at,
    ts.closed_at,
    ts.signed_pack_storage_path,
    ts.signed_pack_updated_at,
    ts.completion_notified_at,
    ts.document_version_id,
    d.document_id,
    d.title AS document_title,
    v.version_number,
    COALESCE(c.pending_count, 0)::INTEGER AS pending_count,
    COALESCE(c.signed_count, 0)::INTEGER AS signed_count,
    COALESCE(c.overdue_count, 0)::INTEGER AS overdue_count,
    COALESCE(c.total_count, 0)::INTEGER AS total_count,
    wr.schedule_worker_id,
    wr.recipient_user_id,
    wr.profile_id,
    wr.recipient_email,
    wr.recipient_full_name,
    wr.membership_state,
    wr.invitation_status,
    wr.derived_status AS worker_status,
    wr.assigned_at,
    wr.assigned_by,
    wr.invited_at,
    wr.joined_at,
    wr.signed_at
  FROM target_schedule ts
  JOIN public.safety_document_versions v
    ON v.document_version_id = ts.document_version_id
  JOIN public.safety_documents d
    ON d.document_id = v.document_id
  LEFT JOIN worker_rows wr
    ON wr.schedule_id = ts.schedule_id
  CROSS JOIN counters c;
$$;

GRANT EXECUTE ON FUNCTION public.safety_get_schedule_detail(UUID) TO authenticated;
