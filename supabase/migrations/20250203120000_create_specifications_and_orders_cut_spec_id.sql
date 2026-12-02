-- Migration: Create Specifications table and add specification_id to Orders cut
-- Specifications: Work Order technical data (managed from Work Order Planner, read-only in AppSheet)
-- AppSheet UNIQUEID(): https://support.google.com/appsheet/answer/10108209
-- We use UUID here for Supabase; sync to AppSheet can map or use UNIQUEID("UUID") equivalent.

-- =============================================================================
-- 1. Table "Specifications"
-- =============================================================================
CREATE TABLE public."Specifications" (
  specification_id   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  "Project"          TEXT NOT NULL REFERENCES public."Projects"("Name"),
  "Panel"            TEXT,
  material           JSONB DEFAULT '{}',
  rivet              JSONB DEFAULT '{}',
  cnc                JSONB DEFAULT '{}',
  fold               JSONB DEFAULT '{}',
  tag                JSONB DEFAULT '{}',
  stiffener          JSONB DEFAULT '{}',
  delivery           JSONB DEFAULT '{}',
  image              TEXT,
  created_at         TIMESTAMPTZ DEFAULT NOW(),
  updated_at         TIMESTAMPTZ DEFAULT NOW()
) TABLESPACE pg_default;

COMMENT ON TABLE public."Specifications" IS 'Work Order technical specs; managed in Work Order Planner (Supabase), read-only in AppSheet';

COMMENT ON COLUMN public."Specifications".material IS 'JSONB: { "type": "SAP"|"NCP"|"SS"|"CFC", "thickness": "3mm", "size": "3200x1250", "colour_finish": "Monument", "supplier": "Aodeli" }';

COMMENT ON COLUMN public."Specifications".rivet IS 'JSONB: e.g. ALUMINIUM, STAINLESS, DOME HEAD, ø3.2mm, etc.';

COMMENT ON COLUMN public."Specifications".cnc IS 'JSONB: groove, ROTATE_PANEL_RELATIVE_TO_SHEET, Bridges, etc.';

-- Indexes
CREATE INDEX idx_specifications_project ON public."Specifications" ("Project");

CREATE INDEX idx_specifications_panel ON public."Specifications" ("Panel");

-- Trigger: updated_at
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

CREATE TRIGGER specifications_updated_at
  BEFORE UPDATE ON public."Specifications"
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- =============================================================================
-- 2. RLS: Read for all, Write for authenticated only
-- =============================================================================
ALTER TABLE public."Specifications" ENABLE ROW LEVEL SECURITY;

-- Read access for all users (including anon if needed for public read)
CREATE POLICY "Specifications: read for all"
  ON public."Specifications"
  FOR SELECT
  TO public
  USING (true);

-- Insert/Update/Delete for authenticated users only
CREATE POLICY "Specifications: insert for authenticated"
  ON public."Specifications"
  FOR INSERT
  TO authenticated
  WITH CHECK (true);

CREATE POLICY "Specifications: update for authenticated"
  ON public."Specifications"
  FOR UPDATE
  TO authenticated
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Specifications: delete for authenticated"
  ON public."Specifications"
  FOR DELETE
  TO authenticated
  USING (true);

-- =============================================================================
-- 3. Add specification_id to "Orders cut"
-- =============================================================================
ALTER TABLE public."Orders cut"
  ADD COLUMN IF NOT EXISTS specification_id UUID REFERENCES public."Specifications"(specification_id);

COMMENT ON COLUMN public."Orders cut".specification_id IS 'Reference to Work Order spec; used for PDF and other features';
