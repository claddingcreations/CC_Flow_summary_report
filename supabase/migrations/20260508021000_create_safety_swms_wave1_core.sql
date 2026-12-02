-- Safety/SWMS Wave 1 core schema
-- CC Flow Web Platform

-- ============================================================================
-- 0) Helpers
-- ============================================================================

CREATE OR REPLACE FUNCTION public.safety_is_valid_sha256(hash TEXT)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT hash ~ '^[0-9a-f]{64}$'
$$;

-- ============================================================================
-- 1) Identity and memberships
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.profiles (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  email TEXT NOT NULL,
  full_name TEXT,
  phone_e164 TEXT,
  job_title TEXT,
  global_role TEXT NOT NULL DEFAULT 'user',
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_profiles_email_not_blank CHECK (btrim(email) <> ''),
  CONSTRAINT chk_profiles_global_role CHECK (global_role IN ('admin', 'user'))
) TABLESPACE pg_default;

CREATE UNIQUE INDEX IF NOT EXISTS uq_profiles_email_lower
  ON public.profiles (lower(email));

CREATE TABLE IF NOT EXISTS public.project_members (
  member_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  project_name TEXT NOT NULL REFERENCES public."Projects"("Name") ON UPDATE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role TEXT NOT NULL,
  source_role TEXT,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_project_members_project_user UNIQUE (project_name, user_id),
  CONSTRAINT chk_project_members_role CHECK (role IN ('manager', 'worker'))
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_project_members_user_id
  ON public.project_members (user_id);

CREATE INDEX IF NOT EXISTS idx_project_members_project_role
  ON public.project_members (project_name, role);

-- ============================================================================
-- 2) Safety documents and versions
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.safety_documents (
  document_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL,
  description TEXT,
  status TEXT NOT NULL DEFAULT 'available',
  created_by UUID REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_safety_documents_status CHECK (status IN ('available', 'disabled')),
  CONSTRAINT chk_safety_documents_title_not_blank CHECK (btrim(title) <> '')
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_safety_documents_status
  ON public.safety_documents (status);

CREATE TABLE IF NOT EXISTS public.safety_document_versions (
  document_version_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  document_id UUID NOT NULL REFERENCES public.safety_documents(document_id) ON DELETE CASCADE,
  version_number INTEGER NOT NULL,
  storage_bucket TEXT NOT NULL DEFAULT 'safety-documents',
  storage_path TEXT NOT NULL,
  file_name TEXT NOT NULL,
  mime_type TEXT NOT NULL DEFAULT 'application/pdf',
  file_size_bytes BIGINT NOT NULL,
  sha256 TEXT NOT NULL,
  uploaded_by UUID REFERENCES auth.users(id),
  uploaded_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_safety_document_versions_doc_version UNIQUE (document_id, version_number),
  CONSTRAINT uq_safety_document_versions_doc_hash UNIQUE (document_id, sha256),
  CONSTRAINT uq_safety_document_versions_storage_path UNIQUE (storage_path),
  CONSTRAINT chk_safety_document_versions_version_positive CHECK (version_number >= 1),
  CONSTRAINT chk_safety_document_versions_file_size_positive CHECK (file_size_bytes > 0),
  CONSTRAINT chk_safety_document_versions_sha256_valid CHECK (public.safety_is_valid_sha256(sha256)),
  CONSTRAINT chk_safety_document_versions_pdf_mime CHECK (mime_type = 'application/pdf')
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_safety_document_versions_document_id
  ON public.safety_document_versions (document_id);

-- ============================================================================
-- 3) Schedules, workers and signatures
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.schedules (
  schedule_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  project_name TEXT NOT NULL REFERENCES public."Projects"("Name") ON UPDATE CASCADE,
  document_version_id UUID NOT NULL REFERENCES public.safety_document_versions(document_version_id),
  status TEXT NOT NULL DEFAULT 'active',
  due_at TIMESTAMPTZ,
  allow_late_sign BOOLEAN NOT NULL DEFAULT TRUE,
  notes TEXT,
  created_by UUID REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  closed_at TIMESTAMPTZ,
  CONSTRAINT chk_schedules_status CHECK (status IN ('active', 'closed')),
  CONSTRAINT chk_schedules_closed_at_consistency CHECK (
    (status = 'closed' AND closed_at IS NOT NULL) OR
    (status = 'active')
  )
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_schedules_project_status_due
  ON public.schedules (project_name, status, due_at);

CREATE TABLE IF NOT EXISTS public.schedule_workers (
  schedule_worker_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id UUID NOT NULL REFERENCES public.schedules(schedule_id) ON DELETE CASCADE,
  worker_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'pending',
  assigned_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  assigned_by UUID REFERENCES auth.users(id),
  signed_at TIMESTAMPTZ,
  CONSTRAINT uq_schedule_workers_schedule_user UNIQUE (schedule_id, worker_user_id),
  CONSTRAINT chk_schedule_workers_status CHECK (status IN ('pending', 'signed', 'overdue'))
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_schedule_workers_worker_status
  ON public.schedule_workers (worker_user_id, status);

CREATE TABLE IF NOT EXISTS public.signatures (
  signature_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id UUID NOT NULL REFERENCES public.schedules(schedule_id) ON DELETE CASCADE,
  schedule_worker_id UUID NOT NULL REFERENCES public.schedule_workers(schedule_worker_id) ON DELETE CASCADE,
  worker_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  document_version_id UUID NOT NULL REFERENCES public.safety_document_versions(document_version_id),
  signed_name TEXT NOT NULL,
  consent_accepted BOOLEAN NOT NULL DEFAULT TRUE,
  signature_payload JSONB NOT NULL DEFAULT '{}'::jsonb,
  signed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  is_late BOOLEAN NOT NULL DEFAULT FALSE,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_signatures_schedule_user UNIQUE (schedule_id, worker_user_id),
  CONSTRAINT chk_signatures_signed_name_not_blank CHECK (btrim(signed_name) <> ''),
  CONSTRAINT chk_signatures_consent CHECK (consent_accepted = TRUE)
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_signatures_schedule_worker
  ON public.signatures (schedule_id, worker_user_id);

-- ============================================================================
-- 4) Notifications log
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.notification_logs (
  notification_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id UUID REFERENCES public.schedules(schedule_id) ON DELETE SET NULL,
  worker_user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  channel TEXT NOT NULL DEFAULT 'email',
  template_key TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'queued',
  provider_message_id TEXT,
  error_message TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  sent_at TIMESTAMPTZ,
  CONSTRAINT chk_notification_logs_channel CHECK (channel IN ('email')),
  CONSTRAINT chk_notification_logs_status CHECK (status IN ('queued', 'sent', 'failed'))
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_notification_logs_schedule_status
  ON public.notification_logs (schedule_id, status, created_at DESC);

-- ============================================================================
-- 5) Access helper functions (after table creation)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.has_project_role(project_name_param TEXT, allowed_roles TEXT[])
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.project_members pm
    WHERE pm.project_name = project_name_param
      AND pm.user_id = auth.uid()
      AND pm.is_active = TRUE
      AND (
        allowed_roles IS NULL
        OR pm.role = ANY (allowed_roles)
      )
  )
$$;

CREATE OR REPLACE FUNCTION public.is_global_admin()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.user_id = auth.uid()
      AND p.is_active = TRUE
      AND p.global_role = 'admin'
  )
$$;

CREATE OR REPLACE FUNCTION public.has_any_project_role(allowed_roles TEXT[])
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT
  public.is_global_admin()
  OR EXISTS (
    SELECT 1
    FROM public.project_members pm
    WHERE pm.user_id = auth.uid()
      AND pm.is_active = TRUE
      AND (
        allowed_roles IS NULL
        OR pm.role = ANY (allowed_roles)
      )
  )
$$;

CREATE OR REPLACE FUNCTION public.can_access_safety_document(doc_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT
    public.has_any_project_role(ARRAY['manager'])
    OR EXISTS (
      SELECT 1
      FROM public.schedules s
      JOIN public.schedule_workers sw
        ON sw.schedule_id = s.schedule_id
      JOIN public.safety_document_versions sdv
        ON sdv.document_version_id = s.document_version_id
      WHERE sdv.document_id = doc_id
        AND sw.worker_user_id = auth.uid()
        AND sw.status IN ('pending', 'overdue', 'signed')
    )
$$;

CREATE OR REPLACE FUNCTION public.can_access_safety_document_version(doc_version_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT
    public.has_any_project_role(ARRAY['manager'])
    OR EXISTS (
      SELECT 1
      FROM public.schedules s
      JOIN public.schedule_workers sw
        ON sw.schedule_id = s.schedule_id
      WHERE s.document_version_id = doc_version_id
        AND sw.worker_user_id = auth.uid()
        AND sw.status IN ('pending', 'overdue', 'signed')
    )
$$;

CREATE OR REPLACE FUNCTION public.can_access_safety_storage_object(object_name TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.safety_document_versions sdv
    WHERE sdv.storage_path = object_name
      AND public.can_access_safety_document(sdv.document_id)
  )
$$;

CREATE OR REPLACE FUNCTION public.can_manage_safety_document(doc_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.safety_documents sd
    WHERE sd.document_id = doc_id
      AND public.has_any_project_role(ARRAY['manager'])
  )
$$;

-- ============================================================================
-- 6) updated_at triggers
-- ============================================================================

DROP TRIGGER IF EXISTS profiles_updated_at ON public.profiles;

CREATE TRIGGER profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS project_members_updated_at ON public.project_members;

CREATE TRIGGER project_members_updated_at
  BEFORE UPDATE ON public.project_members
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS safety_documents_updated_at ON public.safety_documents;

CREATE TRIGGER safety_documents_updated_at
  BEFORE UPDATE ON public.safety_documents
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS schedules_updated_at ON public.schedules;

CREATE TRIGGER schedules_updated_at
  BEFORE UPDATE ON public.schedules
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ============================================================================
-- 7) RLS
-- ============================================================================

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.project_members ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.safety_documents ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.safety_document_versions ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.schedules ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.schedule_workers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.signatures ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.notification_logs ENABLE ROW LEVEL SECURITY;

-- profiles
CREATE POLICY "profiles: select own"
  ON public.profiles
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

CREATE POLICY "profiles: insert own"
  ON public.profiles
  FOR INSERT
  TO authenticated
  WITH CHECK (auth.uid() = user_id);

CREATE POLICY "profiles: update own"
  ON public.profiles
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- project_members
CREATE POLICY "project_members: read for authenticated"
  ON public.project_members
  FOR SELECT
  TO authenticated
  USING (TRUE);

-- safety_documents
CREATE POLICY "safety_documents: select authorized"
  ON public.safety_documents
  FOR SELECT
  TO authenticated
  USING (public.can_access_safety_document(document_id));

CREATE POLICY "safety_documents: insert managers"
  ON public.safety_documents
  FOR INSERT
  TO authenticated
  WITH CHECK (public.has_any_project_role(ARRAY['manager']));

CREATE POLICY "safety_documents: update managers"
  ON public.safety_documents
  FOR UPDATE
  TO authenticated
  USING (public.has_any_project_role(ARRAY['manager']))
  WITH CHECK (public.has_any_project_role(ARRAY['manager']));

-- safety_document_versions (inmutable: solo insert y select)
CREATE POLICY "safety_document_versions: select by document_access"
  ON public.safety_document_versions
  FOR SELECT
  TO authenticated
  USING (public.can_access_safety_document_version(document_version_id));

CREATE POLICY "safety_document_versions: insert by document_manager"
  ON public.safety_document_versions
  FOR INSERT
  TO authenticated
  WITH CHECK (public.can_manage_safety_document(document_id));

-- schedules
CREATE POLICY "schedules: select project_members"
  ON public.schedules
  FOR SELECT
  TO authenticated
  USING (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager', 'worker'])
  );

CREATE POLICY "schedules: insert managers"
  ON public.schedules
  FOR INSERT
  TO authenticated
  WITH CHECK (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager'])
  );

CREATE POLICY "schedules: update managers"
  ON public.schedules
  FOR UPDATE
  TO authenticated
  USING (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager'])
  )
  WITH CHECK (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager'])
  );

-- schedule_workers
CREATE POLICY "schedule_workers: select own_or_manager"
  ON public.schedule_workers
  FOR SELECT
  TO authenticated
  USING (
    worker_user_id = auth.uid()
    OR EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = schedule_workers.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  );

CREATE POLICY "schedule_workers: insert managers"
  ON public.schedule_workers
  FOR INSERT
  TO authenticated
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = schedule_workers.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  );

CREATE POLICY "schedule_workers: update managers"
  ON public.schedule_workers
  FOR UPDATE
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = schedule_workers.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = schedule_workers.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  );

-- signatures
CREATE POLICY "signatures: select own_or_manager"
  ON public.signatures
  FOR SELECT
  TO authenticated
  USING (
    worker_user_id = auth.uid()
    OR EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = signatures.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  );

CREATE POLICY "signatures: insert own_assigned_worker"
  ON public.signatures
  FOR INSERT
  TO authenticated
  WITH CHECK (
    worker_user_id = auth.uid()
    AND EXISTS (
      SELECT 1
      FROM public.schedule_workers sw
      JOIN public.schedules s
        ON s.schedule_id = sw.schedule_id
      WHERE sw.schedule_worker_id = signatures.schedule_worker_id
        AND sw.schedule_id = signatures.schedule_id
        AND sw.worker_user_id = auth.uid()
        AND s.status = 'active'
    )
    AND EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = signatures.schedule_id
        AND s.document_version_id = signatures.document_version_id
    )
  );

-- notification_logs
CREATE POLICY "notification_logs: select managers"
  ON public.notification_logs
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = notification_logs.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  );

CREATE POLICY "notification_logs: insert managers"
  ON public.notification_logs
  FOR INSERT
  TO authenticated
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = notification_logs.schedule_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(s.project_name, ARRAY['manager'])
        )
    )
  );

-- ============================================================================
-- 8) Storage bucket and policies (Safety documents PDFs)
-- ============================================================================

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'safety-documents',
  'safety-documents',
  FALSE,
  26214400,
  ARRAY['application/pdf']
)
ON CONFLICT (id) DO NOTHING;

CREATE POLICY "storage safety-documents: select project_members"
  ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'safety-documents'
    AND public.can_access_safety_storage_object(name)
  );

CREATE POLICY "storage safety-documents: insert managers"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'safety-documents'
    AND public.has_any_project_role(ARRAY['manager'])
  );

CREATE POLICY "storage safety-documents: update managers"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'safety-documents'
    AND public.has_any_project_role(ARRAY['manager'])
  )
  WITH CHECK (
    bucket_id = 'safety-documents'
    AND public.has_any_project_role(ARRAY['manager'])
  );
