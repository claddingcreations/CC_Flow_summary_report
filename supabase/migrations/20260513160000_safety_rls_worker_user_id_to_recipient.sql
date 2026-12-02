-- Safety/SWMS: alinear RLS y helpers de acceso con schedule_workers.recipient_user_id
-- (Wave 1 seguía usando sw.worker_user_id; 20260513150000 renombró la columna.)

-- ---------------------------------------------------------------------------
-- 1) Funciones usadas por políticas SELECT en safety_documents / versions
-- ---------------------------------------------------------------------------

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
        AND sw.status IN ('pending', 'overdue', 'signed')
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
        AND sw.status IN ('pending', 'overdue', 'signed')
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
    )
$$;

-- ---------------------------------------------------------------------------
-- 2) Quitar políticas Wave 1 que referencian worker_user_id (columna inexistente)
-- ---------------------------------------------------------------------------

DROP POLICY IF EXISTS "schedule_workers: select own_or_manager" ON public.schedule_workers;

DROP POLICY IF EXISTS "schedule_workers: insert managers" ON public.schedule_workers;

DROP POLICY IF EXISTS "schedule_workers: update managers" ON public.schedule_workers;

DROP POLICY IF EXISTS "signatures: select own_or_manager" ON public.signatures;

DROP POLICY IF EXISTS "signatures: insert own_assigned_worker" ON public.signatures;

-- Recrear equivalentes con recipient_user_id (+ asignación por profile_id enlazado a auth)
CREATE POLICY "signatures: select own_or_manager"
  ON public.signatures
  FOR SELECT
  TO authenticated
  USING (
    recipient_user_id = auth.uid()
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
    recipient_user_id = auth.uid()
    AND (
      EXISTS (
        SELECT 1
        FROM public.schedule_workers sw
        JOIN public.schedules s
          ON s.schedule_id = sw.schedule_id
        WHERE sw.schedule_worker_id = signatures.schedule_worker_id
          AND sw.schedule_id = signatures.schedule_id
          AND sw.recipient_user_id = auth.uid()
          AND s.status = 'active'
      )
      OR EXISTS (
        SELECT 1
        FROM public.schedule_workers sw
        JOIN public.schedules s
          ON s.schedule_id = sw.schedule_id
        JOIN public.profiles pr
          ON pr.profile_id = sw.profile_id
         AND pr.user_id = auth.uid()
        WHERE sw.schedule_worker_id = signatures.schedule_worker_id
          AND sw.schedule_id = signatures.schedule_id
          AND s.status = 'active'
      )
    )
    AND EXISTS (
      SELECT 1
      FROM public.schedules s
      WHERE s.schedule_id = signatures.schedule_id
        AND s.document_version_id = signatures.document_version_id
    )
  );
