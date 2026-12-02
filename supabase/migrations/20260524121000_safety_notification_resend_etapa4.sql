-- Etapa 4 (Safety / SWMS): Email notifications with Resend.
-- Extends notification_logs and adds queue/list RPCs for dashboard + Edge Function.

set check_function_bodies = off;

alter table if exists public.notification_logs
  add column if not exists schedule_worker_id uuid references public.schedule_workers(schedule_worker_id) on delete cascade,
  add column if not exists recipient_email text,
  add column if not exists requested_by uuid references auth.users(id) on delete set null,
  add column if not exists idempotency_key text;

create unique index if not exists notification_logs_idempotency_key_uidx
  on public.notification_logs(idempotency_key)
  where idempotency_key is not null;

create index if not exists notification_logs_schedule_worker_idx
  on public.notification_logs(schedule_worker_id, created_at desc);

create index if not exists notification_logs_schedule_status_idx
  on public.notification_logs(schedule_id, status, created_at desc);

alter table if exists public.notification_logs enable row level security;

create or replace function public.safety_can_manage_schedule(p_schedule_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  with target_schedule as (
    select s.project_name
    from public.schedules s
    where s.schedule_id = p_schedule_id
    limit 1
  )
  select exists (
    select 1
    from public.profiles p
    where p.user_id = auth.uid()
      and p.global_role = 'admin'
      and p.is_active = true
  )
  or exists (
    select 1
    from target_schedule ts
    join public.project_members pm
      on pm.project_name = ts.project_name
    where pm.user_id = auth.uid()
      and pm.role = 'manager'
      and pm.is_active = true
  );
$$;

drop policy if exists notification_logs_select_policy on public.notification_logs;

create policy notification_logs_select_policy
on public.notification_logs
for select
to authenticated
using (
  public.safety_can_manage_schedule(schedule_id)
  or worker_user_id = auth.uid()
);

revoke insert, update, delete on public.notification_logs from authenticated, anon;

grant select on public.notification_logs to authenticated;

create or replace function public.safety_queue_schedule_notifications(
  p_schedule_id uuid,
  p_schedule_worker_ids uuid[] default null,
  p_template_key text default 'swms_signature_request',
  p_force_resend boolean default false
)
returns setof uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor uuid := auth.uid();
  v_schedule_worker record;
  v_now timestamptz := timezone('utc', now());
  v_existing_id uuid;
  v_existing_status text;
  v_idempotency_key text;
  v_inserted_id uuid;
begin
  if v_actor is null then
    raise exception 'Authentication required';
  end if;

  if not public.safety_can_manage_schedule(p_schedule_id) then
    raise exception 'Not authorized to queue notifications for this schedule';
  end if;

  for v_schedule_worker in
    select
      sw.schedule_worker_id,
      sw.schedule_id,
      sw.recipient_user_id as worker_user_id,
      coalesce(sw.recipient_email, prof.email) as recipient_email
    from public.schedule_workers sw
    left join public.profiles prof on prof.profile_id = sw.profile_id
    where sw.schedule_id = p_schedule_id
      and sw.status <> 'signed'
      and (
        p_schedule_worker_ids is null
        or array_length(p_schedule_worker_ids, 1) is null
        or sw.schedule_worker_id = any(p_schedule_worker_ids)
      )
  loop
    v_idempotency_key := format('%s:%s', v_schedule_worker.schedule_worker_id, p_template_key);

    if p_force_resend then
      v_idempotency_key := format(
        '%s:resend:%s:%s',
        v_idempotency_key,
        extract(epoch from clock_timestamp())::bigint,
        substr(md5(random()::text), 1, 8)
      );
    else
      select nl.notification_id, nl.status
      into v_existing_id, v_existing_status
      from public.notification_logs nl
      where nl.idempotency_key = v_idempotency_key
        and nl.status in ('queued', 'sent')
      order by nl.created_at desc
      limit 1;

      if found then
        if v_existing_status = 'queued' then
          return next v_existing_id;
        end if;
        continue;
      end if;
    end if;

    insert into public.notification_logs (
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
    values (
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
    returning notification_id into v_inserted_id;

    return next v_inserted_id;
  end loop;

  return;
end;
$$;

grant execute on function public.safety_queue_schedule_notifications(uuid, uuid[], text, boolean) to authenticated;

create or replace function public.safety_list_schedule_notifications(
  p_schedule_id uuid
)
returns table (
  notification_id uuid,
  schedule_id uuid,
  schedule_worker_id uuid,
  worker_user_id uuid,
  recipient_email text,
  channel text,
  template_key text,
  status text,
  provider_message_id text,
  error_message text,
  requested_by uuid,
  idempotency_key text,
  created_at timestamptz,
  sent_at timestamptz,
  recipient_full_name text,
  worker_status text
)
language sql
security definer
set search_path = public
as $$
  select
    nl.notification_id,
    nl.schedule_id,
    nl.schedule_worker_id,
    nl.worker_user_id,
    nl.recipient_email,
    nl.channel,
    nl.template_key,
    nl.status,
    nl.provider_message_id,
    nl.error_message,
    nl.requested_by,
    nl.idempotency_key,
    nl.created_at,
    nl.sent_at,
    sw.recipient_full_name,
    sw.status as worker_status
  from public.notification_logs nl
  left join public.schedule_workers sw on sw.schedule_worker_id = nl.schedule_worker_id
  where nl.schedule_id = p_schedule_id
    and (
      public.safety_can_manage_schedule(nl.schedule_id)
      or nl.worker_user_id = auth.uid()
    )
  order by nl.created_at desc;
$$;

grant execute on function public.safety_list_schedule_notifications(uuid) to authenticated;
