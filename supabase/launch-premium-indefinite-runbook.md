# Premium 무료 혜택 연장 운영 절차

운영 카탈로그 검증과 별도 적용 승인이 완료된 뒤 사용한다. 이 문서의 점검 SQL은 읽기 전용이다. 테스트 계정과 데이터는 격리 환경에서만 생성한다.

## 1. 운영 카탈로그 사전 점검

승인된 운영 SQL 연결에서 다음을 실행한다. `pg_get_functiondef` 결과는 접근 제한된 운영 기록에서만 검토한다. 이 결과의 서명, 본문, 실행 권한과 대상 관계 구성을 저장소의 기존 출시 캠페인 SQL 및 후속 migration의 전제 조건과 대조한다. 조회 권한이 확보되지 않거나 배포된 계약이 다르면 적용을 보류한다.

```sql
begin transaction isolation level repeatable read, read only;

select p.oid::regprocedure as signature,
       pg_get_userbyid(p.proowner) as owner,
       p.prosecdef as security_definer,
       p.proconfig as function_config,
       coalesce(p.proacl, acldefault('f', p.proowner)) as acl,
       pg_get_functiondef(p.oid) as definition
from pg_proc as p
join pg_namespace as n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in (
    'grant_launch_premium_membership', 'grant_launch_premium_after_profile_insert',
    'set_admin_premium_grant_source', 'set_premium_memberships_updated_at',
    'lock_admin_account_write', 'lock_member_service_write', 'lock_premium_membership_write',
    'get_my_premium_access', 'has_premium_feature',
    'get_admin_premium_memberships', 'get_admin_premium_membership',
    'update_admin_premium_membership'
  )
order by signature;

select t.tgrelid::regclass as relation, t.tgname, t.tgenabled,
       t.tgfoid::regprocedure as function, pg_get_triggerdef(t.oid) as definition
from pg_trigger as t
where not t.tgisinternal
  and t.tgrelid in ('public.profiles'::regclass, 'public.premium_memberships'::regclass)
order by relation, t.tgname;

select c.oid::regclass as relation, c.relrowsecurity, c.relforcerowsecurity,
       coalesce(c.relacl, acldefault('r', c.relowner)) as acl
from pg_class as c
where c.oid in ('public.profiles'::regclass, 'public.premium_memberships'::regclass,
                'public.premium_membership_actions'::regclass,
                'public.premium_membership_request_receipts'::regclass,
                'public.member_restrictions'::regclass, 'public.admin_accounts'::regclass,
                'public.admin_member_deletion_actions'::regclass)
order by relation;

select schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
from pg_policies
where schemaname = 'public'
  and tablename in ('profiles', 'premium_memberships', 'premium_membership_actions',
                    'premium_membership_request_receipts', 'member_restrictions',
                    'admin_accounts', 'admin_member_deletion_actions')
order by tablename, policyname;

select conrelid::regclass as relation, conname, contype, convalidated,
       pg_get_constraintdef(oid) as definition
from pg_constraint
where conrelid in ('public.premium_memberships'::regclass,
                   'public.premium_membership_actions'::regclass,
                   'public.premium_membership_request_receipts'::regclass,
                   'public.admin_member_deletion_actions'::regclass)
order by relation, conname;

select i.indrelid::regclass as relation, i.indisvalid, i.indisunique,
       pg_get_indexdef(i.indexrelid) as definition
from pg_index as i
where i.indrelid in ('public.premium_memberships'::regclass,
                     'public.premium_membership_actions'::regclass,
                     'public.premium_membership_request_receipts'::regclass,
                     'public.admin_member_deletion_actions'::regclass)
order by relation, definition;

rollback;
```

## 2. 운영 적용 전 대상 집계

기존 시각은 `2027-01-01 00:00:00+09`다. 대상 수는 적용 직전 다시 산출한다. 최초 적용은 종료 시각 전에 완료해야 한다. 종료 시각을 지나면 기존 부여 함수가 이미 건너뛴 권한이 있을 수 있으므로, 그 범위를 별도 조회하고 운영자 승인을 받는다. 사전 점검과 적용 직전 수치가 다르면 변경 원인을 검토한다. 과거의 계정 정지 이력만으로는 제외하지 않는다.

```sql
begin transaction isolation level repeatable read, read only;

with candidates as (
  select m.*
  from public.premium_memberships as m
  where m.grant_source = 'launch_promotion'
    and m.status = 'active'
    and m.started_at <= transaction_timestamp()
    and m.expires_at = timestamptz '2027-01-01 00:00:00+09'
), checks as (
  select exists (
           select 1 from auth.users as u
           join public.profiles as p on p.id = u.id
           where u.id = m.user_id and u.email_confirmed_at is not null
         ) as confirmed_profile,
         exists (
           select 1 from public.admin_accounts as a where a.user_id = m.user_id
         ) as administrator,
         exists (
           select 1 from public.member_restrictions as r
           where r.user_id = m.user_id and r.account_status = 'suspended'
             and (r.suspended_until is null or r.suspended_until > transaction_timestamp())
         ) as currently_suspended,
         exists (
           select 1 from public.admin_member_deletion_actions as d
           where d.target_user_id = m.user_id and d.status = 'requested'
         ) as pending_deletion,
         (m.granted_by is not null or m.status_changed_by is not null or exists (
           select 1 from public.premium_membership_actions as a
           where a.membership_id = m.id or a.subject_user_id = m.user_id
         )) as administrator_override
  from candidates as m
)
select count(*) as campaign_candidates,
       count(*) filter (where not confirmed_profile) as missing_confirmed_profile,
       count(*) filter (where administrator) as administrator_exclusions,
       count(*) filter (where currently_suspended) as current_suspension_exclusions,
       count(*) filter (where pending_deletion) as pending_deletion_exclusions,
       count(*) filter (where administrator_override) as administrator_override_exclusions,
       count(*) filter (where confirmed_profile and not (administrator or currently_suspended
                            or pending_deletion or administrator_override)) as eligible
from checks;

select (select count(*) from public.premium_membership_actions) as action_records,
       (select count(*) from public.premium_membership_request_receipts) as receipt_records;

rollback;
```

## 3. 백업·적용·복구

1. 적용 전 `grant_launch_premium_membership(uuid,timestamptz)`의 실제 원본 정의, 소유자, ACL, 함수 설정 및 주석과 프로필·회원권 트리거 정의를 승인된 복구 저장소에 저장한다. 운영 스냅샷 또는 PITR 가용 여부와 복구 책임자를 확인한다.
2. 기존 캠페인 종료일을 가진 활성 권한 행을 백업한다. 적격 여부와 회원권 ID, 기존 만료일, 상태, 출처, 기능 키, 시작일 및 `updated_at`을 별도 보호 저장소에 보관한다. 적용 직전 후보를 대조하고 갱신 직후 `updated_at`을 기록해 실제 변경 행과 연결한다. 백업 이후 경합으로 이전 값을 확보하지 못한 행은 비교 복구 범위에서 제외하고 스냅샷 또는 PITR의 개별 행 복원 가능성을 검토한다. ID와 권한 원본을 일반 로그나 보고서에 출력하지 않는다.
3. 격리 환경의 성공 결과 및 적용 승인을 확인한다. DB migration을 먼저 실행하고 함수 계약과 대상 행, 보호 대상 및 관리자 기록을 확인한다. 배포 이력과 migration의 집계 `NOTICE`를 연결해 일괄 연장을 추적한다. 트랜잭션이 실패하면 전체를 롤백하고 실패 원인을 확인한다. 성공 후 같은 migration을 재실행해도 기존 행을 다시 선정하지 않는다.
4. 커밋 후 오류가 발견되면 원본 함수 정의의 복구부터 검토한다. `CREATE OR REPLACE`로 본문을 복원하고 소유자·ACL·함수 설정·주석이 백업과 일치하는지 확인한다. `DROP`으로 객체를 교체할 필요는 없다. 이미 종료 시각이 지난 경우 원본이 자동 부여를 닫는다는 점을 운영자가 확인한 뒤 실행한다.
5. 기존 권한을 되돌릴 때는 갱신 대상 스냅샷에 있는 행 중 현재 `expires_at IS NULL`이고 적용 직후 `updated_at`, 상태, 출처, 기능 키 및 시작일이 여전히 일치하는 행의 `expires_at`만 비교 갱신한다. 달라진 행은 건수만 보고하고 관리자 검토에 남긴다. 기존 트리거가 새 `updated_at`을 기록한다. 비교 갱신은 관리자 변경과 호환되는 회원별 잠금 순서로 수행한다.
6. 적용 이후 신규로 자동 부여된 권한은 비교 갱신 대상에 포함하지 않으며 일괄 삭제하지 않는다. 후속 승인 없이 이미 부여된 권한을 회수하지 않는다. 함수 원복 이후 신규 프로필의 부여 여부와 보완 조치를 운영자가 별도로 확인한다.
7. DB 검증을 통과한 뒤에만 웹 문구를 배포한다. 웹 배포가 실패하면 문구 배포를 먼저 복구하고 새 공지 게시를 보류한다. 공지 제목·본문, 기존 공지 보존, 홈페이지·FAQ·Premium 상태 표시를 운영 환경에서 확인하고 별도 승인 후 게시한다.

## 4. 운영 적용 후 검증

점검 결과를 트랜잭션 내 보고된 갱신 건수 및 직전 기준선과 비교한다. 기간제 출시 권한이 남아 있다면 제외 조건에 부합하는지 확인한다. 신규 가입이나 관리자 작업으로 설명되는 카운트 차이를 고려한다. 검증에 필요한 운영 테스트 회원을 생성하지 않는다.

```sql
begin transaction isolation level repeatable read, read only;

select grant_source, status, count(*) as memberships,
       count(*) filter (where expires_at is null) as indefinite,
       count(*) filter (where expires_at is not null) as fixed_term,
       count(*) filter (where expires_at = timestamptz '2027-01-01 00:00:00+09')
         as previous_deadline
from public.premium_memberships
group by grant_source, status
order by grant_source, status;

select (select count(*) from public.premium_membership_actions) as action_records,
       (select count(*) from public.premium_membership_request_receipts) as receipt_records;

rollback;
```

1번 카탈로그 조회를 다시 실행해 부여 함수의 새 본문과 유지한 권한, `profiles` 및 `premium_memberships` 트리거 활성 상태, RLS·제약조건이 예상과 일치하는지 확인한다. 2번 대상 집계에 적격 행이 남으면 사유를 확인한다. 변경 대상 및 보호 대상 비교는 백업을 기반으로 보안이 유지되는 SQL 세션에서 수행하며, 운영 보고서에는 불일치 건수만 남긴다.

## 5. 신규 공지 원고

제목은 **ComMatch 기본 서비스 상시 무료 및 Premium 무료 혜택 연장 안내**다. 이전 공지는 그대로 보존한다.

```text
안녕하세요. ComMatch입니다.

더 많은 분이 비용 부담 없이 진지한 인연을 찾을 수 있도록 ComMatch의 운영 정책을 변경합니다.

1. 기본 서비스 상시 무료

회원가입, 프로필 등록, 이상형 설정, 회원 둘러보기, 관심 표시, 좋아요, 매칭 및 기본 채팅 등의 기본 서비스를 이용 기간 제한 없이 무료로 제공합니다.

2. Premium 무료 이용 혜택 연장

기존 2026년 12월 31일까지 예정되어 있던 출시 Premium 무료 이용 혜택을 연장합니다.

기존 회원뿐만 아니라 앞으로 가입하는 신규 회원에게도 기존 이용 조건에 따라 Premium 무료 혜택을 제공합니다.

3. Premium 유료화 보류

Premium 서비스의 유료화는 당분간 진행하지 않습니다. 향후 운영 정책이 변경될 경우 사전에 안내하겠습니다.

ComMatch는 누구나 부담 없이 자신의 인연을 직접 선택할 수 있는 셀프매칭 플랫폼을 만들어 가겠습니다.

감사합니다.

ComMatch 운영팀
```
