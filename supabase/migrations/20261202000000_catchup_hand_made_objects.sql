-- =============================================================================
-- CATCH-UP (dated after the last live migration)
-- Everything else that was made by hand on live and is not in any migration:
--   4 tables (Panels + the 3 Process tables), Specifications.header_details,
--   7 functions (6 analytics reports + duplicate check), 1 trigger, 15 RLS policies,
--   and safety_list_project_managers as changed by hand on live (returns phone, not email).
-- Safe on live: IF NOT EXISTS / OR REPLACE / create-if-missing, so it changes
-- nothing there (the definitions are copied from live).
-- Source: live definitions read on 2 Dec 2026.
-- =============================================================================
CREATE TABLE IF NOT EXISTS public."Panels" (
  "Name" text NOT NULL,
  "Project" text,
  "Status" text,
  "Area" double precision DEFAULT '0'::double precision,
  "Cut Distance" double precision DEFAULT '0'::double precision,
  "Order" text,
  "Creation Date" timestamp without time zone,
  "Comment" text,
  "Image" text,
  "Priority" text,
  "Nest Number" text,
  "Sheet" text,
  CONSTRAINT "Panels_pkey" PRIMARY KEY ("Name"),
  CONSTRAINT "Panels_Order_fkey" FOREIGN KEY ("Order") REFERENCES public."Orders cut"("Order ID") ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS public."Cut Process" (
  "Process ID" text NOT NULL,
  "Stage" text,
  "Panel" text,
  "Responsable" text,
  "Is correct" boolean,
  "Comment" text,
  "Image" text,
  "CNC" text,
  "Date" timestamp without time zone,
  "OFFCUT Saved" boolean,
  "OFFCUT Dimension" text,
  CONSTRAINT "Cut Process_pkey" PRIMARY KEY ("Process ID"),
  CONSTRAINT "Cut Process_Panel_fkey" FOREIGN KEY ("Panel") REFERENCES public."Panels"("Name") ON UPDATE CASCADE ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS public."Manufacturing Process" (
  "Process ID" text NOT NULL,
  "Stage" text,
  "Panel" text,
  "Responsable" text,
  "Is correct" boolean,
  "Corners Check" boolean,
  "Structural Silicone" boolean,
  "Stiffner Attachment" boolean,
  "Colour Check" boolean,
  "Comment" text,
  "Image" text,
  "Date" timestamp without time zone,
  "Type Packaging" text,
  "Location" text,
  "Side" text,
  "Returns Check" boolean,
  "Image2" text,
  "Image3" text,
  CONSTRAINT "Manufacturing Process_pkey" PRIMARY KEY ("Process ID"),
  CONSTRAINT "Manufacturing Process_Panel_fkey" FOREIGN KEY ("Panel") REFERENCES public."Panels"("Name") ON UPDATE CASCADE ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS public."Packaging Process" (
  "Process ID" text NOT NULL,
  "Stage" text,
  "Panel" text,
  "Type" text,
  "Location" text,
  "Date" timestamp without time zone,
  "Responsable" text,
  "Side" text,
  CONSTRAINT "Packaging Process_pkey" PRIMARY KEY ("Process ID"),
  CONSTRAINT "Packaging Process_Panel_fkey" FOREIGN KEY ("Panel") REFERENCES public."Panels"("Name") ON UPDATE CASCADE ON DELETE CASCADE
);

ALTER TABLE public."Specifications" ADD COLUMN IF NOT EXISTS "header_details" jsonb;

ALTER TABLE public."Panels" ENABLE ROW LEVEL SECURITY;

ALTER TABLE public."Cut Process" ENABLE ROW LEVEL SECURITY;

ALTER TABLE public."Manufacturing Process" ENABLE ROW LEVEL SECURITY;

ALTER TABLE public."Packaging Process" ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.get_cut_productivity_by_cnc(start_date date, end_date date)
 RETURNS TABLE(fecha date, cnc text, panel_count numeric, total_area numeric)
 LANGUAGE plpgsql
AS $function$
BEGIN
  RETURN QUERY
  SELECT 
    DATE(cp."Date") as fecha,
    cp."CNC" as cnc,
    COUNT(*)::NUMERIC as panel_count,
    COALESCE(SUM(p."Area")::NUMERIC, 0) as total_area
  FROM public."Cut Process" cp
  LEFT JOIN public."Panels" p ON cp."Panel" = p."Name"
  WHERE DATE(cp."Date") BETWEEN start_date AND end_date
  GROUP BY DATE(cp."Date"), cp."CNC"
  ORDER BY fecha, cnc;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_cut_productivity_by_responsible(start_date date, end_date date)
 RETURNS TABLE(fecha date, responsable text, panel_count numeric, total_area numeric)
 LANGUAGE plpgsql
AS $function$
BEGIN
  RETURN QUERY
  SELECT 
    DATE(cp."Date") as fecha,
    cp."Responsable" as responsable,
    COUNT(*)::NUMERIC as panel_count,
    COALESCE(SUM(p."Area")::NUMERIC, 0) as total_area
  FROM public."Cut Process" cp
  LEFT JOIN public."Panels" p ON cp."Panel" = p."Name"
  WHERE DATE(cp."Date") BETWEEN start_date AND end_date
  GROUP BY DATE(cp."Date"), cp."Responsable"
  ORDER BY fecha, responsable;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_main_metrics_factory_analytics(start_date date, end_date date)
 RETURNS TABLE(total_sqm_cut numeric, total_sqm_manufactured numeric)
 LANGUAGE plpgsql
AS $function$
BEGIN
  RETURN QUERY
  WITH cut_metrics AS (
    SELECT COALESCE(SUM(p."Area"), 0) as total_cut
    FROM public."Cut Process" cp
    JOIN public."Panels" p ON cp."Panel" = p."Name"
    WHERE DATE(cp."Date") BETWEEN start_date AND end_date
  ),
  manufacturing_metrics AS (
    SELECT COALESCE(SUM(p."Area"), 0) as total_manufactured
    FROM public."Manufacturing Process" mp
    JOIN public."Panels" p ON mp."Panel" = p."Name"
    WHERE DATE(mp."Date") BETWEEN start_date AND end_date
  )
  SELECT 
    cm.total_cut::NUMERIC as total_sqm_cut,
    mm.total_manufactured::NUMERIC as total_sqm_manufactured
  FROM cut_metrics cm, manufacturing_metrics mm;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_manufacturing_productivity_by_responsible(start_date date, end_date date)
 RETURNS TABLE(fecha date, responsable text, panel_count numeric, total_area numeric)
 LANGUAGE plpgsql
AS $function$
BEGIN
  RETURN QUERY
  SELECT 
    DATE(mp."Date") as fecha,
    mp."Responsable" as responsable,
    COUNT(*)::NUMERIC as panel_count,
    COALESCE(SUM(p."Area")::NUMERIC, 0) as total_area
  FROM public."Manufacturing Process" mp
  LEFT JOIN public."Panels" p ON mp."Panel" = p."Name"
  WHERE DATE(mp."Date") BETWEEN start_date AND end_date
  GROUP BY DATE(mp."Date"), mp."Responsable"
  ORDER BY fecha, responsable;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_orders_by_project(project_name text, start_date date, end_date date)
 RETURNS TABLE(order_id text, status text, total_area numeric, cut_sqm numeric, manufactured_sqm numeric, panels_count bigint, creation_date timestamp without time zone, expected_date timestamp without time zone, delivered_date timestamp without time zone)
 LANGUAGE plpgsql
AS $function$
BEGIN
  RETURN QUERY
  WITH order_processes AS (
    -- Órdenes que tienen al menos un proceso en el rango de fechas
    SELECT DISTINCT p."Order" as order_id
    FROM public."Panels" p
    WHERE p."Project" = project_name
    AND (
      EXISTS (
        SELECT 1 FROM public."Cut Process" cp 
        WHERE cp."Panel" = p."Name" 
        AND DATE(cp."Date") BETWEEN start_date AND end_date
      )
      OR EXISTS (
        SELECT 1 FROM public."Manufacturing Process" mp 
        WHERE mp."Panel" = p."Name" 
        AND DATE(mp."Date") BETWEEN start_date AND end_date
      )
    )
  ),
  order_metrics AS (
    SELECT 
      p."Order" as order_id,
      oc."Status" as status,
      COALESCE(SUM(p."Area"::NUMERIC), 0) as total_area,
      COALESCE(SUM(CASE WHEN cp."Panel" IS NOT NULL THEN p."Area"::NUMERIC ELSE 0 END), 0) as cut_sqm,
      COALESCE(SUM(CASE WHEN mp."Panel" IS NOT NULL THEN p."Area"::NUMERIC ELSE 0 END), 0) as manufactured_sqm,
      COUNT(p."Name") as panels_count,
      oc."Creation Date"::TIMESTAMP as creation_date,
      oc."Expected to"::TIMESTAMP as expected_date,
      oc."Delivered Date"::TIMESTAMP as delivered_date
    FROM public."Panels" p
    JOIN order_processes op ON p."Order" = op.order_id
    LEFT JOIN public."Orders cut" oc ON p."Order" = oc."Order ID"
    LEFT JOIN public."Cut Process" cp ON p."Name" = cp."Panel" 
      AND DATE(cp."Date") BETWEEN start_date AND end_date
    LEFT JOIN public."Manufacturing Process" mp ON p."Name" = mp."Panel" 
      AND DATE(mp."Date") BETWEEN start_date AND end_date
    GROUP BY p."Order", oc."Status", oc."Creation Date", oc."Expected to", oc."Delivered Date"
  )
  SELECT 
    om.order_id,
    om.status,
    om.total_area,
    om.cut_sqm,
    om.manufactured_sqm,
    om.panels_count,
    om.creation_date,
    om.expected_date,
    om.delivered_date
  FROM order_metrics om
  ORDER BY om.creation_date;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_projects_with_metrics(start_date date, end_date date, pm_filter text DEFAULT NULL::text, status_filter text DEFAULT NULL::text)
 RETURNS TABLE(project_name text, project_number integer, pm text, site_supervisor text, project_start_date date, expected_completion_date date, finalization_date date, status text, total_sqm_cut numeric, total_sqm_manufactured numeric, total_panels bigint, total_orders bigint, real_cut_square_meters numeric, progress_percentage numeric, expected_square_meters numeric, allowed_sqm_to_buy numeric)
 LANGUAGE plpgsql
AS $function$
BEGIN
  RETURN QUERY
  WITH project_processes AS (
    -- Proyectos que tienen al menos un proceso en el rango de fechas
    SELECT DISTINCT p."Project" as project_name
    FROM public."Panels" p
    WHERE EXISTS (
      SELECT 1 FROM public."Cut Process" cp 
      WHERE cp."Panel" = p."Name" 
      AND DATE(cp."Date") BETWEEN start_date AND end_date
    )
    OR EXISTS (
      SELECT 1 FROM public."Manufacturing Process" mp 
      WHERE mp."Panel" = p."Name" 
      AND DATE(mp."Date") BETWEEN start_date AND end_date
    )
  ),
  project_metrics AS (
    SELECT 
      pr."Name" as project_name,
      pr."Number" as project_number,
      pr."PM" as pm,
      pr."Site Supervisor" as site_supervisor,
      pr."Start Date" as project_start_date,
      pr."Expected Completion Date" as expected_completion_date,
      pr."Finalization Date" as finalization_date,
      pr."Status" as status,
      COALESCE(SUM(CASE WHEN cp."Panel" IS NOT NULL THEN p."Area" ELSE 0 END), 0)::NUMERIC as total_sqm_cut,
      COALESCE(SUM(CASE WHEN mp."Panel" IS NOT NULL THEN p."Area" ELSE 0 END), 0)::NUMERIC as total_sqm_manufactured,
      COUNT(DISTINCT CASE WHEN cp."Panel" IS NOT NULL OR mp."Panel" IS NOT NULL THEN p."Name" END) as total_panels,
      COUNT(DISTINCT CASE WHEN cp."Panel" IS NOT NULL OR mp."Panel" IS NOT NULL THEN p."Order" END) as total_orders,
      -- NUEVAS COLUMNAS
      COALESCE(SUM(p."Area"), 0)::NUMERIC as real_cut_square_meters,
      CASE 
        WHEN pr."Expected Square Meters" > 0 THEN 
          ROUND(((COALESCE(SUM(p."Area"), 0)::NUMERIC / pr."Expected Square Meters"::NUMERIC) * 100)::NUMERIC, 2)
        ELSE 0 
      END::NUMERIC as progress_percentage,
      pr."Expected Square Meters"::NUMERIC as expected_square_meters,  -- NUEVA COLUMNA
      pr."Allowed SQM to buy"::NUMERIC as allowed_sqm_to_buy            -- NUEVA COLUMNA
    FROM public."Projects" pr
    JOIN project_processes pp ON pr."Name" = pp.project_name
    LEFT JOIN public."Panels" p ON pr."Name" = p."Project"
    LEFT JOIN public."Cut Process" cp ON p."Name" = cp."Panel" 
      AND DATE(cp."Date") BETWEEN start_date AND end_date
    LEFT JOIN public."Manufacturing Process" mp ON p."Name" = mp."Panel" 
      AND DATE(mp."Date") BETWEEN start_date AND end_date
    WHERE (pm_filter IS NULL OR pr."PM" ILIKE '%' || pm_filter || '%')
      AND (status_filter IS NULL OR pr."Status" ILIKE '%' || status_filter || '%')
    GROUP BY pr."Name", pr."Number", pr."PM", pr."Site Supervisor", 
             pr."Start Date", pr."Expected Completion Date", 
             pr."Finalization Date", pr."Status", pr."Expected Square Meters", pr."Allowed SQM to buy"
  )
  SELECT 
    pm.project_name,
    pm.project_number,
    pm.pm,
    pm.site_supervisor,
    pm.project_start_date,
    pm.expected_completion_date,
    pm.finalization_date,
    pm.status,
    pm.total_sqm_cut,
    pm.total_sqm_manufactured,
    pm.total_panels,
    pm.total_orders,
    pm.real_cut_square_meters,
    pm.progress_percentage,
    pm.expected_square_meters,  -- NUEVA COLUMNA
    pm.allowed_sqm_to_buy       -- NUEVA COLUMNA
  FROM project_metrics pm
  ORDER BY (pm.total_sqm_cut + pm.total_sqm_manufactured) DESC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.prevent_duplicate_manufacturing()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
    -- Si ya existe un registro para este panel, rechazar la inserción
    IF EXISTS (SELECT 1 FROM "Manufacturing Process" WHERE "Panel" = NEW."Panel") THEN
        -- Retornar NULL para cancelar la inserción silenciosamente
        RETURN NULL;
    END IF;
    
    -- Si no existe, permitir la inserción
    RETURN NEW;
END;
$function$;

DO $do$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'public' AND p.proname = 'safety_list_project_managers'
               AND pg_get_function_result(p.oid) <> 'TABLE(member_id uuid, full_name text, phone text)') THEN
    DROP FUNCTION public.safety_list_project_managers(text);
  END IF;
END
$do$;

CREATE OR REPLACE FUNCTION public.safety_list_project_managers(p_project_name text)
 RETURNS TABLE(member_id uuid, full_name text, phone text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_project text := btrim(p_project_name);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_project IS NULL OR v_project = '' THEN
    RAISE EXCEPTION 'Project name is required';
  END IF;

  IF NOT public.safety_user_can_manage_project(v_project) THEN
    RAISE EXCEPTION 'Only managers, site leaders, or admin can view project managers';
  END IF;

  RETURN QUERY
  SELECT
    pm.member_id,
    p.full_name,
    NULLIF(btrim(p.phone), '') AS phone
  FROM public.project_members pm
  JOIN public.profiles p ON p.profile_id = pm.profile_id
  WHERE pm.project_name = v_project
    AND pm.is_active = TRUE
    AND pm.role = 'manager'
  ORDER BY
    p.full_name NULLS LAST,
    phone NULLS LAST;
END;
$function$;

COMMENT ON FUNCTION public.safety_list_project_managers(text) IS 'Lists active Managers on a project for Site Leader escalation (Manage members denied).';

CREATE OR REPLACE TRIGGER trigger_prevent_duplicates BEFORE INSERT ON public."Manufacturing Process" FOR EACH ROW EXECUTE FUNCTION public.prevent_duplicate_manufacturing();

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Cut Process' AND policyname = 'Enable insert for users based on user_id') THEN
    CREATE POLICY "Enable insert for users based on user_id" ON public."Cut Process" AS PERMISSIVE FOR INSERT TO public WITH CHECK ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Cut Process' AND policyname = 'Enable read access for all users') THEN
    CREATE POLICY "Enable read access for all users" ON public."Cut Process" AS PERMISSIVE FOR SELECT TO public USING (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Manufacturing Process' AND policyname = 'Enable insert for users based on user_id') THEN
    CREATE POLICY "Enable insert for users based on user_id" ON public."Manufacturing Process" AS PERMISSIVE FOR INSERT TO public WITH CHECK ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Manufacturing Process' AND policyname = 'Enable read access for all users') THEN
    CREATE POLICY "Enable read access for all users" ON public."Manufacturing Process" AS PERMISSIVE FOR SELECT TO public USING (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Orders cut' AND policyname = 'Enable delete for users based on user_id') THEN
    CREATE POLICY "Enable delete for users based on user_id" ON public."Orders cut" AS PERMISSIVE FOR DELETE TO public USING ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Orders cut' AND policyname = 'Enable insert for authenticated users') THEN
    CREATE POLICY "Enable insert for authenticated users" ON public."Orders cut" AS PERMISSIVE FOR INSERT TO "authenticated" WITH CHECK (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Orders cut' AND policyname = 'Enable read access for all users') THEN
    CREATE POLICY "Enable read access for all users" ON public."Orders cut" AS PERMISSIVE FOR SELECT TO public USING (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Packaging Process' AND policyname = 'Enable insert for users based on user_id') THEN
    CREATE POLICY "Enable insert for users based on user_id" ON public."Packaging Process" AS PERMISSIVE FOR INSERT TO public WITH CHECK ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Packaging Process' AND policyname = 'Enable read access for all users') THEN
    CREATE POLICY "Enable read access for all users" ON public."Packaging Process" AS PERMISSIVE FOR SELECT TO public USING (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Panels' AND policyname = 'Enable insert for authenticated users') THEN
    CREATE POLICY "Enable insert for authenticated users" ON public."Panels" AS PERMISSIVE FOR INSERT TO "authenticated" WITH CHECK (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Panels' AND policyname = 'Enable read access for all users') THEN
    CREATE POLICY "Enable read access for all users" ON public."Panels" AS PERMISSIVE FOR SELECT TO public USING (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Panels' AND policyname = 'Enable update for users based on user_id') THEN
    CREATE POLICY "Enable update for users based on user_id" ON public."Panels" AS PERMISSIVE FOR UPDATE TO public USING (true) WITH CHECK ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Projects' AND policyname = 'Enable insert for users based on user_id') THEN
    CREATE POLICY "Enable insert for users based on user_id" ON public."Projects" AS PERMISSIVE FOR INSERT TO public WITH CHECK ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Projects' AND policyname = 'Enable read access for all users') THEN
    CREATE POLICY "Enable read access for all users" ON public."Projects" AS PERMISSIVE FOR SELECT TO public USING (true);
  END IF;
END
$do$;

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
                 AND tablename = 'Projects' AND policyname = 'Enable update for users based on user_id') THEN
    CREATE POLICY "Enable update for users based on user_id" ON public."Projects" AS PERMISSIVE FOR UPDATE TO public USING (true) WITH CHECK ((( SELECT auth.uid() AS uid) = 'c58f8a0a-2aca-4d93-861a-2fdda78a67a0'::uuid));
  END IF;
END
$do$;
