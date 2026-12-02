-- Safety/SWMS Wave 2 — series + instances foundation
-- Recurring compliance (daily pre-start, weekly SWMS, etc.)
--
-- Schema: full recurrence catalog (CHECK). Wizard/cron logic may implement in phases;
--         see docs/safety/safety-wave2-etapa-w2-0-plan.md

-- ---------------------------------------------------------------------------
-- schedule_series — repeating rule (not a live schedule row)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.schedule_series (
  series_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  project_name TEXT NOT NULL REFERENCES public."Projects"("Name") ON UPDATE CASCADE,
  -- Library document (generated or picked PDF). NOT is_template master.
  document_id UUID NOT NULL REFERENCES public.safety_documents(document_id),
  frequency TEXT NOT NULL DEFAULT 'daily',
  status TEXT NOT NULL DEFAULT 'active',
  due_time_local TIME NOT NULL,
  time_zone TEXT NOT NULL DEFAULT 'Australia/Brisbane',
  allow_late_sign BOOLEAN NOT NULL DEFAULT true,
  start_date_local DATE,
  end_date_local DATE,
  -- daily: every calendar day; weekdays: Mon–Fri (or use frequency='weekdays')
  weekdays_only BOOLEAN NOT NULL DEFAULT false,
  -- weekly / biweekly: 0=Sun … 6=Sat (ISO DOW optional later)
  days_of_week SMALLINT[] CHECK (
    days_of_week IS NULL
    OR days_of_week <@ ARRAY[0, 1, 2, 3, 4, 5, 6]::SMALLINT[]
  ),
  interval_weeks INTEGER NOT NULL DEFAULT 1 CHECK (interval_weeks >= 1),
  -- monthly: day_of_month 1–31; week_of_month 1–5 (5=last) with days_of_week[1]
  day_of_month SMALLINT CHECK (day_of_month IS NULL OR (day_of_month >= 1 AND day_of_month <= 31)),
  week_of_month SMALLINT CHECK (week_of_month IS NULL OR (week_of_month >= 1 AND week_of_month <= 5)),
  -- custom / future rules (SiteDocs-style) without another migration
  recurrence_rule JSONB,
  notes TEXT,
  created_by UUID REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_schedule_series_frequency CHECK (
    frequency IN (
      'daily',
      'weekdays',
      'weekly',
      'biweekly',
      'monthly',
      'custom'
    )
  ),
  CONSTRAINT chk_schedule_series_status CHECK (
    status IN ('active', 'paused', 'closed')
  ),
  CONSTRAINT chk_schedule_series_monthly_fields CHECK (
    frequency <> 'monthly'
    OR day_of_month IS NOT NULL
    OR (week_of_month IS NOT NULL AND days_of_week IS NOT NULL AND cardinality(days_of_week) >= 1)
  )
) TABLESPACE pg_default;

COMMENT ON COLUMN public.schedule_series.frequency IS
  'daily|weekdays|weekly|biweekly|monthly|custom — evaluator in RPC/cron; schema holds full catalog.';

COMMENT ON COLUMN public.schedule_series.recurrence_rule IS
  'Optional JSON for custom recurrence (interval, end_date, max_occurrences). Wave 2.1+ evaluator.';

-- ---------------------------------------------------------------------------
-- schedule_series_recipients — default workers for each materialized schedule
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.schedule_series_recipients (
  series_recipient_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  series_id UUID NOT NULL REFERENCES public.schedule_series(series_id) ON DELETE CASCADE,
  recipient_user_id UUID REFERENCES auth.users(id),
  profile_id UUID,
  recipient_email TEXT,
  recipient_full_name TEXT,
  membership_state public.safety_membership_state NOT NULL DEFAULT 'non_member',
  invitation_status public.safety_invitation_status NOT NULL DEFAULT 'requested',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_series_recipient_identity CHECK (
    recipient_user_id IS NOT NULL
    OR profile_id IS NOT NULL
    OR (recipient_email IS NOT NULL AND btrim(recipient_email) <> '')
  )
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_schedule_series_recipients_series
  ON public.schedule_series_recipients (series_id);

-- ---------------------------------------------------------------------------
-- schedule_instances — calendar slot (plan); schedule = execution (signatures)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.schedule_instances (
  instance_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  series_id UUID NOT NULL REFERENCES public.schedule_series(series_id) ON DELETE CASCADE,
  schedule_id UUID REFERENCES public.schedules(schedule_id) ON DELETE SET NULL,
  instance_date_local DATE NOT NULL,
  due_at TIMESTAMPTZ NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_schedule_instances_series_date UNIQUE (series_id, instance_date_local),
  CONSTRAINT chk_schedule_instances_status CHECK (
    status IN ('pending', 'materialized', 'completed', 'overdue', 'closed', 'skipped')
  )
) TABLESPACE pg_default;

-- ---------------------------------------------------------------------------
-- Link one-off execution schedules back to series (nullable)
-- ---------------------------------------------------------------------------
ALTER TABLE public.schedules
  ADD COLUMN IF NOT EXISTS series_id UUID REFERENCES public.schedule_series(series_id) ON DELETE SET NULL;

ALTER TABLE public.schedules
  ADD COLUMN IF NOT EXISTS instance_id UUID REFERENCES public.schedule_instances(instance_id) ON DELETE SET NULL;

-- One-off schedules may omit due date (Wave 2). No-op if already nullable.
ALTER TABLE public.schedules
  ALTER COLUMN due_at DROP NOT NULL;

CREATE INDEX IF NOT EXISTS idx_schedules_series_id
  ON public.schedules (series_id)
  WHERE series_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_schedule_series_project_status
  ON public.schedule_series (project_name, status);

CREATE INDEX IF NOT EXISTS idx_schedule_instances_series_status
  ON public.schedule_instances (series_id, status, instance_date_local);

-- ---------------------------------------------------------------------------
-- Developer observability (not PM UI)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.safety_cron_runs (
  run_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  job_name TEXT NOT NULL,
  started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  finished_at TIMESTAMPTZ,
  target_date_local DATE,
  series_scanned INTEGER NOT NULL DEFAULT 0,
  instances_created INTEGER NOT NULL DEFAULT 0,
  schedules_created INTEGER NOT NULL DEFAULT 0,
  notifications_queued INTEGER NOT NULL DEFAULT 0,
  notifications_sent INTEGER NOT NULL DEFAULT 0,
  notifications_failed INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'running',
  error_message TEXT,
  details JSONB,
  CONSTRAINT chk_safety_cron_runs_status CHECK (
    status IN ('running', 'success', 'partial', 'failed')
  )
) TABLESPACE pg_default;

CREATE INDEX IF NOT EXISTS idx_safety_cron_runs_started
  ON public.safety_cron_runs (started_at DESC);

COMMENT ON TABLE public.safety_cron_runs IS
  'Business metrics for safety cron jobs. Infra runs: cron.job_run_details + Dashboard Integrations → Cron.';

-- ---------------------------------------------------------------------------
-- updated_at trigger
-- ---------------------------------------------------------------------------
DROP TRIGGER IF EXISTS schedule_series_updated_at ON public.schedule_series;

CREATE TRIGGER schedule_series_updated_at
  BEFORE UPDATE ON public.schedule_series
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
ALTER TABLE public.schedule_series ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.schedule_instances ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.schedule_series_recipients ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.safety_cron_runs ENABLE ROW LEVEL SECURITY;

CREATE POLICY "schedule_series: select project_members"
  ON public.schedule_series
  FOR SELECT
  TO authenticated
  USING (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager', 'worker'])
  );

CREATE POLICY "schedule_series: write managers"
  ON public.schedule_series
  FOR ALL
  TO authenticated
  USING (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager'])
  )
  WITH CHECK (
    public.is_global_admin()
    OR public.has_project_role(project_name, ARRAY['manager'])
  );

CREATE POLICY "schedule_instances: select project_members"
  ON public.schedule_instances
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedule_series ss
      WHERE ss.series_id = schedule_instances.series_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(ss.project_name, ARRAY['manager', 'worker'])
        )
    )
  );

CREATE POLICY "schedule_instances: write managers"
  ON public.schedule_instances
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedule_series ss
      WHERE ss.series_id = schedule_instances.series_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(ss.project_name, ARRAY['manager'])
        )
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.schedule_series ss
      WHERE ss.series_id = schedule_instances.series_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(ss.project_name, ARRAY['manager'])
        )
    )
  );

CREATE POLICY "schedule_series_recipients: select project_members"
  ON public.schedule_series_recipients
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedule_series ss
      WHERE ss.series_id = schedule_series_recipients.series_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(ss.project_name, ARRAY['manager', 'worker'])
        )
    )
  );

CREATE POLICY "schedule_series_recipients: write managers"
  ON public.schedule_series_recipients
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.schedule_series ss
      WHERE ss.series_id = schedule_series_recipients.series_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(ss.project_name, ARRAY['manager'])
        )
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.schedule_series ss
      WHERE ss.series_id = schedule_series_recipients.series_id
        AND (
          public.is_global_admin()
          OR public.has_project_role(ss.project_name, ARRAY['manager'])
        )
    )
  );

-- Cron runs: admin / service role only (no authenticated PM policy)
CREATE POLICY "safety_cron_runs: admin select"
  ON public.safety_cron_runs
  FOR SELECT
  TO authenticated
  USING (public.is_global_admin());
