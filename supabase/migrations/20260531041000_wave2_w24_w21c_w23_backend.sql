-- Wave 2: W2-4 + W2-1c + W2-3 backend contract
-- - W2-4 series visibility RPCs
-- - W2-1c document child metadata + generate/regenerate RPCs + template guards
-- - W2-3 source_template_id in safety_list_documents_latest

ALTER TABLE public.safety_documents
  ADD COLUMN IF NOT EXISTS project_name TEXT,
  ADD COLUMN IF NOT EXISTS form_payload JSONB,
  ADD COLUMN IF NOT EXISTS generated_at TIMESTAMPTZ;

-- Postgres no permite cambiar OUT params con CREATE OR REPLACE si cambia el row type.
DROP FUNCTION IF EXISTS public.safety_list_documents_latest();

-- Misma forma que W2-1b (20260527120000) + columnas W2-3 (source_template_id, project_name).
CREATE FUNCTION public.safety_list_documents_latest()
RETURNS TABLE (
  document_id UUID,
  title TEXT,
  description TEXT,
  status TEXT,
  is_template BOOLEAN,
  source_template_id UUID,
  project_name TEXT,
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
SECURITY DEFINER
SET search_path = public
AS $$
  WITH latest AS (
    SELECT
      sdv.*,
      row_number() OVER (PARTITION BY sdv.document_id ORDER BY sdv.version_number DESC) AS rn
    FROM public.safety_document_versions sdv
  )
  SELECT
    d.document_id,
    d.title,
    d.description,
    d.status::TEXT,
    d.is_template,
    d.source_template_id,
    d.project_name,
    d.created_by,
    d.updated_by,
    d.created_at,
    d.updated_at,
    l.document_version_id AS latest_document_version_id,
    l.version_number AS latest_version_number,
    l.storage_bucket AS latest_storage_bucket,
    l.storage_path AS latest_storage_path,
    l.file_name AS latest_file_name,
    l.mime_type AS latest_mime_type,
    l.file_size_bytes AS latest_file_size_bytes,
    l.sha256 AS latest_sha256,
    l.uploaded_by AS latest_uploaded_by,
    l.uploaded_at AS latest_uploaded_at
  FROM public.safety_documents d
  LEFT JOIN latest l
    ON l.document_id = d.document_id
   AND l.rn = 1
  ORDER BY d.updated_at DESC;
$$;

CREATE OR REPLACE FUNCTION public.safety_list_series_by_project(
  p_project_name TEXT
)
RETURNS TABLE (
  series_id UUID,
  project_name TEXT,
  document_id UUID,
  document_title TEXT,
  frequency TEXT,
  status TEXT,
  due_time_local TIME,
  time_zone TEXT,
  start_date_local DATE,
  end_date_local DATE,
  allow_late_sign BOOLEAN,
  notes TEXT,
  created_by UUID,
  updated_by UUID,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ,
  materialized_instances BIGINT,
  next_due_at TIMESTAMPTZ
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  WITH base AS (
    SELECT ss.*
    FROM public.schedule_series ss
    WHERE ss.project_name = btrim(p_project_name)
      AND (
        public.is_global_admin()
        OR public.has_project_role(ss.project_name, ARRAY['manager'])
      )
  )
  SELECT
    b.series_id,
    b.project_name,
    b.document_id,
    COALESCE(d.title, 'Untitled') AS document_title,
    b.frequency,
    b.status,
    b.due_time_local,
    b.time_zone,
    b.start_date_local,
    b.end_date_local,
    b.allow_late_sign,
    b.notes,
    b.created_by,
    b.updated_by,
    b.created_at,
    b.updated_at,
    (
      SELECT COUNT(*)
      FROM public.schedule_instances si
      WHERE si.series_id = b.series_id
        AND si.schedule_id IS NOT NULL
    )::BIGINT AS materialized_instances,
    (
      SELECT MIN(
        ((si2.instance_date_local::TEXT || ' ' || b.due_time_local::TEXT)::TIMESTAMP AT TIME ZONE b.time_zone)
      )
      FROM public.schedule_instances si2
      WHERE si2.series_id = b.series_id
        AND si2.instance_date_local >= (NOW() AT TIME ZONE b.time_zone)::DATE
    ) AS next_due_at
  FROM base b
  LEFT JOIN public.safety_documents d ON d.document_id = b.document_id
  ORDER BY b.updated_at DESC;
$$;

CREATE OR REPLACE FUNCTION public.safety_list_instances_by_series(
  p_series_id UUID
)
RETURNS TABLE (
  instance_id UUID,
  series_id UUID,
  schedule_id UUID,
  instance_date_local DATE,
  due_at TIMESTAMPTZ,
  status TEXT,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    si.instance_id,
    si.series_id,
    si.schedule_id,
    si.instance_date_local,
    si.due_at,
    si.status,
    si.created_at,
    si.updated_at
  FROM public.schedule_instances si
  JOIN public.schedule_series ss ON ss.series_id = si.series_id
  WHERE si.series_id = p_series_id
    AND (
      public.is_global_admin()
      OR public.has_project_role(ss.project_name, ARRAY['manager'])
    )
  ORDER BY si.instance_date_local DESC, si.created_at DESC;
$$;

CREATE OR REPLACE FUNCTION public.safety_update_series_status(
  p_series_id UUID,
  p_status TEXT
)
RETURNS TABLE (
  series_id UUID,
  status TEXT,
  updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_current public.schedule_series%ROWTYPE;
  v_next_status TEXT := btrim(lower(COALESCE(p_status, '')));
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_next_status NOT IN ('active', 'paused', 'closed') THEN
    RAISE EXCEPTION 'Invalid status: %', p_status;
  END IF;

  SELECT *
  INTO v_current
  FROM public.schedule_series
  WHERE schedule_series.series_id = p_series_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Series not found: %', p_series_id;
  END IF;

  IF NOT (
    public.is_global_admin()
    OR public.has_project_role(v_current.project_name, ARRAY['manager'])
  ) THEN
    RAISE EXCEPTION 'Only managers/admin can update recurring programs';
  END IF;

  IF v_current.status = 'closed' AND v_next_status <> 'closed' THEN
    RAISE EXCEPTION 'Closed recurring programs cannot be re-opened';
  END IF;

  UPDATE public.schedule_series
  SET status = v_next_status,
      updated_by = v_uid,
      updated_at = NOW()
  WHERE schedule_series.series_id = p_series_id
  RETURNING schedule_series.series_id, schedule_series.status, schedule_series.updated_at
  INTO series_id, status, updated_at;

  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_generate_document_from_template(
  p_master_document_id UUID,
  p_project_name TEXT,
  p_form_payload JSONB DEFAULT '{}'::JSONB
)
RETURNS TABLE (
  document_id UUID,
  document_version_id UUID,
  title TEXT,
  version_number INTEGER
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_master public.safety_documents%ROWTYPE;
  v_project_name TEXT := btrim(COALESCE(p_project_name, ''));
  v_next_number INTEGER;
  v_doc_id UUID;
  v_doc_title TEXT;
  v_sha TEXT;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_project_name = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF NOT (
    public.is_global_admin()
    OR public.has_project_role(v_project_name, ARRAY['manager'])
  ) THEN
    RAISE EXCEPTION 'Only managers/admin can generate pre-start documents';
  END IF;

  SELECT *
  INTO v_master
  FROM public.safety_documents
  WHERE safety_documents.document_id = p_master_document_id
  FOR UPDATE;

  IF NOT FOUND OR COALESCE(v_master.is_template, FALSE) = FALSE THEN
    RAISE EXCEPTION 'Master template not found or not marked as template';
  END IF;

  SELECT COUNT(*)
  INTO v_next_number
  FROM public.safety_documents d
  WHERE d.source_template_id = p_master_document_id
    AND d.project_name = v_project_name;
  v_next_number := v_next_number + 1;

  v_doc_title := format('Daily Pre-Start — %s — v%s', v_project_name, v_next_number);

  INSERT INTO public.safety_documents (
    title,
    description,
    status,
    is_template,
    source_template_id,
    project_name,
    form_payload,
    generated_at,
    created_by,
    updated_by
  )
  VALUES (
    v_doc_title,
    v_master.description,
    'available',
    FALSE,
    p_master_document_id,
    v_project_name,
    COALESCE(p_form_payload, '{}'::JSONB),
    NOW(),
    v_uid,
    v_uid
  )
  RETURNING safety_documents.document_id INTO v_doc_id;

  v_sha := encode(
    digest(
      convert_to(
        format('v1:%s', COALESCE(p_form_payload, '{}'::JSONB)::TEXT),
        'UTF8'
      ),
      'sha256'
    ),
    'hex'
  );

  INSERT INTO public.safety_document_versions (
    document_id,
    version_number,
    storage_bucket,
    storage_path,
    file_name,
    mime_type,
    file_size_bytes,
    sha256,
    uploaded_by
  )
  VALUES (
    v_doc_id,
    1,
    'safety-documents',
    format('%s/v1-generated.pdf', v_doc_id::TEXT),
    format('daily-pre-start-%s-v1.pdf', regexp_replace(lower(v_project_name), '[^a-z0-9]+', '-', 'g')),
    'application/pdf',
    1,
    v_sha,
    v_uid
  )
  RETURNING safety_document_versions.document_version_id, safety_document_versions.version_number
  INTO document_version_id, version_number;

  document_id := v_doc_id;
  title := v_doc_title;
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION public.safety_regenerate_document_from_template(
  p_document_id UUID,
  p_form_payload JSONB DEFAULT '{}'::JSONB
)
RETURNS TABLE (
  document_id UUID,
  document_version_id UUID,
  title TEXT,
  version_number INTEGER
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_doc public.safety_documents%ROWTYPE;
  v_next_version INTEGER;
  v_sha TEXT;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT *
  INTO v_doc
  FROM public.safety_documents
  WHERE safety_documents.document_id = p_document_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Document not found';
  END IF;

  IF COALESCE(v_doc.is_template, FALSE) = TRUE OR v_doc.source_template_id IS NULL THEN
    RAISE EXCEPTION 'Only generated child documents can be regenerated';
  END IF;

  IF NOT (
    public.is_global_admin()
    OR public.has_project_role(v_doc.project_name, ARRAY['manager'])
  ) THEN
    RAISE EXCEPTION 'Only managers/admin can regenerate pre-start documents';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.schedules s
    WHERE s.document_version_id IN (
      SELECT sdv.document_version_id
      FROM public.safety_document_versions sdv
      WHERE sdv.document_id = p_document_id
    )
  ) THEN
    RAISE EXCEPTION 'Cannot regenerate: document already linked to schedules';
  END IF;

  SELECT COALESCE(MAX(sdv.version_number), 0) + 1
  INTO v_next_version
  FROM public.safety_document_versions sdv
  WHERE sdv.document_id = p_document_id;

  v_sha := encode(
    digest(
      convert_to(
        format('v%s:%s', v_next_version, COALESCE(p_form_payload, '{}'::JSONB)::TEXT),
        'UTF8'
      ),
      'sha256'
    ),
    'hex'
  );

  UPDATE public.safety_documents
  SET form_payload = COALESCE(p_form_payload, '{}'::JSONB),
      generated_at = NOW(),
      updated_by = v_uid,
      updated_at = NOW()
  WHERE safety_documents.document_id = p_document_id;

  INSERT INTO public.safety_document_versions (
    document_id,
    version_number,
    storage_bucket,
    storage_path,
    file_name,
    mime_type,
    file_size_bytes,
    sha256,
    uploaded_by
  )
  VALUES (
    p_document_id,
    v_next_version,
    'safety-documents',
    format('%s/v%s-generated.pdf', p_document_id::TEXT, v_next_version),
    format('daily-pre-start-v%s.pdf', v_next_version),
    'application/pdf',
    1,
    v_sha,
    v_uid
  )
  RETURNING safety_document_versions.document_version_id, safety_document_versions.version_number
  INTO document_version_id, version_number;

  document_id := p_document_id;
  title := v_doc.title;
  RETURN NEXT;
END;
$$;

-- Guard template→schedule: ya existe en W2-1b (safety_reject_template_version / trg_schedules_reject_template_version).

GRANT EXECUTE ON FUNCTION public.safety_list_documents_latest() TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_list_series_by_project(TEXT) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_list_instances_by_series(UUID) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_update_series_status(UUID, TEXT) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_generate_document_from_template(UUID, TEXT, JSONB) TO authenticated;

GRANT EXECUTE ON FUNCTION public.safety_regenerate_document_from_template(UUID, JSONB) TO authenticated;
