-- Safety/SWMS Wave 2 — W2-1b: template masters catalog (Daily Pre-Start, Toolbox Talk)
-- Depends on: Wave 1 safety_documents
-- Run before: 20260527120100_wave2_series_rpcs.sql (RPCs reference is_template)

ALTER TABLE public.safety_documents
  ADD COLUMN IF NOT EXISTS is_template BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS source_template_id UUID NULL REFERENCES public.safety_documents(document_id);

COMMENT ON COLUMN public.safety_documents.is_template IS
  'True para template master (Daily Pre-Start, Toolbox Talk).';

COMMENT ON COLUMN public.safety_documents.source_template_id IS
  'Documento template master desde el cual se genero un hijo (recurring series).';

INSERT INTO public.safety_documents (title, description, status, is_template)
SELECT v.title, v.description, v.status, v.is_template
FROM (
  VALUES
    ('Daily Pre-Start', 'Template master for daily pre-start checklist', 'available', TRUE),
    ('Toolbox Talk', 'Template master for toolbox talk checklist', 'available', TRUE)
) AS v(title, description, status, is_template)
WHERE NOT EXISTS (
  SELECT 1
  FROM public.safety_documents d
  WHERE d.is_template = TRUE
    AND lower(btrim(d.title)) = lower(btrim(v.title))
);

-- OUT signature changes (is_template): CREATE OR REPLACE is not enough in Postgres.
DROP FUNCTION IF EXISTS public.safety_list_documents_latest();

CREATE FUNCTION public.safety_list_documents_latest()
RETURNS TABLE (
  document_id UUID,
  title TEXT,
  description TEXT,
  status TEXT,
  is_template BOOLEAN,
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

CREATE OR REPLACE FUNCTION public.safety_reject_template_version()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_is_template BOOLEAN;
BEGIN
  SELECT d.is_template
  INTO v_is_template
  FROM public.safety_document_versions v
  JOIN public.safety_documents d ON d.document_id = v.document_id
  WHERE v.document_version_id = NEW.document_version_id;

  IF COALESCE(v_is_template, FALSE) THEN
    RAISE EXCEPTION 'Template masters cannot be assigned directly to schedules';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_schedules_reject_template_version ON public.schedules;

CREATE TRIGGER trg_schedules_reject_template_version
  BEFORE INSERT OR UPDATE OF document_version_id ON public.schedules
  FOR EACH ROW
  EXECUTE FUNCTION public.safety_reject_template_version();

GRANT EXECUTE ON FUNCTION public.safety_list_documents_latest() TO authenticated;
