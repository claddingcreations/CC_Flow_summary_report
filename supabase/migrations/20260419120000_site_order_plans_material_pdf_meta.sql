-- Optional PDF form metadata for Site Material Order plans (area, delivery flags, etc.).
-- Sketch images are not stored; only this JSON is persisted.

ALTER TABLE site_order_plans
  ADD COLUMN IF NOT EXISTS material_pdf_meta jsonb NOT NULL DEFAULT '{}'::jsonb;

COMMENT ON COLUMN site_order_plans.material_pdf_meta IS 'JSON: area, partial_transfer, delivery flags (see MaterialPdfMeta in app).';
