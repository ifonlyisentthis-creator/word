-- Apply after the mode/recurrence schema (#67 to #83), security (#59) and admin (#61 to #65).
-- Pause the old worker first. See doc/release_checklist.md.
begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

-- Refuse to deploy over a live delivery claim or a public audio bucket.
do $$
begin
  if exists(select 1 from public.vault_entries where status='sending') then
    raise exception 'Pause delivery and reconcile outstanding claims first';
  end if;
  if exists(select 1 from storage.buckets where id='vault-audio' and public) then
    raise exception 'The audio bucket must be private';
  end if;
end $$;

-- The legacy grants revoked two roles but left inherited PUBLIC execution.
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as signature, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f' and
      (p.proname in ('edge_set_subscription_status','set_subscription_status',
        'cleanup_sent_entries','update_check_in','update_timer_days','update_app_mode',
        'update_sender_name','update_preferences','delete_my_account','sync_my_subscription_status')
       or p.proname like 'admin\_%')
  loop
    execute format('alter function %s set search_path = pg_catalog, public, pg_temp', f.signature);
    execute format('revoke execute on function %s from public, anon, authenticated', f.signature);
    if f.proname='sync_my_subscription_status' then
      continue;
    elsif f.proname in ('edge_set_subscription_status','set_subscription_status','cleanup_sent_entries') then
      execute format('grant execute on function %s to service_role', f.signature);
    else
      execute format('grant execute on function %s to authenticated', f.signature);
    end if;
  end loop;
end $$;

-- Trigger functions are called by PostgreSQL, never by app clients.
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as signature, p.prorettype='trigger'::regtype as is_trigger
    from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.prokind='f' and p.proname in (
      'set_updated_at','is_service_role','guard_subscription_status','bump_last_entry_at',
      'guard_timer_days','guard_scheduled_at','guard_app_mode','guard_insert_server_columns',
      'enforce_audio_time_bank','enforce_entry_rate_limit','guard_preferences_on_downgrade',
      'mark_vault_activity','reset_timer_on_first_entry','handle_new_user','check_banned_email',
      'is_admin','guard_entry_mode')
  loop
    execute format('alter function %s set search_path = pg_catalog, public, pg_temp', f.signature);
    if f.is_trigger then
      execute format('revoke execute on function %s from public,anon,authenticated', f.signature);
    end if;
  end loop;
end $$;

revoke all on public.admin_users, public.heartbeat_runs, public.banned_emails from public, anon, authenticated;
revoke all on public.profiles, public.push_devices, public.vault_entry_tombstones from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.profiles, public.vault_entry_tombstones from authenticated;
revoke truncate, references, trigger on public.vault_entries, public.push_devices from authenticated;
grant select, insert, update, delete on public.vault_entry_tombstones to service_role;
grant select, insert, delete on public.heartbeat_runs to service_role;
grant select, update on public.profiles to service_role;
grant select, update, delete on public.vault_entries to service_role;
grant select, delete on public.push_devices to service_role;
grant insert (id,email,sender_name), update (hmac_key_encrypted,key_backup_encrypted)
  on public.profiles to authenticated;
drop policy if exists profiles_insert_own on public.profiles;
create policy profiles_insert_own on public.profiles for insert to authenticated
  with check (id = (select auth.uid()) and email = (select auth.jwt()->>'email')
    and subscription_status = 'free' and status = 'active');

alter table public.profiles add column if not exists rc_checked_at timestamptz,
  add column if not exists rc_pending boolean not null default false,
  add column if not exists deletion_requested_at timestamptz;
create index if not exists profiles_pending_deletion on public.profiles(deletion_requested_at)
  where deletion_requested_at is not null;

create or replace function public.edge_set_subscription_status(target_user_id uuid,new_status text)
returns void language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
declare prior_role text := coalesce(current_setting('request.jwt.claim.role',true),'');
begin
  if new_status is null or new_status not in ('free','pro','lifetime') then
    raise exception 'invalid status';
  end if;
  perform set_config('request.jwt.claim.role','service_role',true);
  update public.profiles set subscription_status=new_status,rc_pending=false,rc_checked_at=now(),
    downgrade_email_pending=case when new_status='free' then downgrade_email_pending else false end
    where id=target_user_id;
  if not found then raise exception 'profile not found'; end if;
  perform set_config('request.jwt.claim.role',prior_role,true);
end $$;
revoke all on function public.edge_set_subscription_status(uuid,text) from public,anon,authenticated;
grant execute on function public.edge_set_subscription_status(uuid,text) to service_role;

alter table public.vault_entries add column if not exists delivery_claim uuid,
  add column if not exists signing_key_encrypted text,
  add column if not exists recurring_revision_delivered boolean;
create index if not exists profiles_by_status_id on public.profiles(status,id);
create index if not exists profiles_rc_queue on public.profiles(rc_pending desc,rc_checked_at nulls first,id)
  where rc_pending or subscription_status in ('pro','lifetime');
create index if not exists vault_entries_stale on public.vault_entries(updated_at) where status='sending';
create index if not exists vault_entries_active_user_id on public.vault_entries(user_id,id) where status='active';
create index if not exists profiles_expired_grace on public.profiles(protocol_executed_at,id) where status='inactive';

-- Older deployments used an additional permissive INSERT policy. Remove it.
drop policy if exists entries_insert_recurring on public.vault_entries;
drop policy if exists entries_select_sent_anon on public.vault_entries;
revoke all on public.vault_entries from public, anon;
drop policy if exists entries_update_own on public.vault_entries;
create policy entries_update_own on public.vault_entries for update to authenticated
  using (auth.uid()=user_id and status='active')
  with check (auth.uid()=user_id and status='active');
drop policy if exists entries_delete_own on public.vault_entries;
create policy entries_delete_own on public.vault_entries for delete to authenticated
  using (auth.uid()=user_id and status <> 'sending');
revoke insert,update on public.vault_entries from authenticated;
grant insert (id,user_id,status,entry_mode,title,action_type,data_type,payload_encrypted,
  recipient_email_encrypted,data_key_encrypted,hmac_signature,audio_file_path,
  audio_duration_seconds,is_zero_knowledge,scheduled_at,grace_until),
  update (title,action_type,data_type,payload_encrypted,recipient_email_encrypted,
  data_key_encrypted,hmac_signature,audio_file_path,audio_duration_seconds,
  is_zero_knowledge,scheduled_at,grace_until,updated_at) on public.vault_entries to authenticated;

-- Service requests can carry the role in request.jwt.claims instead of a legacy setting.
create or replace function public.guard_entry_mode() returns trigger
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
begin
  if current_user = 'service_role' or auth.role()='service_role' then return new; end if;
  if new.entry_mode is distinct from old.entry_mode then raise exception 'immutable entry mode'; end if;
  new.status := old.status;
  new.sent_at := old.sent_at;
  new.last_sent_year := old.last_sent_year;
  new.delivery_claim := old.delivery_claim;
  new.grace_until := old.grace_until;
  return new;
end $$;

-- Lock the profile before checking limits, including concurrent inserts and edits.
create or replace function public.validate_vault_write() returns trigger
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
declare
  p public.profiles;
  paid boolean;
  max_entries integer;
  max_audio integer;
  used_count integer;
  used_seconds bigint;
begin
  if auth.role()='service_role' then return new; end if;
  if tg_op='UPDATE' and pg_trigger_depth()>1 and old.signing_key_encrypted is null
     and new.signing_key_encrypted is not null and
     (to_jsonb(new)-'signing_key_encrypted')=(to_jsonb(old)-'signing_key_encrypted') then
    return new;
  end if;
  if auth.uid() is null or new.user_id is distinct from auth.uid() then raise exception 'invalid owner'; end if;
  select * into strict p from public.profiles where id=new.user_id for update;
  if p.deletion_requested_at is not null then raise exception 'Account deletion in progress'; end if;
  paid := p.subscription_status in ('pro','lifetime');
  max_entries := case p.subscription_status when 'lifetime' then 30 when 'pro' then 20 else 3 end;
  max_audio := case p.subscription_status when 'lifetime' then 600 when 'pro' then 60 else 0 end;
  if new.status is distinct from 'active' or (p.status <> 'active' and new.entry_mode <> 'recurring')
    or (not paid and (new.data_type='audio' or new.action_type='destroy' or new.entry_mode='recurring'))
    or (new.entry_mode='recurring' and (new.is_zero_knowledge or new.action_type<>'send' or new.scheduled_at is null))
    or (new.entry_mode='standard' and ((p.app_mode='scheduled') <> (new.scheduled_at is not null)))
    then raise exception 'invalid entry for mode or tier'; end if;
  select count(*),coalesce(sum(audio_duration_seconds) filter(where data_type='audio'),0)
    into used_count,used_seconds from public.vault_entries
    where user_id=p.id and id<>new.id and status in ('active','sending','sent');
  if tg_op='INSERT' and used_count >= max_entries then raise exception 'vault limit reached'; end if;
  if new.data_type='audio' then
    if exists(select 1 from public.audio_cleanup a where a.path=new.audio_file_path)
       then raise exception 'Retired audio path'; end if;
    if coalesce(new.audio_duration_seconds,0)<=0 or used_seconds+new.audio_duration_seconds>max_audio
       or new.audio_file_path is null or new.audio_file_path !~
         ('^'||p.id::text||'/'||new.id::text||'(_[0-9a-f]{32})?\.enc$')
       then raise exception 'invalid audio path or duration'; end if;
  elsif new.audio_file_path is not null then raise exception 'invalid text entry'; end if;
  if tg_op='UPDATE' and old.hmac_signature like 'v2:%' and
    (new.hmac_signature is null or new.hmac_signature not like 'v2:%') then
    raise exception 'Please update Afterword before editing this entry';
  end if;
  if tg_op='INSERT' or new.hmac_signature is distinct from old.hmac_signature then
    new.recurring_revision_delivered := false;
    -- Keep the signing key for each revision across device changes. Never
    -- reassign an old signature to a new key during a heartbeat update.
    if new.hmac_signature like 'v2:%' then
      if new.signing_key_encrypted is null or new.signing_key_encrypted is distinct from p.hmac_key_encrypted then
        raise exception 'Signing key changed during save. Please retry.';
      end if;
    else
      new.signing_key_encrypted := p.hmac_key_encrypted;
    end if;
  elsif new.signing_key_encrypted is distinct from old.signing_key_encrypted then
    raise exception 'Signing key requires a new signature';
  end if;
  return new;
end $$;
drop trigger if exists aa_validate_vault_write on public.vault_entries;
create trigger aa_validate_vault_write before insert or update on public.vault_entries
  for each row execute function public.validate_vault_write();

-- Preserve pre-migration entries before the first device key change.
create or replace function public.snapshot_legacy_signing_keys() returns trigger
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
begin
  update public.vault_entries set signing_key_encrypted=old.hmac_key_encrypted
    where user_id=old.id and status='active' and signing_key_encrypted is null;
  return new;
end $$;
drop trigger if exists snapshot_legacy_signing_keys on public.profiles;
create trigger snapshot_legacy_signing_keys before update of hmac_key_encrypted on public.profiles
  for each row when (old.hmac_key_encrypted is not null and
    new.hmac_key_encrypted is distinct from old.hmac_key_encrypted)
  execute function public.snapshot_legacy_signing_keys();

-- Capturing the old signing key is not a content edit. Keep the original
-- optimistic version so the first edit of an old message can still succeed.
create or replace function public.set_entry_version() returns trigger
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
begin
  if pg_trigger_depth()>1 and old.signing_key_encrypted is null and new.signing_key_encrypted is not null
     and (to_jsonb(new)-'signing_key_encrypted')=(to_jsonb(old)-'signing_key_encrypted') then
    return new;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists vault_entries_set_updated_at on public.vault_entries;
create trigger vault_entries_set_updated_at before update on public.vault_entries
  for each row execute function public.set_entry_version();

-- Only the worker can claim an unchanged, due revision. The profile lock
-- serializes this decision with a concurrent check-in, renewal or mode change.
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
       or p_year is distinct from extract(year from now() at time zone 'UTC')::int then return false; end if;
    due_date := (v.scheduled_at at time zone 'UTC')::date;
    due_date := (due_date + make_interval(years=>p_year-extract(year from due_date)::int))::date;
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
  update public.vault_entries set status='sending', delivery_claim=p_claim where id=v.id
    returning * into v;
  if v.status is distinct from 'sending' or v.delivery_claim is distinct from p_claim then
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
    update public.vault_entries set status='active', last_sent_year=p_year, recurring_revision_delivered=true, delivery_claim=null
      where id=any(p_ids) and user_id=p_user and status='sending' and delivery_claim=p_claim
      and entry_mode='recurring' and action_type='send';
  elsif p_kind in ('vault','scheduled') then
    update public.vault_entries set status='sent', sent_at=now(), delivery_claim=null,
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
    select exists(select 1 from public.vault_entries where user_id=p.id and status='sent') into delivered;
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

-- Both viewer RPCs and Storage use the same access window. A sending lock
-- is not evidence of delivery. Forever Letters become available on first send.
create or replace function public.viewer_can_read(v public.vault_entries)
returns boolean language sql stable set search_path = pg_catalog, public, pg_temp as $$
  select v.action_type='send' and (
    (v.entry_mode='recurring' and v.status='active' and v.last_sent_year is not null and v.recurring_revision_delivered is not false)
    or (v.status='sent' and v.sent_at is not null and
      least(coalesce(v.grace_until,v.sent_at+interval '720 hours'),
            v.sent_at+interval '720 hours') > now()))
$$;
revoke all on function public.viewer_can_read(public.vault_entries) from public,anon,authenticated;

create or replace function public.viewer_entry_status(entry_id uuid)
returns json language sql stable security definer set search_path = pg_catalog, public, pg_temp as $$
  select coalesce((select case
    when public.viewer_can_read(v) then json_build_object('state','available','sender_name',p.sender_name)
    when v.status='sent' then json_build_object('state','expired')
    else json_build_object('state','unavailable') end
    from public.vault_entries v join public.profiles p on p.id=v.user_id where v.id=entry_id),
    (select json_build_object('state','expired') from public.vault_entry_tombstones t
      where t.vault_entry_id=entry_id limit 1))
$$;
create or replace function public.viewer_get_entry(entry_id uuid)
returns json language sql stable security definer set search_path = pg_catalog, public, pg_temp as $$
  select json_build_object('id',v.id,'title',v.title,'data_type',v.data_type,
    'payload_encrypted',v.payload_encrypted,'audio_file_path',v.audio_file_path,
    'audio_duration_seconds',v.audio_duration_seconds,'status',v.status,'entry_mode',v.entry_mode)
  from public.vault_entries v where v.id=entry_id and public.viewer_can_read(v)
$$;
create or replace function public.is_sent_audio_path(file_path text)
returns boolean language sql stable security definer set search_path = pg_catalog, public, pg_temp as $$
  select exists(select 1 from public.vault_entries v where v.audio_file_path=file_path
    and v.data_type='audio' and file_path like v.user_id::text||'/%' and public.viewer_can_read(v))
$$;
revoke all on function public.viewer_entry_status(uuid),public.viewer_get_entry(uuid),
  public.is_sent_audio_path(text) from public;
grant execute on function public.viewer_entry_status(uuid),public.viewer_get_entry(uuid),
  public.is_sent_audio_path(text) to anon,authenticated;

-- Never delete a storage object by an arbitrary client-provided path.
-- Queue removals in the transaction that removes or replaces the reference.
create table if not exists public.audio_cleanup (
  path text primary key, queued_at timestamptz not null default now()
);
alter table public.audio_cleanup enable row level security;
revoke all on public.audio_cleanup from public,anon,authenticated;
grant select,delete,update on public.audio_cleanup to service_role;
create or replace function public.queue_deleted_audio() returns trigger
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
begin
  if old.audio_file_path ~ ('^'||old.user_id::text||'/'||old.id::text||'(_[0-9a-f]{32})?\.enc$')
    and (tg_op='DELETE' or new.audio_file_path is distinct from old.audio_file_path) then
    insert into public.audio_cleanup(path) values(old.audio_file_path) on conflict do nothing;
  end if;
  return null;
end $$;
drop trigger if exists queue_deleted_audio on public.vault_entries;
create trigger queue_deleted_audio after delete or update of audio_file_path on public.vault_entries
  for each row execute function public.queue_deleted_audio();

-- Check references inside PostgreSQL, even on projects with small API row limits.
create index if not exists audio_cleanup_by_time on public.audio_cleanup(queued_at,path);
create index if not exists vault_audio_reference on public.vault_entries(audio_file_path)
  where audio_file_path is not null;
create or replace function public.heartbeat_audio_candidates() returns table(path text)
language sql stable set search_path = pg_catalog,public,pg_temp as $$
  select a.path from public.audio_cleanup a
    where not exists(select 1 from public.vault_entries v where v.audio_file_path=a.path)
      and a.path ~ '^[0-9a-f-]{36}/[a-zA-Z0-9_-]+\.enc$'
    order by a.queued_at,a.path limit 75
$$;
revoke all on function public.heartbeat_audio_candidates() from public,anon,authenticated;
grant execute on function public.heartbeat_audio_candidates() to service_role;

-- Auth deletion can be blocked by Storage ownership. Remove vault data and
-- commit a durable request before deleting any objects through the Storage API.
-- Include abandoned uploads. Never mutate Storage's internal tables.
create or replace function public.erase_vault_account(uid uuid) returns void
language plpgsql security definer set search_path = pg_catalog,public,pg_temp as $$
begin
  if uid is null then raise exception 'authentication required'; end if;
  perform 1 from public.profiles where id=uid for update;
  if not found then raise exception 'missing profile'; end if;
  if exists(select 1 from public.vault_entries where user_id=uid and status='sending') then
    raise exception 'Delivery in progress. Try again after it completes.';
  end if;
  delete from public.vault_entries where user_id=uid;
  delete from public.push_devices where user_id=uid;
  delete from public.admin_users where user_id=uid;
  delete from public.vault_entry_tombstones where user_id=uid;
  if exists(select 1 from storage.objects where bucket_id='vault-audio' and name like uid::text||'/%') then
    update public.profiles set deletion_requested_at=coalesce(deletion_requested_at,now()),
      hmac_key_encrypted=null,key_backup_encrypted=null where id=uid;
    insert into public.audio_cleanup(path)
      select name from storage.objects where bucket_id='vault-audio'
        and name ~ ('^'||uid::text||'/[a-zA-Z0-9_-]+\.enc$') on conflict do nothing;
    return;
  end if;
  delete from auth.users where id=uid;
  if not found then raise exception 'missing account'; end if;
end $$;
revoke all on function public.erase_vault_account(uuid) from public,anon,authenticated;

create or replace function public.delete_my_account() returns void
language sql security definer set search_path = pg_catalog,public,pg_temp as $$
  select public.erase_vault_account(auth.uid())
$$;
create or replace function public.admin_delete_user(p_user_id uuid) returns void
language plpgsql security definer set search_path = pg_catalog,public,pg_temp as $$
begin
  if public.is_admin() is not true or p_user_id=auth.uid() then raise exception 'not authorized'; end if;
  perform public.erase_vault_account(p_user_id);
end $$;
create or replace function public.admin_ban_user(p_user_id uuid) returns void
language plpgsql security definer set search_path = pg_catalog,public,pg_temp as $$
declare address text;
begin
  if public.is_admin() is not true or p_user_id=auth.uid() then raise exception 'not authorized'; end if;
  select email into strict address from auth.users where id=p_user_id;
  insert into public.banned_emails(email,banned_by) values(address,auth.uid()) on conflict(email) do nothing;
  perform public.erase_vault_account(p_user_id);
end $$;
revoke all on function public.admin_delete_user(uuid),public.admin_ban_user(uuid) from public,anon;
grant execute on function public.admin_delete_user(uuid),public.admin_ban_user(uuid) to authenticated;
revoke all on function public.delete_my_account() from public,anon;
grant execute on function public.delete_my_account() to authenticated;

create or replace function public.heartbeat_finalize_accounts() returns integer
language plpgsql security definer set search_path = pg_catalog,public,pg_temp as $$
declare candidate uuid; removed integer := 0;
begin
  for candidate in select id from public.profiles where deletion_requested_at is not null
    order by deletion_requested_at limit 100 for update skip locked
  loop
    if exists(select 1 from storage.objects where bucket_id='vault-audio' and name like candidate::text||'/%') then
      insert into public.audio_cleanup(path)
        select name from storage.objects where bucket_id='vault-audio'
          and name ~ ('^'||candidate::text||'/[a-zA-Z0-9_-]+\.enc$') on conflict do nothing;
    elsif not exists(select 1 from public.vault_entries where user_id=candidate) then
      begin
        delete from auth.users where id=candidate;
        if found then removed := removed+1; end if;
      exception when foreign_key_violation then
        raise warning 'Account cleanup waiting on related records';
      end;
    end if;
  end loop;
  return removed;
end $$;
revoke all on function public.heartbeat_finalize_accounts() from public,anon,authenticated;
grant execute on function public.heartbeat_finalize_accounts() to service_role;

-- Restrict new uploads to immutable vault audio paths. Other buckets retain
-- their existing policies. Enforce this even if an older policy still exists.
drop policy if exists afterword_audio_insert on storage.objects;
create policy afterword_audio_insert on storage.objects as restrictive for insert to authenticated
  with check (bucket_id<>'vault-audio' or (
    name ~ ('^'||auth.uid()::text||'/[0-9a-f-]{36}(_[0-9a-f]{32})?\.enc$')
    and exists(select 1 from public.profiles where id=auth.uid()
      and deletion_requested_at is null and subscription_status in ('pro','lifetime'))));
drop policy if exists afterword_audio_immutable on storage.objects;
create policy afterword_audio_immutable on storage.objects as restrictive for update to authenticated
  using (bucket_id<>'vault-audio') with check (bucket_id<>'vault-audio');

-- Recheck eligibility and lock auth + profile before deleting an abandoned account.
-- Exclude paid users, admins, users who came back, and accounts with backups.
create or replace function public.heartbeat_cleanup_bots() returns integer
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
declare candidate uuid; removed integer := 0;
begin
  for candidate in select p.id from public.profiles p join auth.users u on p.id=u.id
    where p.status='active' and p.subscription_status='free' and p.had_vault_activity=false
      and p.created_at < now()-interval '90 days' and p.last_check_in=p.created_at
      and p.key_backup_encrypted is null and p.hmac_key_encrypted is null
      and p.deletion_requested_at is null
      and not exists(select 1 from storage.objects o where o.bucket_id='vault-audio'
          and o.name like p.id::text||'/%')
      and p.selected_theme is null and p.selected_soul_fire is null
      and coalesce(u.last_sign_in_at,u.created_at)<now()-interval '90 days'
      and not exists(select 1 from public.admin_users a where a.user_id=p.id)
      and not exists(select 1 from public.vault_entries v where v.user_id=p.id)
      and not exists(select 1 from public.vault_entry_tombstones t where t.user_id=p.id)
      and not exists(select 1 from public.push_devices d where d.user_id=p.id)
      order by p.created_at,p.id limit 100 for update of u,p skip locked
  loop
    if not exists(select 1 from public.vault_entries where user_id=candidate)
       and not exists(select 1 from public.vault_entry_tombstones where user_id=candidate) then
      delete from auth.users where id=candidate;
      if found then removed := removed+1; end if;
    end if;
  end loop;
  return removed;
end $$;
revoke all on function public.heartbeat_cleanup_bots() from public,anon,authenticated;
grant execute on function public.heartbeat_cleanup_bots() to service_role;

-- Recheck the current subscription at the point of deletion. Do not remove
-- entries under a live delivery claim, or reset a timer after a new check-in.
create or replace function public.heartbeat_downgrade(p_user uuid,p_version timestamptz,
  p_notify boolean) returns boolean
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id=p_user and status='active'
    and subscription_status='free' and deletion_requested_at is null and updated_at=p_version for update;
  if not found or exists(select 1 from public.vault_entries where user_id=p_user and status='sending')
    then return false; end if;
  perform set_config('request.jwt.claim.role','service_role',true);
  if (p.rc_checked_at is null or p.rc_checked_at < now()-interval '24 hours')
    and exists(select 1 from public.vault_entries where user_id=p_user and status='active'
               and (data_type='audio' or entry_mode='recurring')) then
    update public.profiles set rc_pending=true where id=p_user and not rc_pending;
    return false;
  end if;
  delete from public.vault_entries where user_id=p_user and status='active'
    and (data_type='audio' or entry_mode='recurring');
  update public.vault_entries set scheduled_at=now()+interval '720 hours',grace_until=now()+interval '1440 hours'
    where user_id=p_user and status='active' and scheduled_at>now()+interval '720 hours';
  update public.profiles set timer_days=30,last_check_in=now(),warning_sent_at=null,
    push_66_sent_at=null,push_33_sent_at=null,selected_theme=null,selected_soul_fire=null,
    downgrade_email_pending=p_notify or coalesce(downgrade_email_pending,false)
    where id=p_user;
  return true;
end $$;
revoke all on function public.heartbeat_downgrade(uuid,timestamptz,boolean) from public,anon,authenticated;
grant execute on function public.heartbeat_downgrade(uuid,timestamptz,boolean) to service_role;

create or replace function public.heartbeat_record_plan(p_user uuid,p_version timestamptz,p_status text)
returns boolean language plpgsql set search_path = pg_catalog, public, pg_temp as $$
begin
  if p_status is null or p_status not in ('free','pro','lifetime') then raise exception 'invalid status'; end if;
  perform set_config('request.jwt.claim.role','service_role',true);
  update public.profiles set subscription_status=p_status,rc_checked_at=now(),rc_pending=false,
    downgrade_email_pending=case when p_status='free' then downgrade_email_pending else false end
    where id=p_user and updated_at=p_version;
  return found;
end $$;
revoke all on function public.heartbeat_record_plan(uuid,timestamptz,text) from public,anon,authenticated;
grant execute on function public.heartbeat_record_plan(uuid,timestamptz,text) to service_role;

-- Restrict policy checks to edits of their inputs. Updating a claim must
-- work even when the scheduled date is old or a subscription has expired.
drop trigger if exists vault_entries_guard_scheduled_at on public.vault_entries;
drop trigger if exists vault_entries_guard_schedule_edit on public.vault_entries;
create trigger vault_entries_guard_scheduled_at before insert
  on public.vault_entries for each row execute function public.guard_scheduled_at();
create trigger vault_entries_guard_schedule_edit before update of scheduled_at
  on public.vault_entries for each row when (new.scheduled_at is distinct from old.scheduled_at)
  execute function public.guard_scheduled_at();
drop trigger if exists vault_entries_audio_bank on public.vault_entries;
drop trigger if exists vault_entries_audio_time_bank on public.vault_entries;
-- validate_vault_write enforces both tiers under the profile lock.

-- Both the security migration and the mode migration defined this RPC.
-- Lock before checking the count and satisfy the existing mode guard.
create or replace function public.update_app_mode(p_mode text) returns public.profiles
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
declare result public.profiles;
begin
  if auth.uid() is null or p_mode is null or p_mode not in ('vault','scheduled') then
    raise exception 'Invalid mode or session';
  end if;
  perform 1 from public.profiles where id=auth.uid() and deletion_requested_at is null for update;
  if not found or exists(select 1 from public.vault_entries where user_id=auth.uid()
      and status in ('active','sending','sent')) then
    raise exception 'Mode switch unavailable';
  end if;
  perform set_config('afterword.allow_app_mode_change','true',true);
  update public.profiles set app_mode=p_mode,status='active',protocol_executed_at=null,
    warning_sent_at=null,push_66_sent_at=null,push_33_sent_at=null,last_check_in=now()
    where id=auth.uid() returning * into strict result;
  perform set_config('afterword.allow_app_mode_change','false',true);
  return result;
end $$;
revoke all on function public.update_app_mode(text) from public,anon;
grant execute on function public.update_app_mode(text) to authenticated;

-- A check-in either wins the profile lock before the claim, or receives a
-- visible conflict. Never report a successful reset during a live delivery.
create or replace function public.guard_inflight_checkin() returns trigger
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
begin
  if new.app_mode is distinct from old.app_mode and exists(
    select 1 from public.vault_entries where user_id=old.id and status in ('active','sending','sent')
  ) then raise exception 'Cannot change mode while entries exist'; end if;
  if auth.uid()=old.id and new.last_check_in is distinct from old.last_check_in
     and exists(select 1 from public.vault_entries where user_id=old.id
        and entry_mode='standard' and status='sending') then
    raise exception 'Delivery is already in progress';
  end if;
  return new;
end $$;
drop trigger if exists guard_inflight_checkin on public.profiles;
create trigger guard_inflight_checkin before update of last_check_in,app_mode on public.profiles
  for each row execute function public.guard_inflight_checkin();

-- Do not allow a stale device to overwrite another device's revision key.
-- Existing clients still use the matching profile key at write time.
grant insert(signing_key_encrypted),update(signing_key_encrypted) on public.vault_entries to authenticated;

-- Tombstone and removal are atomic, including the audio cleanup trigger.
create or replace function public.heartbeat_cleanup_sent() returns integer
language plpgsql set search_path = pg_catalog, public, pg_temp as $$
declare removed integer;
begin
  with expired as (
    select v.id,v.user_id,p.sender_name,v.sent_at,v.scheduled_at
    from public.vault_entries v join public.profiles p on p.id=v.user_id
    where v.status='sent' and v.entry_mode='standard'
      and v.sent_at <= now()-interval '720 hours'
    order by v.sent_at,v.id limit 500 for update of v skip locked
  ), saved as (
    insert into public.vault_entry_tombstones(vault_entry_id,user_id,sender_name,sent_at,scheduled_at,expired_at)
    select id,user_id,coalesce(sender_name,'Afterword'),sent_at,scheduled_at,now() from expired
    on conflict(vault_entry_id) do update set expired_at=excluded.expired_at
      where vault_entry_tombstones.user_id=excluded.user_id
    returning vault_entry_id,user_id
  )
  delete from public.vault_entries v using saved s
    where v.id=s.vault_entry_id and v.user_id=s.user_id and v.status='sent';
  get diagnostics removed = row_count;

  -- Inconsistent profiles with pending messages need investigation.
  -- Never backdate their check-in to force an immediate release.
  update public.profiles p set status='active',last_check_in=now(),timer_days=30,
    protocol_executed_at=null,warning_sent_at=null,push_66_sent_at=null,
    push_33_sent_at=null,last_entry_at=null
    where p.status='inactive' and p.protocol_executed_at<=now()-interval '720 hours'
    and not exists(select 1 from public.vault_entries v where v.user_id=p.id and v.entry_mode='standard');
  return removed;
end $$;
revoke all on function public.heartbeat_cleanup_sent() from public,anon,authenticated;
grant execute on function public.heartbeat_cleanup_sent() to service_role;

-- Existing pg_cron jobs call this legacy name. Use the same bounded cleanup
-- as the worker so history is retained and only the Storage API removes files.
create or replace function public.cleanup_sent_entries() returns void
language plpgsql security invoker set search_path = pg_catalog, public, pg_temp as $$
begin
  perform public.heartbeat_cleanup_sent();
end $$;
revoke all on function public.cleanup_sent_entries() from public,anon,authenticated;
grant execute on function public.cleanup_sent_entries() to service_role;

revoke execute on function public.validate_vault_write(),public.snapshot_legacy_signing_keys(),
  public.set_entry_version(),public.queue_deleted_audio(),public.guard_inflight_checkin(),
  public.guard_entry_mode() from public,anon,authenticated;

-- The editor should only report this marker if all prerequisite changes worked.
do $$
begin
  if has_function_privilege('anon','public.edge_set_subscription_status(uuid,text)','EXECUTE')
    or has_function_privilege('authenticated','public.cleanup_sent_entries()','EXECUTE')
    or has_function_privilege('authenticated','public.heartbeat_cleanup_bots()','EXECUTE')
    or has_function_privilege('authenticated','public.erase_vault_account(uuid)','EXECUTE')
    or has_table_privilege('anon','public.vault_entries','SELECT')
    or has_column_privilege('authenticated','public.profiles','subscription_status','UPDATE')
    or has_column_privilege('authenticated','public.vault_entries','status','UPDATE') then
    raise exception 'Unexpected inherited grants. Review existing policies before deploying.';
  end if;
end $$;
notify pgrst, 'reload schema';
commit;
select 'Afterword 84 applied' as migration;
