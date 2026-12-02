-- Migration: Create "Stages Order" table (parity with AppSheet + Name, Estimated time, Number stage)
-- Used when Manager releases an order from Work Order Planner; stages are created in Supabase and AppSheet.

-- =============================================================================
-- 1. Table "Stages Order"
-- =============================================================================
CREATE TABLE public."Stages Order" (
  stage_id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  "Order"          TEXT NOT NULL REFERENCES public."Orders cut"("Order ID") ON DELETE CASCADE,
  "Action"         TEXT NOT NULL,
  "Name"           TEXT NOT NULL,
  "Estimated time" TEXT,
  "Number stage"   INTEGER NOT NULL,
  "Start Time"     TIMESTAMP,
  "Stop Time"      TIMESTAMP,
  "Location"       TEXT,
  "Image"          TEXT,
  "Extra Location" TEXT,
  "Quality Control" BOOLEAN DEFAULT false,
  created_at       TIMESTAMPTZ DEFAULT NOW()
) TABLESPACE pg_default;

COMMENT ON TABLE public."Stages Order" IS 'Workflow stages per order; created on Release from Work Order Planner; synced with AppSheet';

COMMENT ON COLUMN public."Stages Order"."Name" IS 'From WORKFLOW_STAGE_CATALOG label (AppSheet: Text)';

COMMENT ON COLUMN public."Stages Order"."Estimated time" IS 'Duration; user can modify. Stored as text (e.g. 4h, External, 3-5 days) to match AppSheet Duration flexibility';

COMMENT ON COLUMN public."Stages Order"."Number stage" IS 'Order/sequence of the stage (AppSheet: Number)';

COMMENT ON COLUMN public."Stages Order"."Start Time" IS 'No timezone; format as in AppSheet e.g. 08/05/2024 22:56:21';

COMMENT ON COLUMN public."Stages Order"."Stop Time" IS 'No timezone; format as in AppSheet e.g. 08/05/2024 22:56:21';

CREATE INDEX idx_stages_order_order ON public."Stages Order" ("Order");

CREATE INDEX idx_stages_order_number ON public."Stages Order" ("Order", "Number stage");

-- =============================================================================
-- 2. RLS
-- =============================================================================
ALTER TABLE public."Stages Order" ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Stages Order: read for all"
  ON public."Stages Order"
  FOR SELECT
  TO public
  USING (true);

CREATE POLICY "Stages Order: insert for authenticated"
  ON public."Stages Order"
  FOR INSERT
  TO authenticated
  WITH CHECK (true);

CREATE POLICY "Stages Order: update for authenticated"
  ON public."Stages Order"
  FOR UPDATE
  TO authenticated
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Stages Order: delete for authenticated"
  ON public."Stages Order"
  FOR DELETE
  TO authenticated
  USING (true);
