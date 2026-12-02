-- schedule_workers: permitir destinatarios sin cuenta Auth todavía (solo email / profile_id).
-- El rename worker_user_id -> recipient_user_id conservó NOT NULL heredado de Wave 1.

ALTER TABLE public.schedule_workers
  ALTER COLUMN recipient_user_id DROP NOT NULL;
