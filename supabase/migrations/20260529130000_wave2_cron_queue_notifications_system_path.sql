-- Wave 2: allow pg_cron to queue notifications without auth.uid().
-- Cron runs as postgres with no JWT; safety_queue_schedule_notifications previously required auth.

CREATE OR REPLACE FUNCTION public.safety_queue_schedule_notifications(
  p_schedule_id uuid,
  p_schedule_worker_ids uuid[] DEFAULT NULL,
  p_template_key text DEFAULT 'swms_signature_request',
  p_force_resend boolean DEFAULT FALSE
)
RETURNS SETOF uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_schedule_worker record;
  v_now timestamptz := timezone('utc', now());
  v_existing_id uuid;
  v_existing_status text;
  v_idempotency_key text;
  v_inserted_id uuid;
  v_system_actor uuid;
BEGIN
  IF v_actor IS NULL THEN
    -- pg_cron / internal SECURITY DEFINER chain (no JWT).
    SELECT s.created_by
    INTO v_system_actor
    FROM public.schedules s
    WHERE s.schedule_id = p_schedule_id
      AND s.status = 'active';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Schedule not found or not active: %', p_schedule_id;
    END IF;

    v_actor := v_system_actor;
  ELSE
    IF NOT public.safety_can_manage_schedule(p_schedule_id) THEN
      RAISE EXCEPTION 'Not authorized to queue notifications for this schedule';
    END IF;
  END IF;

  FOR v_schedule_worker IN
    SELECT
      sw.schedule_worker_id,
      sw.schedule_id,
      sw.recipient_user_id AS worker_user_id,
      coalesce(sw.recipient_email, prof.email) AS recipient_email
    FROM public.schedule_workers sw
    LEFT JOIN public.profiles prof ON prof.profile_id = sw.profile_id
    WHERE sw.schedule_id = p_schedule_id
      AND sw.status <> 'signed'
      AND (
        p_schedule_worker_ids IS NULL
        OR array_length(p_schedule_worker_ids, 1) IS NULL
        OR sw.schedule_worker_id = ANY(p_schedule_worker_ids)
      )
  LOOP
    v_idempotency_key := format('%s:%s', v_schedule_worker.schedule_worker_id, p_template_key);

    IF p_force_resend THEN
      v_idempotency_key := format(
        '%s:resend:%s:%s',
        v_idempotency_key,
        extract(epoch FROM clock_timestamp())::bigint,
        substr(md5(random()::text), 1, 8)
      );
    ELSE
      SELECT nl.notification_id, nl.status
      INTO v_existing_id, v_existing_status
      FROM public.notification_logs nl
      WHERE nl.idempotency_key = v_idempotency_key
        AND nl.status IN ('queued', 'sent')
      ORDER BY nl.created_at DESC
      LIMIT 1;

      IF FOUND THEN
        IF v_existing_status = 'queued' THEN
          RETURN NEXT v_existing_id;
        END IF;
        CONTINUE;
      END IF;
    END IF;

    INSERT INTO public.notification_logs (
      notification_id,
      schedule_id,
      schedule_worker_id,
      worker_user_id,
      recipient_email,
      channel,
      template_key,
      status,
      requested_by,
      idempotency_key,
      created_at
    )
    VALUES (
      gen_random_uuid(),
      v_schedule_worker.schedule_id,
      v_schedule_worker.schedule_worker_id,
      v_schedule_worker.worker_user_id,
      lower(nullif(trim(v_schedule_worker.recipient_email), '')),
      'email',
      p_template_key,
      'queued',
      v_actor,
      v_idempotency_key,
      v_now
    )
    RETURNING notification_id INTO v_inserted_id;

    RETURN NEXT v_inserted_id;
  END LOOP;

  RETURN;
END;
$$;

GRANT EXECUTE ON FUNCTION public.safety_queue_schedule_notifications(uuid, uuid[], text, boolean) TO authenticated;

COMMENT ON FUNCTION public.safety_queue_schedule_notifications(uuid, uuid[], text, boolean) IS
  'Queue signature-request emails. Authenticated: manager/admin only. No JWT (pg_cron): active schedule system path using schedules.created_by as requested_by.';
