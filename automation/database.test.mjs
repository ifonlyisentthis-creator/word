import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import test from "node:test";

const read = name => readFileSync("supabase/" + name, "utf8");
const user = "00000000-0000-4000-8000-000000000001";
const item = "00000000-0000-4000-8000-000000000002";
const token = "00000000-0000-4000-8000-000000000003";
const loser = "00000000-0000-4000-8000-000000000004";

// Minimal pre-84 schema, real PostgreSQL functions, grants, RLS and triggers.
// This database exists only in memory and never connects to Supabase.
test("delivery migration, grants, check-in races, expiry, downgrades and cleanup", async t => {
  const db = new PGlite();
  t.after(() => db.close());
  const sql = statement => db.exec(statement);
  const value = async statement => (await db.query("select " + statement + " as result")).rows[0].result;
  await sql(`
    create role anon;
    create role authenticated;
    create role service_role bypassrls;
    create schema storage;
    create table storage.buckets(id text,public boolean);
    create table storage.objects(bucket_id text,name text);
    create schema auth;
    grant usage on schema auth to public;
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid',true),'')::uuid $$;
    create function auth.role() returns text language sql as $$ select current_setting('role')::text $$;
    create function auth.jwt() returns jsonb language sql as $$ select '{"email":"test@example.invalid"}'::jsonb $$;
    create table auth.users(id uuid primary key, email text, created_at timestamptz default now(), last_sign_in_at timestamptz);
    create table profiles(id uuid primary key references auth.users on delete cascade, email text, sender_name text,
      status text default 'active', app_mode text default 'vault', timer_days int default 30,
      subscription_status text default 'free', updated_at timestamptz default now(), created_at timestamptz default now(),
      last_check_in timestamptz default now(), last_entry_at timestamptz, protocol_executed_at timestamptz,
      warning_sent_at timestamptz, push_66_sent_at timestamptz, push_33_sent_at timestamptz,
      downgrade_email_pending boolean default false, had_vault_activity boolean default false,
      selected_theme text, selected_soul_fire text, hmac_key_encrypted text, key_backup_encrypted text);
    create table vault_entries(id uuid primary key, user_id uuid references auth.users on delete cascade,
      title text, status text default 'active', entry_mode text default 'standard', data_type text default 'text',
      action_type text default 'send', is_zero_knowledge boolean default false,
      payload_encrypted text, recipient_email_encrypted text, data_key_encrypted text, hmac_signature text,
      audio_file_path text, audio_duration_seconds int, scheduled_at timestamptz, grace_until timestamptz,
      last_sent_year int, sent_at timestamptz, updated_at timestamptz default now());
    create table vault_entry_tombstones(vault_entry_id uuid primary key,user_id uuid,sender_name text,
      sent_at timestamptz,expired_at timestamptz,scheduled_at timestamptz);
    create table admin_users(user_id uuid);
    create table push_devices(user_id uuid, updated_at timestamptz);
    create table heartbeat_runs(id int);
    create function cleanup_sent_entries() returns void language plpgsql security definer as $$
      begin raise exception 'legacy direct cleanup must be replaced'; end $$;
    create table banned_emails(email text primary key,banned_by uuid);
    create function is_admin() returns boolean language sql security definer as $$
      select exists(select 1 from admin_users where user_id=auth.uid())
    $$;
    alter table profiles enable row level security;
    alter table vault_entries enable row level security;
    create policy profiles_update_own on profiles for update using (id=auth.uid());
    create policy profiles_select_own on profiles for select using (id=auth.uid());
    create policy entries_select_own on vault_entries for select using (user_id=auth.uid());
    grant all on all tables in schema public to authenticated, service_role;
    create function edge_set_subscription_status(target_user_id uuid,new_status text) returns void language sql as $$ select $$;
    insert into auth.users(id) values ('${user}');
    insert into profiles(id,last_check_in,hmac_key_encrypted) values ('${user}',now()-interval '31 days','key');
  `);
  const base = read("comprehensive_update.sql");
  await sql(base.slice(base.indexOf("CREATE OR REPLACE FUNCTION public.guard_subscription_status()"),
                       base.indexOf("CREATE OR REPLACE FUNCTION public.enforce_entry_rate_limit()")));
  await sql(base.slice(base.indexOf("CREATE OR REPLACE FUNCTION public.set_updated_at()"),
                       base.indexOf("CREATE OR REPLACE FUNCTION public.guard_preferences_on_downgrade()")));
  await sql(read("sql_59_security_hardening.sql"));
  await sql(`create function legacy_bank_check() returns trigger language plpgsql as $$
    begin raise exception 'legacy audio validator was not retired'; end $$;
    create trigger vault_entries_audio_time_bank before insert or update on vault_entries
      for each row execute function legacy_bank_check();`);
  const migration = read("sql_84_delivery_safety.sql");
  await sql(migration);
  await sql(migration);
  await sql(read("v41_reset_timer_on_first_entry.sql"));
  const independentLetters = read("sql_85_independent_forever_letters.sql");
  await sql(independentLetters);
  await sql(independentLetters);
  const timerSafety = read("sql_86_timer_and_grace.sql");
  await sql(timerSafety);
  await sql(timerSafety);
  const login = () => sql(`set role authenticated; set test.uid='${user}'; set request.jwt.claim.role='authenticated';`);
  const service = () => sql("reset role; set test.uid=''; set role service_role; set request.jwt.claim.role='service_role';");
  await login();
  const checkIn = `update_check_in('${user}')`;
  const changeDays = "update_timer_days(45)";
  const timer = "(select last_check_in::text from profiles limit 1)";
  assert.equal(await value("has_function_privilege('anon','update_check_in(uuid,integer)','execute')"),false);
  assert.equal(await value("has_function_privilege('anon','update_timer_days(integer)','execute')"),false);
  await assert.rejects(value(`apply_guardian_timer('${user}',7,true)`),/permission denied/);
  await assert.rejects(value(`update_check_in('${item}')`),/Not authorized/);
  const emptyTimer = await value(timer);
  assert.equal(await value(`(${checkIn}).last_check_in::text`),emptyTimer);
  assert.equal(await value(`(${changeDays}).timer_days`),30);
  assert.equal(await value(timer),emptyTimer);
  assert.equal(await value("has_function_privilege('anon','update_app_mode(text)','execute')"),false);
  await assert.rejects(value("update_app_mode('recurring')"),/Invalid mode/);
  assert.equal(await value("has_function_privilege('anon','edge_set_subscription_status(uuid,text)','execute')"),false);
  assert.equal(await value("has_function_privilege('authenticated','heartbeat_cleanup_bots()','execute')"),false);
  await assert.rejects(value("cleanup_sent_entries()"));
  assert.equal(await value("has_function_privilege('anon','cleanup_sent_entries()','execute')"),false);
  assert.equal(await value("has_function_privilege('authenticated','erase_vault_account(uuid)','execute')"),false);
  await assert.rejects(value(`admin_ban_user('${item}')`));
  await assert.rejects(value(`admin_delete_user('${item}')`));
  await assert.rejects(sql("update profiles set subscription_status='lifetime'"));
  await assert.rejects(sql(`insert into vault_entries(id,user_id,entry_mode) values ('${item}','${user}','recurring')`));
  await sql(`insert into vault_entries(id,user_id,hmac_signature,signing_key_encrypted)
    values ('${item}','${user}','v2:example','key')`);
  const firstTimer = await value(timer);
  assert.equal(await value(`(${checkIn}).last_check_in::text`),firstTimer);
  // A transaction pins now() so even a one microsecond boundary is deterministic.
  await service();
  await sql("begin; update profiles set last_check_in=now()-interval '12 hours'+interval '1 microsecond',warning_sent_at=now()");
  await login();
  assert.equal(await value(`(${checkIn}).warning_sent_at is not null`),true);
  await service();
  await sql("update profiles set last_check_in=now()-interval '12 hours'");
  await login();
  assert.equal(await value(`(${checkIn}).last_check_in=now()`),true);
  assert.equal(await value("(select warning_sent_at is null from profiles)"),true);
  await sql("commit");
  await assert.rejects(value("update_app_mode('scheduled')"));
  await assert.rejects(sql("update vault_entries set status='sent'"));
  await assert.rejects(sql("update vault_entries set delivery_accepted=true"));
  await assert.rejects(sql("update vault_entries set recurring_pending_year=2024"));
  await assert.rejects(sql("update vault_entries set hmac_signature='legacy'"));
  await assert.rejects(sql("update vault_entries set action_type='destroy'"));
  await service();
  await sql("update vault_entries set signing_key_encrypted=null,hmac_signature='legacy'");
  await login();
  const oldVersion = await value("(select updated_at::text from vault_entries limit 1)");
  await sql("update profiles set hmac_key_encrypted='rotated'");
  assert.equal(await value("(select signing_key_encrypted from vault_entries limit 1)"),"key");
  await service();
  assert.equal(await value("(select updated_at::text from vault_entries limit 1)"),oldVersion);
  const claim = (kind, id=token, version="(select updated_at from vault_entries limit 1)") =>
    value(`heartbeat_claim('${user}','${item}',${version},'${id}','${kind}',extract(year from now())::int)`);
  const finish = (kind, id=token) =>
    value(`heartbeat_complete('${user}',array['${item}'::uuid],'${id}','${kind}',extract(year from now())::int)`);
  const view = async () => {
    await sql("reset role; set role anon;");
    try { return await value(`viewer_get_entry('${item}')`); }
    finally { await service(); }
  };
  assert.equal(await view(), null);
  assert.equal(await claim("vault",token,"now()-interval '1 day'"), false);
  await sql("update profiles set last_check_in=now()");
  assert.equal(await claim("vault"),false);
  await sql("update profiles set last_check_in=now()-interval '31 days'");
  assert.equal(await claim("vault"),true);
  await login();
  await assert.rejects(value(checkIn),/in progress/);
  await assert.rejects(value(changeDays),/in progress/);
  await assert.rejects(value("update_app_mode('scheduled')"),/Cannot switch mode/);
  await service();
  assert.equal(await claim("vault",loser),false);
  assert.equal(await view(),null);
  await assert.rejects(finish("vault",loser));
  assert.equal(await finish("vault"),true);
  assert.equal((await view()).id,item);
  assert.equal((await db.query("select status from profiles")).rows[0].status,"inactive");
  await login();
  await assert.rejects(value(checkIn),/unavailable/);
  await assert.rejects(value(changeDays),/unavailable/);
  await service();
  await sql("begin; update vault_entries set sent_at=now()-interval '720 hours'+interval '1 microsecond'");
  assert.equal((await view()).id,item);
  assert.equal(await value("heartbeat_cleanup_sent()"),0);
  await sql("update vault_entries set sent_at=now()-interval '720 hours'");
  assert.equal(await view(),null);
  await sql("rollback");
  await login();
  await assert.rejects(value("update_app_mode('scheduled')"),/Cannot switch mode/);
  await service();
  await sql("update vault_entries set sent_at=now()-interval '31 days'; update profiles set protocol_executed_at=now()-interval '31 days'");
  assert.equal(await view(),null);
  await sql("reset role; select cleanup_sent_entries()");
  await service();
  assert.equal(await value("heartbeat_cleanup_sent()"),0);
  assert.equal((await db.query("select * from vault_entry_tombstones")).rows.length,1);
  assert.equal((await db.query("select status from profiles")).rows[0].status,"active");

  await login();
  assert.equal(await value("(update_app_mode('scheduled')).app_mode"),"scheduled");
  await assert.rejects(value(checkIn),/unavailable/);
  await assert.rejects(value(changeDays),/unavailable/);
  await service();
  await sql(`set request.jwt.claim.role='service_role';
    update profiles set subscription_status='pro',app_mode='scheduled';
    insert into vault_entries(id,user_id,scheduled_at) values ('${item}','${user}',now()-interval '45 days');`);
  assert.equal(await claim("scheduled"),true);
  assert.equal(await finish("scheduled"),true);
  assert.equal(await value("(select grace_until-sent_at=interval '720 hours' from vault_entries)"),true);
  await login();
  await assert.rejects(value("update_app_mode('vault')"),/Cannot switch mode/);
  await service();
  await sql("delete from vault_entries; update profiles set last_check_in=now()-interval '35 days'");
  await login();
  const lastCheckIn = "(select last_check_in::text from profiles limit 1)";
  const oldCheckIn = await value(lastCheckIn);
  await assert.rejects(sql(`insert into vault_entries(id,user_id,scheduled_at)
    values ('${loser}','${user}',now()-interval '1 year')`),/scheduled_at/);
  await sql(`insert into vault_entries(id,user_id,entry_mode,scheduled_at)
    values ('${item}','${user}','recurring',date_trunc('year',now())-interval '1 year')`);
  assert.equal(await value(lastCheckIn),oldCheckIn);
  const letter = "(select to_jsonb(v) from vault_entries v where entry_mode='recurring')";
  const beforeSwitch = await value(letter);
  assert.equal(await value("(update_app_mode('vault')).app_mode"),"vault");
  assert.equal(await value("(update_app_mode('scheduled')).app_mode"),"scheduled");
  assert.deepEqual(await value(letter),beforeSwitch);
  await sql(`insert into vault_entries(id,user_id,scheduled_at) values ('${loser}','${user}',now()+interval '1 day')`);
  await assert.rejects(value("update_app_mode('vault')"),/Cannot switch mode/);
  await service();
  await sql("delete from vault_entries where entry_mode='standard'");
  await login();
  await value("update_app_mode('vault')");
  await service();
  await sql("update profiles set last_check_in=now()-interval '35 days',warning_sent_at=now()");
  await login();
  const staleTimer = await value(lastCheckIn);
  assert.equal(await value(`(${checkIn}).last_check_in::text`),staleTimer);
  await value("update_app_mode('vault')");
  assert.equal(await value(lastCheckIn),staleTimer);
  await sql(`insert into vault_entries(id,user_id) values ('${loser}','${user}')`);
  assert.notEqual(await value(lastCheckIn),staleTimer);
  assert.equal(await value("(update_timer_days(2)).timer_days"),7);
  assert.equal(await value("(update_timer_days(4000)).timer_days"),365);
  const adjustedTimer = await value(timer);
  assert.equal(await value("(update_timer_days(365)).last_check_in::text"),adjustedTimer);
  await service();
  await sql("update profiles set subscription_status='lifetime'");
  await login();
  assert.equal(await value("(update_timer_days(4000)).timer_days"),3650);
  await service();
  await sql("update profiles set subscription_status='pro',timer_days=30");
  await login();
  assert.equal(await value("(select warning_sent_at is null from profiles limit 1)"),true);
  await assert.rejects(value("update_app_mode('scheduled')"),/Cannot switch mode/);
  await service();
  await sql("delete from vault_entries where entry_mode='standard'");
  assert.equal(await view(),null);
  assert.equal(await claim("recurring"),true);
  assert.equal(await value("(select recurring_pending_year=extract(year from now() at time zone 'UTC') from vault_entries)"),true);
  await sql("update vault_entries set status='active',delivery_claim=null");
  assert.equal(await value("(select recurring_pending_year is not null from vault_entries)"),true);
  assert.equal(await claim("recurring"),true);
  await assert.rejects(value(`heartbeat_complete('${user}',array['${item}'::uuid],'${token}','recurring',1900)`));
  await sql("update vault_entries set delivery_accepted=true");
  await login();
  assert.equal(await value("(update_app_mode('scheduled')).app_mode"),"scheduled");
  await service();
  assert.equal(await finish("recurring"),true);
  await login();
  assert.equal(await value("(update_app_mode('vault')).app_mode"),"vault");
  assert.equal((await value(letter)).grace_until,null);
  assert.equal((await value(letter)).recurring_pending_year,null);
  assert.equal((await value(letter)).delivery_accepted,false);
  await service();
  assert.equal((await view()).entry_mode,"recurring");
  assert.equal(await claim("recurring"),false);
  const version = "(select updated_at from profiles limit 1)";
  assert.equal(await value(`heartbeat_downgrade('${user}',${version},true)`),false);
  await sql("update profiles set subscription_status='free',rc_checked_at=null");
  assert.equal(await value(`heartbeat_downgrade('${user}',${version},true)`),false);
  assert.equal(await value("(select rc_pending from profiles limit 1)"),true);
  assert.equal(await value("(select count(*)::int from vault_entries)"),1);
  await sql(`select edge_set_subscription_status('${user}','pro')`);
  assert.equal(await value("(select rc_pending from profiles limit 1)"),false);
  assert.equal(await value(`heartbeat_record_plan('${user}',${version},'free')`),true);
  assert.equal(await value(`heartbeat_downgrade('${user}',${version},true)`),true);
  assert.equal(await view(),null);
  assert.equal(await value("heartbeat_cleanup_bots()"),0);

  await sql(`update profiles set app_mode='vault',subscription_status='pro',last_check_in=now()-interval '31 days';
    insert into vault_entries(id,user_id,action_type,data_type,audio_file_path)
    values ('${item}','${user}','destroy','audio','${user}/${item}.enc');`);
  await sql("update profiles set last_check_in=now()-interval '31 days'");
  assert.equal(await claim("vault"),true);
  assert.equal(await finish("destroy"),true);
  assert.equal(await value("(select count(*)::int from audio_cleanup)"),1);
  assert.equal(await value("(select count(*)::int from heartbeat_audio_candidates())"),1);
  assert.equal(await value("(select status from profiles limit 1)"),"active");
  await sql(`reset role; insert into storage.objects values ('vault-audio','${user}/${item}.enc');`);
  await login();
  await value("delete_my_account()");
  await assert.rejects(value(checkIn),/unavailable/);
  await assert.rejects(value(changeDays),/unavailable/);
  await assert.rejects(value("update_app_mode('scheduled')"),/Mode switch unavailable/);
  assert.equal(await value("(select deletion_requested_at is not null from profiles limit 1)"),true);
  await assert.rejects(sql(`insert into vault_entries(id,user_id) values ('${item}','${user}')`));
  await service();
  assert.equal(await value("heartbeat_finalize_accounts()"),0);
  await sql("reset role; delete from storage.objects;");
  await service();
  assert.equal(await value("heartbeat_finalize_accounts()"),1);
  assert.equal(await value("heartbeat_finalize_accounts()"),0);
  await sql(`reset role;
    insert into auth.users(id,email) values ('${user}','admin@demo.invalid'),('${item}','user@demo.invalid');
    insert into profiles(id) values ('${user}'),('${item}');
    insert into admin_users(user_id) values ('${user}');`);
  await login();
  await assert.rejects(value(`admin_delete_user('${user}')`));
  await value(`admin_ban_user('${item}')`);
  await sql("reset role;");
  assert.equal(await value("(select count(*)::int from auth.users)"),1);
  assert.equal(await value("(select email from banned_emails)"),"user@demo.invalid");

  // An independent set of real rows and transactions exercises the SQL path
  // that the offline Python stress test substitutes with synthetic responses.
  await sql(`reset role;
    insert into auth.users(id) select md5('owner-'||n)::uuid from generate_series(1,5000) n;
    insert into profiles(id,last_check_in)
      select md5('owner-'||n)::uuid,now()-interval '35 days' from generate_series(1,5000) n;
    set role service_role;
    insert into vault_entries(id,user_id) select md5('entry-'||n)::uuid,md5('owner-'||n)::uuid
      from generate_series(1,5000) n;
    update profiles set last_check_in=now()-interval '35 days' where status='active';`);
  assert.equal(await value(`(select count(*)::int from vault_entries where status='active')`),5000);
  assert.equal(await value(`(select count(*)::int from (select heartbeat_claim(user_id,id,updated_at,'${token}','vault',2026) as ok from vault_entries) q where ok)`),5000);
  assert.equal(await value(`(select count(*)::int from (select heartbeat_complete(user_id,array[id],'${token}','vault',2026) as ok from vault_entries) q where ok)`),5000);
  assert.equal(await value("(select count(*)::int from profiles where status='inactive')"),5000);
  assert.equal(await value("(select count(*)::int from vault_entries where status='sent' and delivery_claim is null)"),5000);
});
