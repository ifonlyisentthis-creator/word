-- Afterword 86. Run after 85. Safe to replay. No existing data is rewritten.
begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

do $$
begin
  if not exists (
    select 1 from pg_trigger where tgrelid='public.vault_entries'::regclass
      and tgname='vault_entries_guard_schedule_edit' and tgenabled in ('O','A')
  ) then
    raise exception 'Apply Afterword 85 first';
  end if;
end $$;

-- Serialize with heartbeat_claim and update_app_mode on the same profile.
-- Only the two owner-checked RPCs below may invoke this helper.
create or replace function public.apply_guardian_timer(
  owner_id uuid, requested_days integer, adjusting boolean
) returns public.profiles
language plpgsql security invoker set search_path = pg_catalog, public, pg_temp as $$
declare
  p public.profiles;
  days integer;
begin
  if owner_id is null or owner_id is distinct from auth.uid() then
    raise exception 'Not authorized';
  end if;
  select * into p from public.profiles where id=owner_id for update;
  if not found or p.deletion_requested_at is not null or p.status is distinct from 'active'
     or p.app_mode is distinct from 'vault' then
    raise exception 'Guardian timer unavailable';
  end if;
  if exists (select 1 from public.vault_entries where user_id=owner_id
             and entry_mode='standard' and status='sending') then
    raise exception 'Delivery is already in progress';
  end if;

  -- First Guardian insert already starts the clock. A no-op returns that exact
  -- timestamp, even during the first minute after account creation.
  if not adjusting and (
    p.last_check_in > now() - interval '12 hours' or not exists (
      select 1 from public.vault_entries where user_id=owner_id
        and entry_mode='standard' and status='active' and scheduled_at is null
    )
  ) then return p; end if;

  days := coalesce(requested_days, p.timer_days, 30);
  days := case p.subscription_status
    when 'lifetime' then greatest(7,least(3650,days))
    when 'pro' then greatest(7,least(365,days))
    else 30 end;
  -- A genuine change starts a new cycle. Retrying it must not start another.
  if adjusting and (requested_days is null or days=p.timer_days) then return p; end if;

  update public.profiles set timer_days=days,last_check_in=now(),
    warning_sent_at=null,push_66_sent_at=null,push_33_sent_at=null
  where id=owner_id returning * into strict p;
  return p;
end $$;
revoke all on function public.apply_guardian_timer(uuid,integer,boolean)
  from public,anon,authenticated,service_role;

create or replace function public.update_check_in(user_id uuid, p_timer_days integer default null)
returns public.profiles language sql security definer
set search_path = pg_catalog, public, pg_temp as $$
  select public.apply_guardian_timer($1,$2,false)
$$;
create or replace function public.update_timer_days(p_timer_days integer)
returns public.profiles language sql security definer
set search_path = pg_catalog, public, pg_temp as $$
  select public.apply_guardian_timer(auth.uid(),$1,true)
$$;
revoke all on function public.update_check_in(uuid,integer),public.update_timer_days(integer)
  from public,anon;
grant execute on function public.update_check_in(uuid,integer),public.update_timer_days(integer)
  to authenticated;


-- Only the worker can persist these fields. A failed attempt retains its
-- anniversary. Replacing the content or changing the date cancels that retry.
alter table public.vault_entries
  add column if not exists recurring_pending_year integer,
  add column if not exists delivery_accepted boolean not null default false;
revoke insert(recurring_pending_year,delivery_accepted),update(recurring_pending_year,delivery_accepted)
  on public.vault_entries from public,anon,authenticated;
create index if not exists vault_accepted_pending on public.vault_entries(id)
  where delivery_accepted and status='sending';

create or replace function public.reset_annual_retry() returns trigger
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
begin
  if old.scheduled_at is distinct from new.scheduled_at
     or old.hmac_signature is distinct from new.hmac_signature then
    new.recurring_pending_year := null;
  end if;
  return new;
end $$;
drop trigger if exists reset_annual_retry on public.vault_entries;
create trigger reset_annual_retry before update of scheduled_at,hmac_signature on public.vault_entries
  for each row when (old.entry_mode='recurring') execute function public.reset_annual_retry();
revoke all on function public.reset_annual_retry() from public,anon,authenticated;

create or replace function public.heartbeat_claim(p_user uuid,p_entry uuid,p_version timestamptz,
    p_claim uuid,p_kind text,p_year integer) returns boolean
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
declare p public.profiles; v public.vault_entries; due_date date;
begin
  select * into p from public.profiles where id=p_user for update;
  if not found or p.deletion_requested_at is not null or p_claim is null then return false; end if;
  select * into v from public.vault_entries where id=p_entry and user_id=p.id
    and status='active' and updated_at=p_version for update;
  if not found then return false; end if;
  if p.subscription_status='free' and (v.data_type='audio' or v.entry_mode='recurring') then
    return false;
  end if;
  if p_kind='recurring' then
    if v.entry_mode<>'recurring' or v.scheduled_at is null or v.scheduled_at>now()
       or p.subscription_status not in ('pro','lifetime') or p.status not in ('active','inactive')
       or v.action_type<>'send' or v.is_zero_knowledge or coalesce(v.last_sent_year,0)>=p_year
       or p_year is null or p_year<extract(year from v.scheduled_at at time zone 'UTC')
       or p_year>extract(year from now() at time zone 'UTC')
       or (v.recurring_pending_year is not null and p_year<>v.recurring_pending_year)
       then return false; end if;
    due_date := (v.scheduled_at at time zone 'UTC')::date;
    due_date := (due_date + make_interval(years=>p_year-extract(year from due_date)::int))::date;
    -- Allow a missed first scan across New Year for up to a week. A recorded
    -- attempt stays retryable until acknowledged, regardless of the date.
    if p_year < extract(year from now() at time zone 'UTC') and v.recurring_pending_year is null
       and due_date + (v.scheduled_at at time zone 'UTC')::time < (now() at time zone 'UTC') - interval '7 days'
       then return false; end if;
    if due_date + (v.scheduled_at at time zone 'UTC')::time > (now() at time zone 'UTC') then return false; end if;
  elsif p_kind='scheduled' then
    if p.status<>'active' or p.app_mode<>'scheduled' or v.entry_mode<>'standard'
       or v.scheduled_at is null or v.scheduled_at>now() then return false; end if;
  elsif p_kind='vault' then
    if p.status<>'active' or p.app_mode<>'vault' or v.entry_mode<>'standard'
       or v.scheduled_at is not null or p.last_check_in is null or p.timer_days is null
       or p.timer_days<1 or p.last_check_in+p.timer_days*interval '24 hours'>now() then return false; end if;
  else return false; end if;
  perform set_config('request.jwt.claim.role','service_role',true);
  update public.vault_entries set status='sending', delivery_claim=p_claim,
    recurring_pending_year=case when p_kind='recurring' then p_year end
    where id=v.id and not delivery_accepted
    returning * into v;
  if not found or v.status is distinct from 'sending' or v.delivery_claim is distinct from p_claim then
    raise exception 'claim rejected by trigger';
  end if;
  return true;
end $$;

-- Commit every acknowledged item in the batch together. A failed write rolls
-- back the entire batch so the same idempotency key can be retried.
create or replace function public.heartbeat_complete(p_user uuid,p_ids uuid[],p_claim uuid,
    p_kind text,p_year integer) returns boolean
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
declare p public.profiles; changed integer; delivered boolean;
begin
  select * into strict p from public.profiles where id=p_user for update;
  if coalesce(cardinality(p_ids),0)=0 or p_claim is null then return false; end if;
  perform set_config('request.jwt.claim.role','service_role',true);
  if p_kind='destroy' then
    delete from public.vault_entries where id=any(p_ids) and user_id=p_user and status='sending'
      and delivery_claim=p_claim and action_type='destroy' and entry_mode='standard';
  elsif p_kind='recurring' then
    update public.vault_entries set status='active', last_sent_year=p_year,
      recurring_revision_delivered=true, delivery_claim=null,delivery_accepted=false,recurring_pending_year=null
      where id=any(p_ids) and user_id=p_user and status='sending' and delivery_claim=p_claim
      and entry_mode='recurring' and action_type='send' and recurring_pending_year=p_year;
  elsif p_kind in ('vault','scheduled') then
    update public.vault_entries set status='sent',sent_at=now(),delivery_claim=null,delivery_accepted=false,
      grace_until=case when p_kind='scheduled' then now()+interval '720 hours' else null end
      where id=any(p_ids) and user_id=p_user and status='sending' and delivery_claim=p_claim
      and entry_mode='standard' and action_type='send';
  else return false; end if;
  get diagnostics changed = row_count;
  if changed<>cardinality(p_ids) or exists(select 1 from public.vault_entries where id=any(p_ids)
    and (delivery_claim is not null or case when p_kind='recurring'
      then status<>'active' or last_sent_year is distinct from p_year
      else status<>'sent' or sent_at is null or (p_kind='scheduled' and grace_until is null) end))
    then raise exception 'delivery state changed'; end if;
  if p.app_mode='vault' and p_kind in ('vault','destroy') and p.status='active'
    and not exists(select 1 from public.vault_entries where user_id=p.id
      and entry_mode='standard' and status in ('active','sending')) then
    select exists(select 1 from public.vault_entries where user_id=p.id and status='sent' and entry_mode='standard') into delivered;
    update public.profiles set had_vault_activity=true,
      status=case when delivered then 'inactive' else 'active' end, timer_days=30,
      protocol_executed_at=case when delivered then now() end,
      last_check_in=case when delivered then last_check_in else now() end,
      warning_sent_at=null,push_66_sent_at=null,push_33_sent_at=null,last_entry_at=null
      where id=p.id;
  else
    update public.profiles set had_vault_activity=true where id=p.id and not had_vault_activity;
  end if;
  return true;
end $$;
revoke all on function public.heartbeat_claim(uuid,uuid,timestamptz,uuid,text,integer),
  public.heartbeat_complete(uuid,uuid[],uuid,text,integer) from public,anon,authenticated;
grant execute on function public.heartbeat_claim(uuid,uuid,timestamptz,uuid,text,integer),
  public.heartbeat_complete(uuid,uuid[],uuid,text,integer) to service_role;

notify pgrst, 'reload schema';
commit;
select 'Afterword 86 applied' as migration;
