-- Site order plans: multiple rows per order_id allowed; order_id optional (NULL).
-- Drops UNIQUE on order_id if present (as CONSTRAINT, not INDEX); adds non-unique indexes for lookups.

ALTER TABLE public.site_order_plans
  ALTER COLUMN order_id DROP NOT NULL;

-- Unique enforcement on order_id is typically a UNIQUE CONSTRAINT (owns an index).
-- Dropping the index by name fails with 2BP01; drop the constraint instead.
ALTER TABLE public.site_order_plans DROP CONSTRAINT IF EXISTS uq_site_order_plans_order_id;

ALTER TABLE public.site_order_plans DROP CONSTRAINT IF EXISTS site_order_plans_order_id_key;

-- If a standalone unique INDEX exists with this name (no separate constraint), drop it.
DROP INDEX IF EXISTS public.site_order_plans_order_id_unique;

CREATE INDEX IF NOT EXISTS idx_site_order_plans_order_id
  ON public.site_order_plans (order_id);

CREATE INDEX IF NOT EXISTS idx_site_order_plans_project
  ON public.site_order_plans (project);
