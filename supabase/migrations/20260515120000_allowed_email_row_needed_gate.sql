-- CC Flow Web Platform — Allowlist: insertar fila en allowed_emails solo cuando hace falta
--
-- Regla (alineada con hook_validate_signup_allowlist):
-- - No fila si el email ya existe en auth.users.
-- - No fila si modo flexible y el dominio coincide con signup_access_settings.allowed_domain.
-- - Sí fila para externos sin cuenta (y en modo strict también para @dominio sin cuenta previa).
--
-- Punto único: public.allowed_email_row_needed(text)
-- - Trigger BEFORE INSERT en allowed_emails (vía tg_normalize_allowed_email).
-- - Filtro en safety_create_schedule_with_recipients.

CREATE OR REPLACE FUNCTION public.allowed_email_row_needed(p_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_email TEXT := lower(btrim(coalesce(p_email, '')));
  v_domain TEXT;
  v_cfg_domain TEXT;
  v_mode public.signup_allowlist_mode;
BEGIN
  IF v_email = '' OR position('@' IN v_email) = 0 THEN
    RETURN FALSE;
  END IF;

  v_domain := split_part(v_email, '@', 2);

  SELECT lower(btrim(allowed_domain)), mode
  INTO v_cfg_domain, v_mode
  FROM public.signup_access_settings
  WHERE singleton = TRUE;

  v_cfg_domain := coalesce(v_cfg_domain, 'claddingcreations.com.au');

  IF EXISTS (
    SELECT 1
    FROM auth.users u
    WHERE lower(btrim(coalesce(u.email, ''))) = v_email
  ) THEN
    RETURN FALSE;
  END IF;

  IF v_mode = 'flexible'::public.signup_allowlist_mode AND v_domain = v_cfg_domain THEN
    RETURN FALSE;
  END IF;

  RETURN TRUE;
END;
$$;

COMMENT ON FUNCTION public.allowed_email_row_needed(TEXT) IS
  'TRUE si conviene persistir allowed_emails: externo sin auth.users; en flexible no hace falta fila para el dominio corporativo.';

CREATE OR REPLACE FUNCTION public.tg_normalize_allowed_email()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.email := lower(btrim(NEW.email));

  IF TG_OP = 'INSERT' AND NOT public.allowed_email_row_needed(NEW.email) THEN
    RETURN NULL;
  END IF;

  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.tg_normalize_allowed_email() IS
  'Normaliza email; en INSERT omite la fila si allowed_email_row_needed es FALSE.';

CREATE OR REPLACE FUNCTION public.safety_create_schedule_with_recipients(
  p_project_name TEXT,
  p_document_version_id UUID,
  p_due_at TIMESTAMPTZ,
  p_allow_late_sign BOOLEAN,
  p_notes TEXT,
  p_recipients JSONB
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_schedule_id UUID;
  v_uid UUID := auth.uid();
  v_project TEXT := btrim(p_project_name);
  v_inserted INTEGER := 0;
  item JSONB;
  v_r_uid UUID;
  v_p_id UUID;
  v_email TEXT;
  v_full_name TEXT;
  v_ms public.safety_membership_state;
  v_inv public.safety_invitation_status;
  v_prof_uid UUID;
  v_prof_email TEXT;
BEGIN
  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF p_document_version_id IS NULL THEN
    RAISE EXCEPTION 'Document version is required';
  END IF;

  IF p_recipients IS NULL OR jsonb_typeof(p_recipients) <> 'array' OR jsonb_array_length(p_recipients) = 0 THEN
    RAISE EXCEPTION 'At least one recipient is required';
  END IF;

  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.user_id = v_uid
        AND p.global_role = 'admin'
        AND p.is_active = TRUE
    )
    OR EXISTS (
      SELECT 1
      FROM public.project_members pm
      WHERE pm.project_name = v_project
        AND pm.user_id = v_uid
        AND pm.role = 'manager'
        AND pm.is_active = TRUE
    )
  ) THEN
    RAISE EXCEPTION 'Only managers/admin can create schedules';
  END IF;

  INSERT INTO public.schedules (
    project_name,
    document_version_id,
    status,
    due_at,
    allow_late_sign,
    notes,
    created_by,
    updated_by
  ) VALUES (
    v_project,
    p_document_version_id,
    'active',
    p_due_at,
    COALESCE(p_allow_late_sign, TRUE),
    NULLIF(btrim(COALESCE(p_notes, '')), ''),
    v_uid,
    v_uid
  )
  RETURNING schedule_id INTO v_schedule_id;

  DROP TABLE IF EXISTS tmp_safety_schedule_recipients;
  CREATE TEMP TABLE tmp_safety_schedule_recipients (
    recipient_user_id UUID,
    profile_id UUID,
    recipient_email TEXT,
    recipient_full_name TEXT,
    membership_state public.safety_membership_state,
    invitation_status public.safety_invitation_status
  ) ON COMMIT DROP;

  FOR item IN SELECT elem FROM jsonb_array_elements(p_recipients) AS t(elem)
  LOOP
    v_r_uid := NULL;
    v_p_id := NULL;
    v_email := NULL;
    v_full_name := NULL;

    IF (item->>'recipient_user_id') ~* '^[0-9a-fA-F-]{36}$' THEN
      v_r_uid := (item->>'recipient_user_id')::uuid;
    END IF;

    IF (item->>'profile_id') ~* '^[0-9a-fA-F-]{36}$' THEN
      v_p_id := (item->>'profile_id')::uuid;
    END IF;

    v_email := NULLIF(lower(btrim(item->>'recipient_email')), '');
    v_full_name := NULLIF(btrim(item->>'recipient_full_name'), '');

    IF item->>'membership_state' IN ('project_member', 'non_member') THEN
      v_ms := (item->>'membership_state')::public.safety_membership_state;
    ELSE
      v_ms := 'non_member'::public.safety_membership_state;
    END IF;

    IF item->>'invitation_status' IN ('requested', 'invited', 'joined', 'signed', 'failed', 'cancelled') THEN
      v_inv := (item->>'invitation_status')::public.safety_invitation_status;
    ELSE
      v_inv := 'requested'::public.safety_invitation_status;
    END IF;

    IF v_p_id IS NOT NULL THEN
      SELECT p.user_id, lower(btrim(p.email))
      INTO v_prof_uid, v_prof_email
      FROM public.profiles p
      WHERE p.profile_id = v_p_id
      LIMIT 1;
      IF NOT FOUND THEN
        CONTINUE;
      END IF;
      v_r_uid := COALESCE(v_r_uid, v_prof_uid);
      v_email := COALESCE(v_email, v_prof_email);
    ELSIF v_r_uid IS NOT NULL THEN
      SELECT p.profile_id, lower(btrim(p.email))
      INTO v_p_id, v_prof_email
      FROM public.profiles p
      WHERE p.user_id = v_r_uid
      LIMIT 1;
      IF NOT FOUND THEN
        CONTINUE;
      END IF;
      v_email := COALESCE(v_email, v_prof_email);
    ELSIF v_email IS NOT NULL AND position('@' IN v_email) > 1 THEN
      INSERT INTO public.profiles (
        user_id,
        email,
        full_name,
        job_title,
        global_role,
        is_active
      )
      VALUES (
        NULL,
        v_email,
        NULLIF(v_full_name, ''),
        'Recent Labourer',
        'user',
        TRUE
      )
      ON CONFLICT ((lower(email)))
      DO UPDATE SET
        is_active = TRUE,
        full_name = COALESCE(NULLIF(EXCLUDED.full_name, ''), public.profiles.full_name),
        updated_at = timezone('utc'::text, now())
      RETURNING profile_id INTO v_p_id;

      SELECT p.user_id, lower(btrim(p.email))
      INTO v_prof_uid, v_prof_email
      FROM public.profiles p
      WHERE p.profile_id = v_p_id
      LIMIT 1;

      v_r_uid := v_prof_uid;
      v_email := COALESCE(v_email, v_prof_email);
    ELSE
      CONTINUE;
    END IF;

    IF v_p_id IS NULL THEN
      CONTINUE;
    END IF;

    INSERT INTO tmp_safety_schedule_recipients (
      recipient_user_id,
      profile_id,
      recipient_email,
      recipient_full_name,
      membership_state,
      invitation_status
    )
    VALUES (
      v_r_uid,
      v_p_id,
      v_email,
      v_full_name,
      v_ms,
      v_inv
    );
  END LOOP;

  DELETE FROM tmp_safety_schedule_recipients d
  WHERE d.ctid IN (
    SELECT x.ctid
    FROM (
      SELECT ctid,
        row_number() OVER (PARTITION BY profile_id ORDER BY ctid) AS rn
      FROM tmp_safety_schedule_recipients
    ) x
    WHERE x.rn > 1
  );

  INSERT INTO public.project_members (
    project_name,
    profile_id,
    user_id,
    role,
    source_role,
    is_active
  )
  SELECT DISTINCT ON (sr.profile_id)
    v_project,
    sr.profile_id,
    p.user_id,
    'worker',
    'schedule_invite',
    TRUE
  FROM tmp_safety_schedule_recipients sr
  JOIN public.profiles p ON p.profile_id = sr.profile_id
  ON CONFLICT (project_name, profile_id) DO UPDATE
  SET
    is_active = TRUE,
    user_id = COALESCE(public.project_members.user_id, excluded.user_id),
    role = CASE
      WHEN public.project_members.role = 'manager' THEN public.project_members.role
      ELSE 'worker'
    END,
    source_role = CASE
      WHEN public.project_members.role = 'manager' THEN public.project_members.source_role
      WHEN public.project_members.source_role = 'manual' THEN public.project_members.source_role
      ELSE COALESCE(public.project_members.source_role, excluded.source_role)
    END,
    updated_at = timezone('utc'::text, now());

  WITH upsert_allowlist AS (
    INSERT INTO public.allowed_emails (email, is_active, note)
    SELECT DISTINCT
      lower(btrim(COALESCE(sr.recipient_email, p.email))),
      TRUE,
      format('Safety Request Signature invite for project %s', v_project)
    FROM tmp_safety_schedule_recipients sr
    JOIN public.profiles p ON p.profile_id = sr.profile_id
    WHERE COALESCE(sr.recipient_email, p.email) IS NOT NULL
      AND btrim(COALESCE(sr.recipient_email, p.email)) <> ''
      AND public.allowed_email_row_needed(lower(btrim(COALESCE(sr.recipient_email, p.email))))
    ON CONFLICT (email) DO UPDATE
      SET is_active = TRUE,
          note = excluded.note
    RETURNING email
  ),
  inserted AS (
    INSERT INTO public.schedule_workers (
      schedule_id,
      recipient_user_id,
      profile_id,
      recipient_email,
      recipient_full_name,
      membership_state,
      invitation_status,
      status,
      assigned_by,
      invited_at,
      joined_at
    )
    SELECT
      v_schedule_id,
      COALESCE(sr.recipient_user_id, p.user_id),
      sr.profile_id,
      lower(btrim(COALESCE(sr.recipient_email, p.email))),
      sr.recipient_full_name,
      CASE
        WHEN EXISTS (
          SELECT 1
          FROM public.project_members pm
          WHERE pm.project_name = v_project
            AND pm.is_active = TRUE
            AND pm.role = 'worker'
            AND (
              (COALESCE(sr.recipient_user_id, p.user_id) IS NOT NULL
                AND pm.user_id IS NOT DISTINCT FROM COALESCE(sr.recipient_user_id, p.user_id))
              OR (sr.profile_id IS NOT NULL AND pm.profile_id = sr.profile_id)
            )
        ) THEN 'project_member'::public.safety_membership_state
        ELSE sr.membership_state
      END AS resolved_membership_state,
      CASE
        WHEN sr.invitation_status = 'requested' AND COALESCE(sr.recipient_user_id, p.user_id) IS NULL THEN 'invited'::public.safety_invitation_status
        ELSE sr.invitation_status
      END AS invitation_status,
      CASE
        WHEN sr.invitation_status = 'signed' THEN 'signed'
        ELSE 'pending'
      END AS status,
      v_uid,
      CASE
        WHEN (COALESCE(sr.recipient_user_id, p.user_id) IS NULL) OR sr.invitation_status IN ('invited', 'joined', 'signed')
          THEN timezone('utc'::text, now())
        ELSE NULL
      END AS invited_at,
      CASE
        WHEN sr.invitation_status IN ('joined', 'signed') THEN timezone('utc'::text, now())
        ELSE NULL
      END AS joined_at
    FROM tmp_safety_schedule_recipients sr
    JOIN public.profiles p ON p.profile_id = sr.profile_id
    ON CONFLICT DO NOTHING
    RETURNING schedule_worker_id
  )
  SELECT COUNT(*) INTO v_inserted
  FROM inserted;

  IF v_inserted = 0 THEN
    DELETE FROM public.schedules WHERE schedule_id = v_schedule_id;
    RAISE EXCEPTION 'No valid recipients found';
  END IF;

  RETURN v_schedule_id;
END;
$$;

COMMENT ON FUNCTION public.safety_create_schedule_with_recipients(text, uuid, timestamptz, boolean, text, jsonb) IS
  'Crea schedule + destinatarios; allowlist solo si allowed_email_row_needed; SECURITY DEFINER con chequeo manager/admin.';
