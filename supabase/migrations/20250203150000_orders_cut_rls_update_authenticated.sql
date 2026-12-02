-- Migration: Change "Orders cut" RLS update policy from user_id-based to authenticated users only.
-- Drop the existing policy (name may vary; adjust if your dashboard used a different name).

-- Ensure RLS is enabled on "Orders cut"
ALTER TABLE public."Orders cut" ENABLE ROW LEVEL SECURITY;

-- Drop existing update policy (common names used by Supabase dashboard)
DROP POLICY IF EXISTS "Enable update for users based on user_id" ON public."Orders cut";

-- Allow update for any authenticated user
CREATE POLICY "Orders cut: update for authenticated"
  ON public."Orders cut"
  FOR UPDATE
  TO authenticated
  USING (true)
  WITH CHECK (true);
