-- =============================================================================
-- BASELINE (dated before the first migration, 3 Feb 2025)
-- "Projects" and "Orders cut" were first made by hand in the Supabase dashboard,
-- before migrations were used. The 3 Feb 2025 migrations change them, so an
-- empty database (test project or branch) needs them first, in their ORIGINAL
-- shape: "Orders cut" WITHOUT specification_id (migration 20250203120000 adds it).
-- Safe on live: IF NOT EXISTS / idempotent, so it changes nothing there.
-- Source: live definitions read on 2 Dec 2026.
-- =============================================================================
CREATE TABLE IF NOT EXISTS public."Projects" (
  "Project ID" text,
  "Number" integer,
  "Name" text NOT NULL,
  "PM" text,
  "CC/Subcontractor" text,
  "Site Supervisor" text,
  "Address" text,
  "Description" text,
  "EBA/Non-EBA" text,
  "Status" text,
  "Contact" text,
  "Start Date" date,
  "Expected Completion Date" date,
  "Finalization Date" date,
  "Expected Square Meters" integer,
  "Image" text,
  "Deliveries Allowed" integer,
  "Allowed SQM to buy" integer,
  "Progress Claim Date" date,
  CONSTRAINT "Projects_pkey" PRIMARY KEY ("Name")
);

CREATE TABLE IF NOT EXISTS public."Orders cut" (
  "Order ID" text NOT NULL,
  "Project" text,
  "Status" text,
  "Sheets" text,
  "Responsable" text,
  "Expected to" timestamp without time zone DEFAULT now(),
  "Creation Date" timestamp without time zone DEFAULT now(),
  "Colour" text,
  "Comment" text,
  "Notification" boolean,
  "End Date" timestamp without time zone,
  "Priority" text,
  "Delivered Date" timestamp without time zone,
  CONSTRAINT "Orders cut_pkey" PRIMARY KEY ("Order ID")
);

ALTER TABLE public."Projects" ENABLE ROW LEVEL SECURITY;

ALTER TABLE public."Orders cut" ENABLE ROW LEVEL SECURITY;
