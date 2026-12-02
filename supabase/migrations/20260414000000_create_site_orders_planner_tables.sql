-- Migration: Site Orders Planner (MVP, sin PDF)
-- Crea tablas para planes de órdenes Site (non-panel items) y su detalle:
--   - site_order_plans
--   - site_order_cutting_lines
--   - site_order_manufacture_steps
-- Incluye constraints, índices y RLS.

-- =============================================================================
-- 1) Tabla cabecera: site_order_plans
-- =============================================================================
CREATE TABLE public.site_order_plans (
  plan_id       UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id      TEXT NOT NULL,
  project       TEXT NOT NULL REFERENCES public."Projects"("Name"),
  created_by    TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  document_id   TEXT,
  notes         TEXT,
  CONSTRAINT uq_site_order_plans_order_id UNIQUE (order_id)
) TABLESPACE pg_default;

COMMENT ON TABLE public.site_order_plans IS 'Site Orders Planner: plan header for non-panel items';

COMMENT ON COLUMN public.site_order_plans.order_id IS 'Order ID from AppSheet Orders table';

COMMENT ON COLUMN public.site_order_plans.project IS 'Project name (Projects.Name)';

COMMENT ON COLUMN public.site_order_plans.document_id IS 'Document ID in AppSheet Documents (instruction pack)';

-- updated_at trigger (reutiliza función existente en migraciones previas)
CREATE TRIGGER site_order_plans_updated_at
  BEFORE UPDATE ON public.site_order_plans
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- =============================================================================
-- 2) Tabla detalle: site_order_cutting_lines
-- =============================================================================
CREATE TABLE public.site_order_cutting_lines (
  line_id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  plan_id           UUID NOT NULL REFERENCES public.site_order_plans(plan_id) ON DELETE CASCADE,
  item_id           TEXT,
  item_request_id   TEXT,
  description       TEXT NOT NULL,
  thickness         TEXT,
  size_length       TEXT NOT NULL,
  uom               TEXT NOT NULL,
  qty               NUMERIC NOT NULL,
  unit              TEXT NOT NULL,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_site_order_cutting_lines_qty_positive CHECK (qty > 0),
  CONSTRAINT chk_site_order_cutting_lines_description_not_blank CHECK (btrim(description) <> ''),
  CONSTRAINT chk_site_order_cutting_lines_size_length_not_blank CHECK (btrim(size_length) <> ''),
  CONSTRAINT chk_site_order_cutting_lines_uom_not_blank CHECK (btrim(uom) <> ''),
  CONSTRAINT chk_site_order_cutting_lines_unit_not_blank CHECK (btrim(unit) <> '')
) TABLESPACE pg_default;

COMMENT ON TABLE public.site_order_cutting_lines IS 'Site Orders Planner: cutting list rows per plan';

COMMENT ON COLUMN public.site_order_cutting_lines.item_request_id IS 'Optional Item Request ID from AppSheet Items Request';

-- Duplicados potenciales: único por plan + item_request + size_length cuando item_request_id existe
CREATE UNIQUE INDEX uq_site_order_cutting_lines_plan_itemreq_size
  ON public.site_order_cutting_lines (plan_id, item_request_id, size_length)
  WHERE item_request_id IS NOT NULL;

-- =============================================================================
-- 3) Tabla detalle: site_order_manufacture_steps
-- =============================================================================
CREATE TABLE public.site_order_manufacture_steps (
  step_id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  plan_id        UUID NOT NULL REFERENCES public.site_order_plans(plan_id) ON DELETE CASCADE,
  step_no        INTEGER NOT NULL,
  stage_key      TEXT NOT NULL,
  comment        TEXT NOT NULL,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_site_order_manufacture_steps_plan_step_no UNIQUE (plan_id, step_no),
  CONSTRAINT chk_site_order_manufacture_steps_step_no CHECK (step_no >= 1),
  CONSTRAINT chk_site_order_manufacture_steps_stage_key_not_blank CHECK (btrim(stage_key) <> ''),
  CONSTRAINT chk_site_order_manufacture_steps_comment_not_blank CHECK (btrim(comment) <> '')
) TABLESPACE pg_default;

COMMENT ON TABLE public.site_order_manufacture_steps IS 'Site Orders Planner: manufacture process steps per plan';

COMMENT ON COLUMN public.site_order_manufacture_steps.stage_key IS 'Label del proceso (ej. Bandsaw Machine, Drill, Sand)';

-- =============================================================================
-- 4) Índices recomendados
-- =============================================================================
CREATE INDEX idx_site_order_plans_order_id
  ON public.site_order_plans (order_id);

CREATE INDEX idx_site_order_plans_project
  ON public.site_order_plans (project);

CREATE INDEX idx_site_order_plans_created_at
  ON public.site_order_plans (created_at);

CREATE INDEX idx_site_order_cutting_lines_plan_id
  ON public.site_order_cutting_lines (plan_id);

CREATE INDEX idx_site_order_cutting_lines_item_id
  ON public.site_order_cutting_lines (item_id);

CREATE INDEX idx_site_order_cutting_lines_item_request_id
  ON public.site_order_cutting_lines (item_request_id);

CREATE INDEX idx_site_order_manufacture_steps_plan_id
  ON public.site_order_manufacture_steps (plan_id);

CREATE INDEX idx_site_order_manufacture_steps_stage_key
  ON public.site_order_manufacture_steps (stage_key);

-- =============================================================================
-- 5) RLS
-- =============================================================================
ALTER TABLE public.site_order_plans ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.site_order_cutting_lines ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.site_order_manufacture_steps ENABLE ROW LEVEL SECURITY;

-- SELECT para todos (paridad con otras tablas del dashboard)
CREATE POLICY "site_order_plans: read for all"
  ON public.site_order_plans
  FOR SELECT
  TO public
  USING (true);

CREATE POLICY "site_order_cutting_lines: read for all"
  ON public.site_order_cutting_lines
  FOR SELECT
  TO public
  USING (true);

CREATE POLICY "site_order_manufacture_steps: read for all"
  ON public.site_order_manufacture_steps
  FOR SELECT
  TO public
  USING (true);

-- INSERT/UPDATE/DELETE para authenticated
CREATE POLICY "site_order_plans: insert for authenticated"
  ON public.site_order_plans
  FOR INSERT
  TO authenticated
  WITH CHECK (true);

CREATE POLICY "site_order_plans: update for authenticated"
  ON public.site_order_plans
  FOR UPDATE
  TO authenticated
  USING (true)
  WITH CHECK (true);

CREATE POLICY "site_order_plans: delete for authenticated"
  ON public.site_order_plans
  FOR DELETE
  TO authenticated
  USING (true);

CREATE POLICY "site_order_cutting_lines: insert for authenticated"
  ON public.site_order_cutting_lines
  FOR INSERT
  TO authenticated
  WITH CHECK (true);

CREATE POLICY "site_order_cutting_lines: update for authenticated"
  ON public.site_order_cutting_lines
  FOR UPDATE
  TO authenticated
  USING (true)
  WITH CHECK (true);

CREATE POLICY "site_order_cutting_lines: delete for authenticated"
  ON public.site_order_cutting_lines
  FOR DELETE
  TO authenticated
  USING (true);

CREATE POLICY "site_order_manufacture_steps: insert for authenticated"
  ON public.site_order_manufacture_steps
  FOR INSERT
  TO authenticated
  WITH CHECK (true);

CREATE POLICY "site_order_manufacture_steps: update for authenticated"
  ON public.site_order_manufacture_steps
  FOR UPDATE
  TO authenticated
  USING (true)
  WITH CHECK (true);

CREATE POLICY "site_order_manufacture_steps: delete for authenticated"
  ON public.site_order_manufacture_steps
  FOR DELETE
  TO authenticated
  USING (true);
