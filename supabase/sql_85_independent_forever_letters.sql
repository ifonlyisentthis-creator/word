-- Afterword 85. Run once after 84. Safe to rerun.
-- Changes functions and triggers only. No existing letters or profiles are rewritten.
begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

do $$
begin
  if to_regprocedure('public.validate_vault_write()') is null or not exists (
    select 1 from pg_trigger where tgrelid='public.vault_entries'::regclass
      and tgname='aa_validate_vault_write' and tgenabled in ('O','A')
      and tgfoid=to_regprocedure('public.validate_vault_write()')
  ) then
    raise exception 'Apply Afterword 84 first';
  end if;
end $$;

-- Centralize the switch rule here. The RPC locks the profile before updating it,
-- as do inserts and delivery claims. A recurring delivery can finish in either mode.
create or replace function public.guard_inflight_checkin() returns trigger
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
begin
  if new.app_mode is distinct from old.app_mode and exists (
    select 1 from public.vault_entries
    where user_id=old.id and entry_mode='standard' and status in ('active','sending','sent')
  ) then
    raise exception 'Cannot switch mode while standard entries are active, sending or retained';
  end if;
  if auth.uid()=old.id and new.last_check_in is distinct from old.last_check_in
     and exists (select 1 from public.vault_entries where user_id=old.id
       and entry_mode='standard' and status='sending') then
    raise exception 'Delivery is already in progress';
  end if;
  return new;
end $$;
drop trigger if exists guard_inflight_checkin on public.profiles;
create trigger guard_inflight_checkin before update of last_check_in,app_mode on public.profiles
  for each row execute function public.guard_inflight_checkin();

create or replace function public.update_app_mode(p_mode text) returns public.profiles
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
declare
  result public.profiles;
  uid uuid := auth.uid();
  previous_flag text := coalesce(current_setting('afterword.allow_app_mode_change',true),'false');
begin
  if uid is null or p_mode is null or p_mode not in ('vault','scheduled') then
    raise exception 'Invalid mode or session';
  end if;
  select * into result from public.profiles where id=uid and deletion_requested_at is null for update;
  if not found then raise exception 'Mode switch unavailable'; end if;
  -- A retried request must never reset a running Guardian timer.
  if result.app_mode=p_mode then return result; end if;
  perform set_config('afterword.allow_app_mode_change','true',true);
  update public.profiles set app_mode=p_mode,status='active',protocol_executed_at=null,
    warning_sent_at=null,push_66_sent_at=null,push_33_sent_at=null,last_check_in=now()
    where id=uid returning * into strict result;
  perform set_config('afterword.allow_app_mode_change',previous_flag,true);
  if result.app_mode is distinct from p_mode then raise exception 'Mode switch unavailable'; end if;
  return result;
end $$;
revoke all on function public.update_app_mode(text) from public,anon;
grant execute on function public.update_app_mode(text) to authenticated;

-- A first Guardian entry starts a fresh timer even if annual letters already exist.
-- Neither an annual letter nor a Time Capsule starts or refreshes that timer.
create or replace function public.reset_timer_on_first_entry() returns trigger
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
begin
  if new.entry_mode='standard' and new.status='active' and new.scheduled_at is null then
    update public.profiles p set last_check_in=now(),warning_sent_at=null,
      push_66_sent_at=null,push_33_sent_at=null
    where p.id=new.user_id and p.status='active' and p.app_mode='vault'
      and not exists (select 1 from public.vault_entries v
        where v.user_id=new.user_id and v.entry_mode='standard'
          and v.id<>new.id and v.status in ('active','sending'));
  end if;
  return new;
end $$;
drop trigger if exists trg_reset_timer_on_first_entry on public.vault_entries;
create trigger trg_reset_timer_on_first_entry after insert on public.vault_entries
  for each row execute function public.reset_timer_on_first_entry();
revoke execute on function public.guard_inflight_checkin(), public.reset_timer_on_first_entry()
  from public,anon,authenticated;

-- A Forever Letter stores an anniversary, which can be in a previous year.
-- 84 still enforces its plan, required date, action and key-sharing rules.
drop trigger if exists vault_entries_guard_scheduled_at on public.vault_entries;
create trigger vault_entries_guard_scheduled_at before insert on public.vault_entries
  for each row when (new.entry_mode='standard') execute function public.guard_scheduled_at();
drop trigger if exists vault_entries_guard_schedule_edit on public.vault_entries;
create trigger vault_entries_guard_schedule_edit before update of scheduled_at on public.vault_entries
  for each row when (new.entry_mode='standard' and new.scheduled_at is distinct from old.scheduled_at)
  execute function public.guard_scheduled_at();

notify pgrst, 'reload schema';
commit;
select 'Afterword 85 applied' as migration;
