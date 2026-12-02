-- Migration: Allow stage_id to store AppSheet Stage ID (TEXT) so IDs coincidan entre Supabase y AppSheet.
-- Flujo: crear stages en AppSheet primero, usar el Stage ID devuelto como stage_id en Supabase.

ALTER TABLE public."Stages Order"
  ALTER COLUMN stage_id DROP DEFAULT,
  ALTER COLUMN stage_id TYPE TEXT USING stage_id::text;

COMMENT ON COLUMN public."Stages Order".stage_id IS 'ID del stage; mismo valor que Stage ID en AppSheet (crear en AppSheet primero, luego insertar aquí con ese ID)';
