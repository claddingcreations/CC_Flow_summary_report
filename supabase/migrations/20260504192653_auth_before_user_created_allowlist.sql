-- Auth allowlist for CC Flow Web Platform:
-- - Allowed domain: @claddingcreations.com.au
-- - External approved emails in allowlist table
-- - Rule mode: strict (domain AND allowlist) or flexible (domain OR allowlist)

do $$
begin
  create type public.signup_allowlist_mode as enum ('strict', 'flexible');
exception
  when duplicate_object then null;
end $$;

create table if not exists public.signup_access_settings (
  singleton boolean primary key default true check (singleton),
  allowed_domain text not null default 'claddingcreations.com.au',
  mode public.signup_allowlist_mode not null default 'flexible',
  updated_at timestamptz not null default timezone('utc'::text, now())
);

create table if not exists public.allowed_emails (
  email text primary key,
  is_active boolean not null default true,
  note text,
  created_at timestamptz not null default timezone('utc'::text, now()),
  updated_at timestamptz not null default timezone('utc'::text, now()),
  constraint allowed_emails_email_format check (position('@' in email) > 1)
);

create or replace function public.tg_set_timestamp()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = timezone('utc'::text, now());
  return new;
end;
$$;

create or replace function public.tg_normalize_allowed_email()
returns trigger
language plpgsql
as $$
begin
  new.email = lower(trim(new.email));
  return new;
end;
$$;

drop trigger if exists trg_signup_access_settings_timestamp on public.signup_access_settings;

create trigger trg_signup_access_settings_timestamp
before update on public.signup_access_settings
for each row
execute function public.tg_set_timestamp();

drop trigger if exists trg_allowed_emails_timestamp on public.allowed_emails;

create trigger trg_allowed_emails_timestamp
before update on public.allowed_emails
for each row
execute function public.tg_set_timestamp();

drop trigger if exists trg_allowed_emails_normalize on public.allowed_emails;

create trigger trg_allowed_emails_normalize
before insert or update on public.allowed_emails
for each row
execute function public.tg_normalize_allowed_email();

insert into public.signup_access_settings (singleton, allowed_domain, mode)
values (true, 'claddingcreations.com.au', 'flexible')
on conflict (singleton) do nothing;

alter table public.signup_access_settings enable row level security;

alter table public.allowed_emails enable row level security;

drop policy if exists "supabase_auth_admin_can_read_signup_access_settings"
  on public.signup_access_settings;

create policy "supabase_auth_admin_can_read_signup_access_settings"
  on public.signup_access_settings
  for select
  to supabase_auth_admin
  using (true);

drop policy if exists "supabase_auth_admin_can_read_allowed_emails"
  on public.allowed_emails;

create policy "supabase_auth_admin_can_read_allowed_emails"
  on public.allowed_emails
  for select
  to supabase_auth_admin
  using (true);

grant usage on schema public to supabase_auth_admin;

grant select on table public.signup_access_settings to supabase_auth_admin;

grant select on table public.allowed_emails to supabase_auth_admin;

create or replace function public.hook_validate_signup_allowlist(event jsonb)
returns jsonb
language plpgsql
as $$
declare
  signup_email text := lower(coalesce(trim(event->'user'->>'email'), ''));
  signup_domain text;
  cfg_domain text := 'claddingcreations.com.au';
  cfg_mode public.signup_allowlist_mode := 'flexible';
  is_domain_allowed boolean := false;
  is_email_allowlisted boolean := false;
begin
  if signup_email = '' or position('@' in signup_email) = 0 then
    return jsonb_build_object(
      'error', jsonb_build_object(
        'http_code', 400,
        'message', 'Invalid email in signup payload.'
      )
    );
  end if;

  signup_domain := split_part(signup_email, '@', 2);

  select lower(allowed_domain), mode
    into cfg_domain, cfg_mode
  from public.signup_access_settings
  where singleton = true;

  is_domain_allowed := signup_domain = cfg_domain;

  select exists (
    select 1
    from public.allowed_emails ae
    where ae.email = signup_email
      and ae.is_active = true
  ) into is_email_allowlisted;

  if (
    cfg_mode = 'strict'
    and is_domain_allowed
    and is_email_allowlisted
  ) or (
    cfg_mode = 'flexible'
    and (is_domain_allowed or is_email_allowlisted)
  ) then
    return '{}'::jsonb;
  end if;

  return jsonb_build_object(
    'error', jsonb_build_object(
      'http_code', 403,
      'message', case
        when cfg_mode = 'strict'
          then 'Signup denied. Email must be allowlisted and use @claddingcreations.com.au.'
        else 'Signup denied. Use @claddingcreations.com.au or an approved allowlisted email.'
      end
    )
  );
end;
$$;

grant execute
  on function public.hook_validate_signup_allowlist
  to supabase_auth_admin;

revoke execute
  on function public.hook_validate_signup_allowlist
  from authenticated, anon, public;
