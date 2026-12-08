-- Run with psql only in a disposable commatch_test_* database seeded with the
-- historical launch promotion and its prerequisites. The migration commits,
-- so dispose of the database after this suite.
-- The initial application needs a real clock before the old cutoff. The
-- boundary cases below pass explicit grant timestamps instead.
\set ON_ERROR_STOP on

do $guard$
begin
  if pg_catalog.current_database() !~ '^commatch_test_' then
    raise exception 'Use a disposable commatch_test_* database';
  end if;
  if not exists (select 1 from auth.users where instance_id is not null) then
    raise exception 'Seed a disposable Auth instance before running the suite';
  end if;
end;
$guard$;

create temporary table launch_indefinite_fixture (
  name text primary key,
  user_id uuid not null default pg_catalog.gen_random_uuid(),
  grant_at timestamptz
);

insert into launch_indefinite_fixture (name, grant_at) values
  ('eligible', null), ('past_restriction', null), ('hidden_only', null),
  ('suspended_premium', null), ('revoked_premium', null),
  ('suspended_account', null), ('pending_deletion', null),
  ('admin', null), ('actor', null), ('admin_period', null), ('admin_history', null),
  ('admin_grant_marker', null), ('admin_change_marker', null),
  ('unconfirmed', null), ('no_profile', null), ('future_start', null),
  ('other_end', null), ('legacy', null), ('paid', null), ('already_indefinite', null),
  ('before_boundary', '2026-12-31 23:59:59+09'),
  ('at_boundary', '2027-01-01 00:00:00+09'),
  ('after_boundary', '2027-01-01 00:00:01+09'),
  ('year_end', '2027-12-31 23:59:59+09'),
  ('long_after', '2040-07-01 00:00:00+09'),
  ('trigger_new', null), ('rejoin', null), ('never_confirmed', null);

create function pg_temp.launch_indefinite_assert(p_label text, p_ok boolean)
returns void language plpgsql as $assert$
begin
  if p_ok is distinct from true then
    raise exception 'FAIL %', p_label;
  end if;
  raise notice 'PASS %', p_label;
end;
$assert$;

insert into auth.users
  (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
select fixture.user_id, seed.instance_id, 'authenticated', 'authenticated',
  fixture.user_id::text || '@launch-indefinite.invalid',
  case when fixture.name not in ('unconfirmed', 'never_confirmed')
    then pg_catalog.now() end, pg_catalog.now(), pg_catalog.now()
from launch_indefinite_fixture as fixture
cross join lateral (
  select instance_id from auth.users where instance_id is not null limit 1
) as seed;

insert into public.admin_accounts (user_id, role, status, suspended_at, revoked_at)
select user_id, 'super_admin', 'active', null, null
from launch_indefinite_fixture where name in ('admin', 'actor');

insert into public.premium_memberships
  (user_id, status, started_at, expires_at, feature_keys, grant_source, granted_by, status_changed_by)
select user_id,
  case name when 'suspended_premium' then 'suspended'
    when 'revoked_premium' then 'revoked' else 'active' end,
  case when name = 'future_start' then '2026-12-31 23:59:58+09'::timestamptz
    else '2025-01-01 00:00:00+09'::timestamptz end,
  case when name = 'already_indefinite' then null
    when name in ('other_end', 'admin_period') then '2027-06-01 00:00:00+09'::timestamptz
    else '2027-01-01 00:00:00+09'::timestamptz end,
  array['likes_received']::text[],
  case name when 'legacy' then 'legacy' when 'paid' then 'paid'
    when 'admin_period' then 'admin' else 'launch_promotion' end,
  case when name in ('admin_period', 'admin_grant_marker') then
    (select user_id from launch_indefinite_fixture where name = 'actor') end,
  case when name = 'admin_change_marker' then
    (select user_id from launch_indefinite_fixture where name = 'actor') end
from launch_indefinite_fixture
where grant_at is null
  and name not in ('trigger_new', 'actor', 'rejoin', 'never_confirmed');

insert into public.profiles (id, nickname, gender, profile_images)
select user_id, 'it_' || pg_catalog.left(user_id::text, 10), '여성', array[]::text[]
from launch_indefinite_fixture
where grant_at is null and name not in
  ('actor', 'no_profile', 'trigger_new', 'rejoin', 'never_confirmed');

insert into public.member_restrictions
  (user_id, account_status, profile_visibility, suspended_at, suspended_until)
select user_id, case when name = 'hidden_only' then 'active' else 'suspended' end,
  case when name = 'hidden_only' then 'hidden' else 'visible' end,
  case when name <> 'hidden_only' then pg_catalog.now() - interval '2 days' end,
  case when name = 'past_restriction' then pg_catalog.now() - interval '1 day' end
from launch_indefinite_fixture
where name in ('suspended_account', 'past_restriction', 'hidden_only');

insert into public.admin_member_deletion_actions
  (request_id, target_user_id, admin_user_id, admin_role, reason)
select pg_catalog.gen_random_uuid(), user_id,
  (select user_id from launch_indefinite_fixture where name = 'actor'),
  'super_admin', 'Disposable extension protection fixture'
from launch_indefinite_fixture where name = 'pending_deletion';

insert into public.premium_membership_actions
  (request_id, membership_id, subject_user_id, action_type, previous_status, new_status,
   previous_started_at, new_started_at, previous_expires_at, new_expires_at,
   previous_feature_keys, new_feature_keys, reason, performed_by, membership_updated_at)
select pg_catalog.gen_random_uuid(), membership.id, membership.user_id, 'updated', 'active', 'active',
  membership.started_at, membership.started_at, membership.expires_at, membership.expires_at,
  membership.feature_keys, membership.feature_keys, 'Disposable administrator history',
  (select user_id from launch_indefinite_fixture where name = 'actor'), membership.updated_at
from public.premium_memberships as membership
join launch_indefinite_fixture as fixture using (user_id)
where fixture.name = 'admin_history';

create temporary table launch_indefinite_before as
select fixture.name, membership.id, pg_catalog.to_jsonb(membership) as row_data
from public.premium_memberships as membership
join launch_indefinite_fixture as fixture using (user_id);

create temporary table launch_indefinite_catalog_before as
select oid, proowner, proacl, prosecdef, proconfig
from pg_catalog.pg_proc
where oid = 'public.grant_launch_premium_membership(uuid,timestamptz)'::regprocedure;

create temporary table launch_indefinite_history_before as
select (select count(*) from public.premium_membership_actions) as actions,
  (select count(*) from public.premium_membership_request_receipts) as receipts;

\ir launch-premium-indefinite-migration.sql

select pg_temp.launch_indefinite_assert('only eligible existing campaigns extend', (
  select pg_catalog.count(*) = 3 and pg_catalog.bool_and(
    membership.expires_at is null
    and membership.updated_at > (before.row_data->>'updated_at')::timestamptz
    and (pg_catalog.to_jsonb(membership) - 'expires_at' - 'updated_at')
        = (before.row_data - 'expires_at' - 'updated_at')
  )
  from launch_indefinite_before as before join public.premium_memberships as membership using (id)
  where before.name in ('eligible', 'past_restriction', 'hidden_only')
));

select pg_temp.launch_indefinite_assert('protected and noncampaign memberships are unchanged', not exists (
  select 1
  from launch_indefinite_before as before left join public.premium_memberships as membership using (id)
  where before.name not in ('eligible', 'past_restriction', 'hidden_only')
    and pg_catalog.to_jsonb(membership) is distinct from before.row_data
));

select pg_temp.launch_indefinite_assert('function identity, owner, ACL and settings are unchanged', (
  select pg_catalog.to_jsonb(before) = pg_catalog.to_jsonb(after)
  from launch_indefinite_catalog_before as before
  cross join (
    select oid, proowner, proacl, prosecdef, proconfig from pg_catalog.pg_proc
    where oid = 'public.grant_launch_premium_membership(uuid,timestamptz)'::regprocedure
  ) as after
));

select pg_temp.launch_indefinite_assert('administrator actions and receipts are unchanged', (
  select actions = (select count(*) from public.premium_membership_actions)
    and receipts = (select count(*) from public.premium_membership_request_receipts)
  from launch_indefinite_history_before
));

create temporary table launch_indefinite_first_pass as
select membership.id, pg_catalog.to_jsonb(membership) as row_data
from public.premium_memberships as membership join launch_indefinite_fixture using (user_id);

delete from public.member_restrictions
where user_id = (select user_id from launch_indefinite_fixture where name = 'suspended_account');

\ir launch-premium-indefinite-migration.sql

select pg_temp.launch_indefinite_assert('rerun preserves rows even if formerly excluded account becomes eligible', not exists (
  select 1
  from launch_indefinite_first_pass as first_pass
  left join public.premium_memberships as membership using (id)
  where pg_catalog.to_jsonb(membership) is distinct from first_pass.row_data
));

insert into public.profiles (id, nickname, gender, profile_images)
select user_id, 'it_' || pg_catalog.left(user_id::text, 10), '여성', array[]::text[]
from launch_indefinite_fixture
where name in ('trigger_new', 'rejoin', 'never_confirmed');

select pg_temp.launch_indefinite_assert('profile trigger grants an indefinite entitlement', exists (
  select 1 from public.premium_memberships join launch_indefinite_fixture using (user_id)
  where name = 'trigger_new' and expires_at is null and cardinality(feature_keys) = 5
));

select pg_temp.launch_indefinite_assert('unconfirmed profiles are not granted an entitlement', not exists (
  select 1 from public.premium_memberships join launch_indefinite_fixture using (user_id)
  where name = 'never_confirmed'
));

-- Add profiles without auto-grant once, then give the actual grant function
-- the five business timestamps. No host or server clock is changed.
alter table public.profiles disable trigger profiles_grant_launch_premium_after_insert;
insert into public.profiles (id, nickname, gender, profile_images)
select user_id, 'it_' || pg_catalog.left(user_id::text, 10), '여성', array[]::text[]
from launch_indefinite_fixture where grant_at is not null;
alter table public.profiles enable trigger profiles_grant_launch_premium_after_insert;

do $dates$
declare
  v_fixture record;
  v_existing record;
begin
  select membership.* into strict v_existing
  from public.premium_memberships as membership join launch_indefinite_fixture using (user_id)
  where name = 'eligible';
  for v_fixture in select * from launch_indefinite_fixture where grant_at is not null order by grant_at loop
    perform pg_temp.launch_indefinite_assert(v_fixture.name || ' grants explicitly',
      public.grant_launch_premium_membership(v_fixture.user_id, v_fixture.grant_at));
    perform pg_temp.launch_indefinite_assert(v_fixture.name || ' keeps both rights valid', (
      select membership.status = 'active' and membership.started_at = v_fixture.grant_at
        and membership.expires_at is null and cardinality(membership.feature_keys) = 5
        and v_existing.started_at <= v_fixture.grant_at and v_existing.expires_at is null
      from public.premium_memberships as membership where membership.user_id = v_fixture.user_id
    ));
    perform pg_temp.launch_indefinite_assert(v_fixture.name || ' duplicate creates no right',
      not public.grant_launch_premium_membership(v_fixture.user_id, v_fixture.grant_at));
  end loop;
end;
$dates$;

select pg_temp.launch_indefinite_assert('admin, unconfirmed and missing-profile inputs remain excluded',
  (select pg_catalog.bool_and(not public.grant_launch_premium_membership(user_id, pg_catalog.now()))
   from launch_indefinite_fixture where name in ('admin', 'never_confirmed', 'no_profile')));

begin;
delete from public.profiles where id = (select user_id from launch_indefinite_fixture where name = 'revoked_premium');
insert into public.profiles (id, nickname, gender, profile_images)
select user_id, 'it_' || pg_catalog.left(user_id::text, 10), '여성', array[]::text[]
from launch_indefinite_fixture where name = 'revoked_premium';
select pg_temp.launch_indefinite_assert('recreated profile preserves revoked access', (
  select status = 'revoked' from public.premium_memberships join launch_indefinite_fixture using (user_id)
  where name = 'revoked_premium'
));
delete from auth.users where id = (select user_id from launch_indefinite_fixture where name = 'rejoin');
select pg_temp.launch_indefinite_assert('Auth deletion cascades old rights', not exists (
  select 1 from public.premium_memberships join launch_indefinite_fixture using (user_id) where name = 'rejoin'
));
with new_user as (
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  select pg_catalog.gen_random_uuid(), seed.instance_id, 'authenticated', 'authenticated',
    fixture.user_id::text || '@launch-indefinite.invalid', pg_catalog.now(), pg_catalog.now(), pg_catalog.now()
  from launch_indefinite_fixture as fixture
  cross join lateral (select instance_id from auth.users where instance_id is not null limit 1) as seed
  where fixture.name = 'rejoin'
  returning id, email
)
insert into public.profiles (id, nickname, gender, profile_images)
select id, 'rejoin_' || pg_catalog.left(id::text, 8), '여성', array[]::text[] from new_user;
select pg_temp.launch_indefinite_assert('eligible new Auth identity receives one new entitlement', (
  select count(*) = 1 and bool_and(membership.expires_at is null)
  from public.premium_memberships as membership join auth.users as auth_user on auth_user.id = membership.user_id
  where auth_user.email = (select user_id::text || '@launch-indefinite.invalid'
    from launch_indefinite_fixture where name = 'rejoin')
));
rollback;

select 'PASS launch indefinite integration suite' as result;
