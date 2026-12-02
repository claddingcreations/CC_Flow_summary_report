-- CC Flow Web Platform - Safety/SWMS Request Signature unified migration
-- Single migration: schedule_workers redesign + signatures alignment + RLS + RPC/helpers + allowlist integration

DO $$
BEGIN
  CREATE TYPE public.safety_membership_state AS ENUM ('project_member', 'non_member');
EXCEPTION
  WHEN duplicate_object THEN NULL;
END $$;

DO $$
BEGIN
  CREATE TYPE public.safety_invitation_status AS ENUM ('requested', 'invited', 'joined', 'signed', 'failed', 'cancelled');
EXCEPTION
  WHEN duplicate_object THEN NULL;
END $$;

ALTER TABLE public.schedule_workers
  RENAME COLUMN worker_user_id TO recipient_user_id;

ALTER TABLE public.schedule_workers
  ADD COLUMN IF NOT EXISTS profile_id UUID REFERENCES public.profiles(profile_id),
  ADD COLUMN IF NOT EXISTS recipient_email TEXT,
  ADD COLUMN IF NOT EXISTS recipient_full_name TEXT,
  ADD COLUMN IF NOT EXISTS membership_state public.safety_membership_state NOT NULL DEFAULT 'project_member',
  ADD COLUMN IF NOT EXISTS invitation_status public.safety_invitation_status NOT NULL DEFAULT 'requested',
  ADD COLUMN IF NOT EXISTS invited_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS joined_at TIMESTAMPTZ;

UPDATE public.schedule_workers sw
SET
  recipient_email = CASE
    WHEN sw.recipient_email IS NULL THEN NULL
    ELSE lower(btrim(sw.recipient_email))
  END,
  membership_state = COALESCE(sw.membership_state, 'project_member'::public.safety_membership_state),
  invitation_status = CASE
    WHEN sw.status = 'signed' THEN 'signed'::public.safety_invitation_status
    ELSE COALESCE(sw.invitation_status, 'requested'::public.safety_invitation_status)
  END,
  invited_at = COALESCE(
    sw.invited_at,
    CASE
      WHEN COALESCE(sw.invitation_status, 'requested'::public.safety_invitation_status) IN ('invited', 'joined', 'signed')
        THEN sw.assigned_at
      ELSE NULL
    END
  ),
  joined_at = COALESCE(
    sw.joined_at,
    CASE
      WHEN COALESCE(sw.invitation_status, 'requested'::public.safety_invitation_status) IN ('joined', 'signed')
        THEN sw.assigned_at
      ELSE NULL
    END
  );

ALTER TABLE public.schedule_workers
  DROP CONSTRAINT IF EXISTS chk_schedule_workers_identity;

ALTER TABLE public.schedule_workers
  ADD CONSTRAINT chk_schedule_workers_identity
  CHECK (
    recipient_user_id IS NOT NULL
    OR profile_id IS NOT NULL
    OR (recipient_email IS NOT NULL AND btrim(recipient_email) <> '')
  );

CREATE UNIQUE INDEX IF NOT EXISTS uq_schedule_workers_schedule_recipient_user
  ON public.schedule_workers (schedule_id, recipient_user_id)
  WHERE recipient_user_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_schedule_workers_schedule_profile
  ON public.schedule_workers (schedule_id, profile_id)
  WHERE profile_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_schedule_workers_schedule_email
  ON public.schedule_workers (schedule_id, lower(recipient_email))
  WHERE recipient_email IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_schedule_workers_schedule_invitation
  ON public.schedule_workers (schedule_id, invitation_status, membership_state);

ALTER TABLE public.signatures
  RENAME COLUMN worker_user_id TO recipient_user_id;

CREATE INDEX IF NOT EXISTS idx_signatures_schedule_recipient_user
  ON public.signatures (schedule_id, recipient_user_id);

CREATE OR REPLACE FUNCTION public.can_manage_any_project()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.user_id = auth.uid()
        AND p.global_role = 'admin'
        AND p.is_active = true
    )
    OR EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.user_id = auth.uid()
        AND pm.role = 'manager'
        AND pm.is_active = true
    );
$$;

GRANT SELECT, INSERT, UPDATE ON public.allowed_emails TO authenticated;

DROP POLICY IF EXISTS allowed_emails_authenticated_select ON public.allowed_emails;

CREATE POLICY allowed_emails_authenticated_select
  ON public.allowed_emails
  FOR SELECT
  TO authenticated
  USING (public.can_manage_any_project());

DROP POLICY IF EXISTS allowed_emails_authenticated_insert ON public.allowed_emails;

CREATE POLICY allowed_emails_authenticated_insert
  ON public.allowed_emails
  FOR INSERT
  TO authenticated
  WITH CHECK (public.can_manage_any_project());

DROP POLICY IF EXISTS allowed_emails_authenticated_update ON public.allowed_emails;

CREATE POLICY allowed_emails_authenticated_update
  ON public.allowed_emails
  FOR UPDATE
  TO authenticated
  USING (public.can_manage_any_project())
  WITH CHECK (public.can_manage_any_project());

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
          OR (pm.role IN ('manager', 'worker'))
          OR (p.global_role = 'admin' AND p.is_active = true)
        )
    )
  );

DROP POLICY IF EXISTS schedule_workers_write_safety ON public.schedule_workers;

CREATE POLICY schedule_workers_write_safety
  ON public.schedule_workers
  FOR ALL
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
          pm.role = 'manager'
          OR (p.global_role = 'admin' AND p.is_active = true)
        )
    )
  )
  WITH CHECK (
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
          pm.role = 'manager'
          OR (p.global_role = 'admin' AND p.is_active = true)
        )
    )
  );

CREATE OR REPLACE FUNCTION public.safety_create_schedule_with_recipients(
  p_project_name TEXT,
  p_document_version_id UUID,
  p_due_at TIMESTAMPTZ,
  p_allow_late_sign BOOLEAN,
  p_notes TEXT,
  p_recipients JSONB
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY INVOKER
AS $$
DECLARE
  v_schedule_id UUID;
  v_uid UUID := auth.uid();
  v_inserted INTEGER := 0;
BEGIN
  IF p_project_name IS NULL OR btrim(p_project_name) = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF p_document_version_id IS NULL THEN
    RAISE EXCEPTION 'Document version is required';
  END IF;

  IF p_recipients IS NULL OR jsonb_typeof(p_recipients) <> 'array' OR jsonb_array_length(p_recipients) = 0 THEN
    RAISE EXCEPTION 'At least one recipient is required';
  END IF;

  IF NOT (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.user_id = v_uid
        AND p.global_role = 'admin'
        AND p.is_active = true
    )
    OR EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.project_name = btrim(p_project_name)
        AND pm.user_id = v_uid
        AND pm.role = 'manager'
        AND pm.is_active = true
    )
  ) THEN
    RAISE EXCEPTION 'Only managers/admin can create schedules';
  END IF;

  INSERT INTO public.schedules (
    project_name,
    document_version_id,
    status,
    due_at,
    allow_late_sign,
    notes,
    created_by,
    updated_by
  ) VALUES (
    btrim(p_project_name),
    p_document_version_id,
    'active',
    p_due_at,
    COALESCE(p_allow_late_sign, TRUE),
    NULLIF(btrim(COALESCE(p_notes, '')), ''),
    v_uid,
    v_uid
  )
  RETURNING schedule_id INTO v_schedule_id;

  WITH raw_recipients AS (
    SELECT DISTINCT
      CASE
        WHEN (item->>'recipient_user_id') ~* '^[0-9a-fA-F-]{36}$' THEN (item->>'recipient_user_id')::uuid
        ELSE NULL
      END AS recipient_user_id,
      CASE
        WHEN (item->>'profile_id') ~* '^[0-9a-fA-F-]{36}$' THEN (item->>'profile_id')::uuid
        ELSE NULL
      END AS profile_id,
      NULLIF(lower(btrim(item->>'recipient_email')), '') AS recipient_email,
      NULLIF(btrim(item->>'recipient_full_name'), '') AS recipient_full_name,
      CASE
        WHEN item->>'membership_state' IN ('project_member', 'non_member')
          THEN (item->>'membership_state')::public.safety_membership_state
        ELSE 'non_member'::public.safety_membership_state
      END AS membership_state,
      CASE
        WHEN item->>'invitation_status' IN ('requested', 'invited', 'joined', 'signed', 'failed', 'cancelled')
          THEN (item->>'invitation_status')::public.safety_invitation_status
        ELSE 'requested'::public.safety_invitation_status
      END AS invitation_status
    FROM jsonb_array_elements(p_recipients) AS item
  ),
  valid_recipients AS (
    SELECT
      rr.*,
      CASE
        WHEN EXISTS (
          SELECT 1
          FROM public.project_members pm
          WHERE pm.project_name = btrim(p_project_name)
            AND pm.user_id = rr.recipient_user_id
            AND pm.role = 'worker'
            AND pm.is_active = true
        ) THEN 'project_member'::public.safety_membership_state
        ELSE rr.membership_state
      END AS resolved_membership_state
    FROM raw_recipients rr
    WHERE rr.recipient_user_id IS NOT NULL
       OR rr.profile_id IS NOT NULL
       OR rr.recipient_email IS NOT NULL
  ),
  upsert_allowlist AS (
    INSERT INTO public.allowed_emails (email, is_active, note)
    SELECT DISTINCT
      vr.recipient_email,
      TRUE,
      format('Safety Request Signature invite for project %s', btrim(p_project_name))
    FROM valid_recipients vr
    WHERE vr.recipient_email IS NOT NULL
    ON CONFLICT (email) DO UPDATE
      SET is_active = TRUE,
          note = EXCLUDED.note
    RETURNING email
  ),
  inserted AS (
    INSERT INTO public.schedule_workers (
      schedule_id,
      recipient_user_id,
      profile_id,
      recipient_email,
      recipient_full_name,
      membership_state,
      invitation_status,
      status,
      assigned_by,
      invited_at,
      joined_at
    )
    SELECT
      v_schedule_id,
      vr.recipient_user_id,
      vr.profile_id,
      vr.recipient_email,
      vr.recipient_full_name,
      vr.resolved_membership_state,
      CASE
        WHEN vr.invitation_status = 'requested' AND vr.recipient_user_id IS NULL THEN 'invited'::public.safety_invitation_status
        ELSE vr.invitation_status
      END AS invitation_status,
      CASE
        WHEN vr.invitation_status = 'signed' THEN 'signed'
        ELSE 'pending'
      END AS status,
      v_uid,
      CASE
        WHEN (vr.recipient_user_id IS NULL) OR vr.invitation_status IN ('invited', 'joined', 'signed')
          THEN NOW()
        ELSE NULL
      END AS invited_at,
      CASE
        WHEN vr.invitation_status IN ('joined', 'signed') THEN NOW()
        ELSE NULL
      END AS joined_at
    FROM valid_recipients vr
    ON CONFLICT DO NOTHING
    RETURNING schedule_worker_id
  )
  SELECT COUNT(*) INTO v_inserted
  FROM inserted;

  IF v_inserted = 0 THEN
    DELETE FROM public.schedules WHERE schedule_id = v_schedule_id;
    RAISE EXCEPTION 'No valid recipients found';
  END IF;

  RETURN v_schedule_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_create_schedule_with_workers(
  p_project_name TEXT,
  p_document_version_id UUID,
  p_due_at TIMESTAMPTZ,
  p_allow_late_sign BOOLEAN,
  p_notes TEXT,
  p_worker_user_ids UUID[]
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY INVOKER
AS $$
DECLARE
  v_recipients JSONB;
BEGIN
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'recipient_user_id', worker_id,
        'membership_state', 'project_member',
        'invitation_status', 'requested'
      )
    ),
    '[]'::jsonb
  )
  INTO v_recipients
  FROM (
    SELECT DISTINCT unnest(p_worker_user_ids) AS worker_id
  ) workers;

  RETURN public.safety_create_schedule_with_recipients(
    p_project_name,
    p_document_version_id,
    p_due_at,
    p_allow_late_sign,
    p_notes,
    v_recipients
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_list_schedules_by_project(p_project_name TEXT)
RETURNS TABLE (
  schedule_id UUID,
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
  document_version_id UUID,
  document_id UUID,
  document_title TEXT,
  version_number INTEGER,
  pending_count INTEGER,
  signed_count INTEGER,
  overdue_count INTEGER,
  total_count INTEGER
)
LANGUAGE sql
STABLE
AS $$
  WITH sw_base AS (
    SELECT
      s.schedule_id,
      sw.status AS worker_status,
      CASE
        WHEN sw.status = 'signed' THEN 'signed'
        WHEN sw.status = 'overdue' THEN 'overdue'
        WHEN s.due_at IS NOT NULL AND s.due_at < NOW() THEN 'overdue'
        ELSE 'pending'
      END AS derived_status
    FROM public.schedules s
    LEFT JOIN public.schedule_workers sw
      ON sw.schedule_id = s.schedule_id
    WHERE s.project_name = p_project_name
  ),
  sw_counts AS (
    SELECT
      schedule_id,
      COUNT(*) FILTER (WHERE worker_status IS NOT NULL) AS total_count,
      COUNT(*) FILTER (WHERE derived_status = 'pending') AS pending_count,
      COUNT(*) FILTER (WHERE derived_status = 'signed') AS signed_count,
      COUNT(*) FILTER (WHERE derived_status = 'overdue') AS overdue_count
    FROM sw_base
    GROUP BY schedule_id
  )
  SELECT
    s.schedule_id,
    s.project_name,
    s.status,
    s.due_at,
    s.allow_late_sign,
    s.notes,
    s.created_by,
    s.updated_by,
    s.created_at,
    s.updated_at,
    s.closed_at,
    s.document_version_id,
    d.document_id,
    d.title AS document_title,
    v.version_number,
    COALESCE(c.pending_count, 0)::INTEGER AS pending_count,
    COALESCE(c.signed_count, 0)::INTEGER AS signed_count,
    COALESCE(c.overdue_count, 0)::INTEGER AS overdue_count,
    COALESCE(c.total_count, 0)::INTEGER AS total_count
  FROM public.schedules s
  JOIN public.safety_document_versions v
    ON v.document_version_id = s.document_version_id
  JOIN public.safety_documents d
    ON d.document_id = v.document_id
  LEFT JOIN sw_counts c
    ON c.schedule_id = s.schedule_id
  WHERE s.project_name = p_project_name
  ORDER BY s.created_at DESC;
$$;

CREATE OR REPLACE FUNCTION public.safety_get_schedule_detail(p_schedule_id UUID)
RETURNS TABLE (
  schedule_id UUID,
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

-- Documents list with latest version (same as stage2 helper; included here so this migration
-- can be applied without 20260513131000 when desired).
CREATE OR REPLACE FUNCTION public.safety_list_documents_latest()
RETURNS TABLE (
  document_id UUID,
  title TEXT,
  description TEXT,
  status TEXT,
  created_by UUID,
  updated_by UUID,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ,
  latest_document_version_id UUID,
  latest_version_number INTEGER,
  latest_storage_bucket TEXT,
  latest_storage_path TEXT,
  latest_file_name TEXT,
  latest_mime_type TEXT,
  latest_file_size_bytes BIGINT,
  latest_sha256 TEXT,
  latest_uploaded_by UUID,
  latest_uploaded_at TIMESTAMPTZ
)
LANGUAGE sql
STABLE
AS $$
  SELECT
    d.document_id,
    d.title,
    d.description,
    d.status,
    d.created_by,
    d.updated_by,
    d.created_at,
    d.updated_at,
    lv.document_version_id AS latest_document_version_id,
    lv.version_number AS latest_version_number,
    lv.storage_bucket AS latest_storage_bucket,
    lv.storage_path AS latest_storage_path,
    lv.file_name AS latest_file_name,
    lv.mime_type AS latest_mime_type,
    lv.file_size_bytes AS latest_file_size_bytes,
    lv.sha256 AS latest_sha256,
    lv.uploaded_by AS latest_uploaded_by,
    lv.uploaded_at AS latest_uploaded_at
  FROM public.safety_documents d
  LEFT JOIN LATERAL (
    SELECT
      v.document_version_id,
      v.version_number,
      v.storage_bucket,
      v.storage_path,
      v.file_name,
      v.mime_type,
      v.file_size_bytes,
      v.sha256,
      v.uploaded_by,
      v.uploaded_at
    FROM public.safety_document_versions v
    WHERE v.document_id = d.document_id
    ORDER BY v.version_number DESC
    LIMIT 1
  ) lv ON TRUE
  ORDER BY d.updated_at DESC;
$$;
