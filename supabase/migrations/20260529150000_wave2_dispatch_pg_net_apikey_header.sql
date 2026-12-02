-- Wave 2: pg_net must send sb_secret_* on apikey header (not Authorization Bearer JWT).

CREATE OR REPLACE FUNCTION public.safety_dispatch_notifications_batch(
  p_notification_ids UUID[]
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project_url TEXT;
  v_secret_key TEXT;
BEGIN
  IF p_notification_ids IS NULL OR array_length(p_notification_ids, 1) IS NULL THEN
    RETURN;
  END IF;

  SELECT decrypted_secret
  INTO v_project_url
  FROM vault.decrypted_secrets
  WHERE name = 'safety_project_url'
  LIMIT 1;

  SELECT decrypted_secret
  INTO v_secret_key
  FROM vault.decrypted_secrets
  WHERE name = 'safety_service_role_key'
  LIMIT 1;

  IF COALESCE(v_project_url, '') = '' OR COALESCE(v_secret_key, '') = '' THEN
    RAISE EXCEPTION 'Missing Vault secrets: safety_project_url / safety_service_role_key';
  END IF;

  PERFORM net.http_post(
    url := v_project_url || '/functions/v1/safety-send-notification',
    headers := jsonb_build_object(
      'apikey', v_secret_key,
      'Content-Type', 'application/json'
    ),
    body := jsonb_build_object('notification_ids', p_notification_ids)
  );
END;
$$;

COMMENT ON FUNCTION public.safety_dispatch_notifications_batch(UUID[]) IS
  'POST queued notification_ids to safety-send-notification via pg_net. Uses Vault secret on apikey header (sb_secret_*).';
