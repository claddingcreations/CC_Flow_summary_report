-- Safety signature evidence RPC + index + RLS policy tuning
-- Context:
-- - Schedule detail needs manager-facing signature evidence by schedule_worker_id.
-- - Existing project stores evidence in public.signatures.
-- - RLS advisors flagged auth() re-evaluation patterns in signatures policies.

-- 1) Query-performance index for schedule scoped signature evidence lookups.
create index if not exists idx_signatures_schedule_signed_at_worker
  on public.signatures (schedule_id, signed_at desc, schedule_worker_id);

-- 2) RPC consumed by web app: list latest signature evidence per schedule worker.
create or replace function public.safety_list_schedule_worker_signatures(
  p_schedule_id uuid
)
returns table (
  schedule_worker_id uuid,
  signed_at timestamptz,
  signed_name text,
  signature_payload jsonb
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := (select auth.uid());
  v_project_name text;
  v_allowed boolean := false;
begin
  if v_uid is null then
    raise exception 'Authentication required';
  end if;

  if p_schedule_id is null then
    raise exception 'Schedule id is required';
  end if;

  select s.project_name
  into v_project_name
  from public.schedules s
  where s.schedule_id = p_schedule_id
  limit 1;

  if not found then
    raise exception 'Schedule not found';
  end if;

  -- Allow managers/admins for the schedule's project and the assigned signer(s).
  select (
    public.is_global_admin()
    or public.has_project_role(v_project_name, array['manager'])
    or exists (
      select 1
      from public.signatures sig
      where sig.schedule_id = p_schedule_id
        and sig.recipient_user_id = v_uid
    )
  )
  into v_allowed;

  if not v_allowed then
    raise exception 'Not allowed to read signature evidence for this schedule';
  end if;

  return query
  select distinct on (sig.schedule_worker_id)
    sig.schedule_worker_id,
    sig.signed_at,
    sig.signed_name,
    sig.signature_payload
  from public.signatures sig
  where sig.schedule_id = p_schedule_id
    and sig.schedule_worker_id is not null
  order by sig.schedule_worker_id, sig.signed_at desc nulls last, sig.created_at desc;
end;
$$;

grant execute on function public.safety_list_schedule_worker_signatures(uuid) to authenticated;

-- 3) RLS policy tuning for signatures (same behavior, better auth() pattern for planner).
drop policy if exists "signatures: select own_or_manager" on public.signatures;

create policy "signatures: select own_or_manager"
  on public.signatures
  for select
  to authenticated
  using (
    (recipient_user_id = (select auth.uid()))
    or exists (
      select 1
      from public.schedules s
      where s.schedule_id = signatures.schedule_id
        and (
          public.is_global_admin()
          or public.has_project_role(s.project_name, array['manager'])
        )
    )
  );

drop policy if exists "signatures: insert own_assigned_worker" on public.signatures;

create policy "signatures: insert own_assigned_worker"
  on public.signatures
  for insert
  to authenticated
  with check (
    (recipient_user_id = (select auth.uid()))
    and (
      exists (
        select 1
        from public.schedule_workers sw
        join public.schedules s on s.schedule_id = sw.schedule_id
        where sw.schedule_worker_id = signatures.schedule_worker_id
          and sw.schedule_id = signatures.schedule_id
          and s.status = 'active'
          and (
            sw.recipient_user_id = (select auth.uid())
            or (
              sw.recipient_user_id is null
              and sw.profile_id is not null
              and exists (
                select 1
                from public.profiles pr
                where pr.profile_id = sw.profile_id
                  and pr.user_id = (select auth.uid())
              )
            )
          )
      )
    )
    and exists (
      select 1
      from public.schedules s
      where s.schedule_id = signatures.schedule_id
        and s.document_version_id = signatures.document_version_id
    )
  );
