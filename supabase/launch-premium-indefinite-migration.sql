-- Apply after the historical launch promotion and administrator deletion guard.
-- Verify the production catalog and retain a private before/after manifest
-- as described in launch-premium-indefinite-runbook.md before applying.
begin isolation level read committed;

set local lock_timeout = '5s';
set local statement_timeout = '60s';

-- Drain inserts already executing the old trigger before scanning its grants.
-- New inserts wait until both the function and the existing grants commit.
lock table public.profiles in share row exclusive mode;

do $migration$
declare
  v_grant_oid regprocedure :=
    'public.grant_launch_premium_membership(uuid,timestamptz)'::regprocedure;
  v_wrapper_oid regprocedure :=
    'public.grant_launch_premium_after_profile_insert()'::regprocedure;
  v_old_digest constant text := '01a0826df1d4a2a07ba707e4f2e4252b';
  v_indefinite_source constant text := $function$
declare
  v_inserted_count integer := 0;
begin
  if p_user_id is null or p_granted_at is null then
    return false;
  end if;

  insert into public.premium_memberships (
    user_id,
    status,
    started_at,
    expires_at,
    feature_keys,
    grant_source,
    granted_at,
    granted_by,
    granted_reason,
    status_changed_at,
    status_changed_by,
    status_reason,
    created_at,
    updated_at
  )
  select
    auth_user.id,
    'active',
    p_granted_at,
    null,
    array[
      'likes_received',
      'received_likes',
      'advanced_member_search',
      'expanded_recommendations',
      'priority_recommendation'
    ]::text[],
    'launch_promotion',
    p_granted_at,
    null,
    'Launch Premium indefinite free promotion',
    p_granted_at,
    null,
    'Launch Premium promotion grant',
    p_granted_at,
    p_granted_at
  from auth.users as auth_user
  join public.profiles as profile
    on profile.id = auth_user.id
  where auth_user.id = p_user_id
    and auth_user.email_confirmed_at is not null
    and not exists (
      select 1
      from public.admin_accounts as admin_account
      where admin_account.user_id = auth_user.id
    )
    and not exists (
      select 1
      from public.premium_memberships as membership
      where membership.user_id = auth_user.id
    )
  on conflict (user_id) do nothing;

  get diagnostics v_inserted_count = row_count;
  return v_inserted_count = 1;
end
$function$;
  v_reference_at constant timestamptz := pg_catalog.statement_timestamp();
  v_old_end constant timestamptz := '2027-01-01 00:00:00+09';
  v_function_before pg_catalog.pg_proc%rowtype;
  v_function_after pg_catalog.pg_proc%rowtype;
  v_installed_source text;
  v_new_source text;
  v_user_id uuid;
  v_before public.premium_memberships%rowtype;
  v_after public.premium_memberships%rowtype;
  v_extended_count integer := 0;
begin
  select * into strict v_function_before from pg_catalog.pg_proc where oid = v_grant_oid;
  v_installed_source := pg_catalog.btrim(pg_catalog.regexp_replace(
    v_function_before.prosrc, '[[:space:]]+', ' ', 'g'
  ));
  v_new_source := pg_catalog.btrim(pg_catalog.regexp_replace(
    v_indefinite_source, '[[:space:]]+', ' ', 'g'
  ));

  if not v_function_before.prosecdef
     or v_function_before.provolatile <> 'v'
     or v_function_before.prorettype <> 'boolean'::regtype
     or v_function_before.prolang <> (select oid from pg_catalog.pg_language where lanname = 'plpgsql')
     or v_function_before.proargnames is distinct from array['p_user_id', 'p_granted_at']
     or v_function_before.proconfig is distinct from array['search_path=""']
     or v_function_before.proowner <> 'postgres'::regrole
     or exists (
       select 1 from pg_catalog.aclexplode(coalesce(
         v_function_before.proacl, pg_catalog.acldefault('f', v_function_before.proowner)
       )) as acl
       where acl.grantee <> v_function_before.proowner and acl.privilege_type = 'EXECUTE'
     )
     or (v_installed_source <> v_new_source and pg_catalog.md5(v_installed_source) <> v_old_digest) then
    raise exception 'Unexpected launch Premium grant contract; review the deployed function before applying';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_trigger as trigger_info
    where trigger_info.tgrelid = 'public.profiles'::regclass
      and trigger_info.tgname = 'profiles_grant_launch_premium_after_insert'
      and trigger_info.tgfoid = v_wrapper_oid
      and trigger_info.tgtype = 5
      and trigger_info.tgenabled = 'O'
      and not trigger_info.tgisinternal
      and trigger_info.tgnargs = 0
      and trigger_info.tgqual is null
  ) or not exists (
    select 1 from pg_catalog.pg_proc as wrapper
    where wrapper.oid = v_wrapper_oid
      and wrapper.prosecdef
      and wrapper.proowner = 'postgres'::regrole
      and wrapper.proconfig = array['search_path=""']
      and pg_catalog.md5(pg_catalog.btrim(pg_catalog.regexp_replace(
        wrapper.prosrc, '[[:space:]]+', ' ', 'g'
      ))) = 'c3b274e539e9a4e603bf07f27774a4b8'
  ) then
    raise exception 'Unexpected launch Premium profile trigger contract';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_trigger as trigger_info
    where trigger_info.tgrelid = 'public.premium_memberships'::regclass
      and trigger_info.tgname = 'premium_memberships_set_updated_at'
      and trigger_info.tgfoid = 'public.set_premium_memberships_updated_at()'::regprocedure
      and trigger_info.tgtype = 19
      and trigger_info.tgenabled = 'O'
      and not trigger_info.tgisinternal
      and trigger_info.tgnargs = 0
      and trigger_info.tgqual is null
  ) then
    raise exception 'Unexpected Premium row version trigger contract';
  end if;

  if v_installed_source = v_new_source then
    raise notice 'Launch Premium indefinite extension: 0 existing memberships extended (already applied)';
    return;
  end if;

  if v_reference_at >= v_old_end then
    raise exception 'First application after the launch cutoff requires a separate missed-grant review';
  end if;

  -- Serialize with administrator promotion and forced deletion requests.
  perform public.lock_admin_account_write();

  execute pg_catalog.format(
    'create or replace function public.grant_launch_premium_membership(p_user_id uuid, p_granted_at timestamptz)
     returns boolean language plpgsql volatile security definer set search_path = %L as %L',
    '', v_indefinite_source
  );

  select * into strict v_function_after from pg_catalog.pg_proc where oid = v_grant_oid;
  if (pg_catalog.to_jsonb(v_function_before) - 'prosrc')
     is distinct from (pg_catalog.to_jsonb(v_function_after) - 'prosrc') then
    raise exception 'Launch Premium function metadata changed unexpectedly';
  end if;

  for v_user_id in
    select membership.user_id
    from public.premium_memberships as membership
    where membership.grant_source = 'launch_promotion'
      and membership.status = 'active'
      and membership.started_at <= v_reference_at
      and membership.expires_at = v_old_end
    order by membership.user_id
  loop
    -- Match the administrator's lock-before-row-read order and recheck
    -- eligibility with a fresh READ COMMITTED snapshot after any wait.
    perform public.lock_member_service_write(v_user_id);
    perform public.lock_premium_membership_write(v_user_id);

    select membership.* into v_before
    from public.premium_memberships as membership
    join auth.users as auth_user on auth_user.id = membership.user_id
    join public.profiles as profile on profile.id = membership.user_id
    where membership.user_id = v_user_id
      and membership.grant_source = 'launch_promotion'
      and membership.status = 'active'
      and membership.started_at <= v_reference_at
      and membership.expires_at = v_old_end
      and membership.granted_by is null
      and membership.status_changed_by is null
      and auth_user.email_confirmed_at is not null
      and not exists (
        select 1 from public.admin_accounts as administrator
        where administrator.user_id = membership.user_id
      )
      and not exists (
        select 1 from public.member_restrictions as restriction
        where restriction.user_id = membership.user_id
          and restriction.account_status = 'suspended'
          and (restriction.suspended_until is null or restriction.suspended_until > v_reference_at)
      )
      and not exists (
        select 1 from public.admin_member_deletion_actions as deletion
        where deletion.target_user_id = membership.user_id and deletion.status = 'requested'
      )
      and not exists (
        select 1 from public.premium_membership_actions as action
        where action.membership_id = membership.id or action.subject_user_id = membership.user_id
      )
    for update of membership;

    if not found then
      continue;
    end if;

    update public.premium_memberships as membership
    set expires_at = null
    where membership.id = v_before.id
    returning membership.* into strict v_after;

    if v_after.expires_at is not null or v_after.updated_at <= v_before.updated_at
       or (pg_catalog.to_jsonb(v_before) - 'expires_at' - 'updated_at')
          is distinct from (pg_catalog.to_jsonb(v_after) - 'expires_at' - 'updated_at') then
      raise exception 'Extension changed more than the entitlement expiry and row version';
    end if;

    v_extended_count := v_extended_count + 1;
  end loop;

  if pg_catalog.clock_timestamp() >= v_old_end then
    raise exception 'Launch cutoff reached during migration; review missed grants before applying';
  end if;

  -- Keep administrator actions and receipts attributable to actual actors.
  -- The operator retains this aggregate with the protected migration manifest.
  raise notice 'Launch Premium indefinite extension: % existing memberships extended', v_extended_count;
end;
$migration$;

commit;
