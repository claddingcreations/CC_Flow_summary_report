-- Migration: Add Comment (longtext) and External (Yes/No) to Stages Order for AppSheet sync.
-- Comment: free text per stage; External: boolean (outsourced stage).

ALTER TABLE public."Stages Order"
  ADD COLUMN IF NOT EXISTS "Comment" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "External" boolean DEFAULT false;

COMMENT ON COLUMN public."Stages Order"."Comment" IS 'Comentario opcional del stage (sync con AppSheet Stages Order)';

COMMENT ON COLUMN public."Stages Order"."External" IS 'Si el stage es externalizado/outsourced (sync con AppSheet Stages Order)';
