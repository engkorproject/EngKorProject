-- 45_v2_tables: v2에 필요한 새 표 (설정값, 동의, 사진, 구독, AI 교정, 뉴스레터, 공휴일)
-- 새로 추가만 해요. 기존 표와 회원 데이터는 지우지 않아요.
begin;

-- 1. 회원: 동의 기록과 운영자 표시
alter table public.profiles
  add column terms_version     text,
  add column terms_agreed_at   timestamptz,
  add column privacy_version   text,
  add column privacy_agreed_at timestamptz,
  add column ai_consent_at     timestamptz,
  add column is_operator       boolean not null default false;

create function public.is_operator() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and is_operator);
$$;

create function public.record_my_consent(p_terms_version text, p_privacy_version text, p_ai boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if nullif(btrim(p_terms_version), '') is null or nullif(btrim(p_privacy_version), '') is null then
    raise exception 'CONSENT_REQUIRED';
  end if;
  update public.profiles set
    terms_version = p_terms_version, terms_agreed_at = now(),
    privacy_version = p_privacy_version, privacy_agreed_at = now(),
    ai_consent_at = case when p_ai then coalesce(ai_consent_at, now()) end
  where id = auth.uid();
end $$;

-- 2. 설정값: Table Editor에서 value만 바꾸면 돼요
create table public.app_settings (
  key   text primary key,
  value text,
  note  text not null
);
insert into public.app_settings (key, value, note) values
  ('price_usd',           '7',          '유료 월 가격(화면 표시용). 실제 청구액은 PayPal 상품에서 따로 바꿔요'),
  ('monthly_coupons',     '4',          '매달 쿠폰 수'),
  ('first_month_coupons', null,         '구독을 시작한 달의 쿠폰 수. 비워 두면 monthly_coupons와 같아요'),
  ('reply_hours',         '48',         '멘토 답변 기한(한국 영업일 기준 시간)'),
  ('ai_checks_per_day',   '1',          'AI 교정 하루 횟수'),
  ('question_max_chars',  '300',        '멘토에게 쓰는 질문 글자 수. 300이 최대예요'),
  ('refund_days',         '7',          '결제 후 전액 환불 기간(일). 쿠폰을 썼어도 환불돼요'),
  ('ai_model',            'gpt-6-luna', 'AI 교정 모델');

create function public.setting_int(p_key text) returns integer
language sql stable security definer set search_path = public as $$
  select nullif(btrim(value), '')::integer from public.app_settings where key = p_key;
$$;

-- 회원 시간대 기준 오늘 날짜
create function public.member_today(p_member uuid) returns date
language plpgsql stable security definer set search_path = public as $$
declare v_tz text;
begin
  select timezone into v_tz from public.profiles where id = p_member;
  if v_tz is null or not exists (select 1 from pg_timezone_names where name = v_tz) then
    v_tz := 'Asia/Seoul';
  end if;
  return (now() at time zone v_tz)::date;
end $$;

-- 3. 일기 사진: 한 편에 최대 2장. 파일은 Cloudflare R2, 여기에는 경로만
create table public.diary_photos (
  id         uuid primary key default gen_random_uuid(),
  diary_id   uuid not null references public.diaries(id) on delete cascade,
  path       text not null unique,
  position   smallint not null check (position in (1, 2)),
  created_at timestamptz not null default now(),
  unique (diary_id, position)
);

-- 4. 구독과 결제
create table public.subscriptions (
  id                       uuid primary key default gen_random_uuid(),
  member_id                uuid not null references public.profiles(id) on delete cascade,
  provider                 text not null check (provider in ('paypal', 'apple', 'google')),
  provider_subscription_id text not null,
  status                   text not null check (status in ('active', 'cancel_scheduled', 'payment_failed', 'expired')),
  started_at               timestamptz not null default now(),
  current_period_start     timestamptz not null,
  current_period_end       timestamptz not null,
  updated_at               timestamptz not null default now(),
  unique (provider, provider_subscription_id),
  check (current_period_end > current_period_start)
);
create unique index subscriptions_one_live on public.subscriptions (member_id) where status <> 'expired';
create trigger subscriptions_touch before update on public.subscriptions
  for each row execute function public.touch_updated_at();

-- 결제 기록은 회원이 탈퇴해도 남아야 해서 profiles와 연결하지 않아요
create table public.subscription_payments (
  id                       uuid primary key default gen_random_uuid(),
  member_id                uuid not null,
  email                    text,
  name                     text,
  provider                 text not null check (provider in ('paypal', 'apple', 'google')),
  provider_subscription_id text not null,
  provider_payment_id      text not null,
  amount                   numeric(10, 2) not null,
  currency                 text not null,
  paid_at                  timestamptz not null,
  refunded_at              timestamptz,
  retain_until             date not null default (current_date + interval '5 years')::date,
  unique (provider, provider_payment_id)
);

create table public.payment_events (
  provider     text not null,
  event_id     text not null,
  event_type   text not null,
  received_at  timestamptz not null default now(),
  processed_at timestamptz,
  primary key (provider, event_id)
);

-- 유료 회원인가: 이번 결제 기간이 끝나지 않았으면 유료 (해지 예정 포함)
create function public.is_paid_member(p_member uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.subscriptions
    where member_id = p_member and status <> 'expired' and current_period_end > now()
  );
$$;
create function public.is_paid() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_paid_member(auth.uid());
$$;

-- 5. AI 교정: 일기를 지워도 사용 기록은 남고, 글과 결과만 지워져요
create table public.ai_corrections (
  id          uuid primary key default gen_random_uuid(),
  member_id   uuid not null references public.profiles(id) on delete cascade,
  diary_id    uuid references public.diaries(id) on delete set null,
  used_on     date not null,
  status      text not null default 'processing' check (status in ('processing', 'succeeded', 'failed')),
  source_body text,
  result      jsonb,
  model       text not null,
  created_at  timestamptz not null default now(),
  finished_at timestamptz
);
create index ai_corrections_member_day on public.ai_corrections (member_id, used_on);
create unique index ai_corrections_one_per_diary on public.ai_corrections (diary_id)
  where status in ('processing', 'succeeded');

create function public.clear_deleted_diary_ai() returns trigger
language plpgsql set search_path = public as $$
begin
  if old.diary_id is not null and new.diary_id is null then
    new.source_body := null;
    new.result := null;
  end if;
  return new;
end $$;
create trigger ai_corrections_clear before update of diary_id on public.ai_corrections
  for each row execute function public.clear_deleted_diary_ai();

-- 아래 두 함수는 AI 서버 함수만 부를 수 있어요 (회원은 직접 못 불러요)
create function public.start_ai_correction(p_member uuid, p_diary uuid)
returns table (correction_id uuid, body text, model text)
language plpgsql security definer set search_path = public as $$
declare
  v_body  text;
  v_today date;
  v_model text;
  v_id    uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended('ai:' || p_member::text, 0));
  if not exists (select 1 from public.profiles where id = p_member and deletion_requested_at is null) then
    raise exception 'MEMBER_NOT_FOUND';
  end if;
  if not exists (select 1 from public.profiles where id = p_member and ai_consent_at is not null) then
    raise exception 'AI_CONSENT_REQUIRED';
  end if;
  select d.body into v_body from public.diaries d where d.id = p_diary and d.member_id = p_member;
  if v_body is null then raise exception 'DIARY_NOT_FOUND'; end if;

  -- 5분 넘게 끝나지 않은 교정은 실패로 봐요 (한도에서 빠져요)
  update public.ai_corrections set status = 'failed', finished_at = now()
  where member_id = p_member and status = 'processing' and created_at < now() - interval '5 minutes';

  if exists (select 1 from public.ai_corrections c
             where c.diary_id = p_diary and c.status in ('processing', 'succeeded')) then
    raise exception 'ALREADY_CORRECTED';
  end if;
  v_today := public.member_today(p_member);
  if (select count(*) from public.ai_corrections c
      where c.member_id = p_member and c.used_on = v_today and c.status in ('processing', 'succeeded'))
     >= public.setting_int('ai_checks_per_day') then
    raise exception 'AI_DAILY_LIMIT';
  end if;

  select s.value into v_model from public.app_settings s where s.key = 'ai_model';
  insert into public.ai_corrections (member_id, diary_id, used_on, source_body, model)
  values (p_member, p_diary, v_today, v_body, v_model) returning id into v_id;
  return query select v_id, v_body, v_model;
end $$;

create function public.finish_ai_correction(p_correction uuid, p_result jsonb) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  -- 결과가 null이면 실패. 그 사이 일기를 지웠으면 결과는 저장하지 않아요
  update public.ai_corrections set
    status = case when p_result is null then 'failed' else 'succeeded' end,
    result = case when diary_id is null then null else p_result end,
    finished_at = now()
  where id = p_correction and status = 'processing';
  return found;
end $$;

-- 6. 뉴스레터: published_at이 비어 있으면 임시 저장
create table public.newsletter_issues (
  id           uuid primary key default gen_random_uuid(),
  issue_no     integer not null unique check (issue_no > 0),
  title        text not null,
  preview      text not null default '',
  body         text not null default '',
  cover_path   text,
  is_sample    boolean not null default false,
  published_at timestamptz,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create trigger newsletter_issues_touch before update on public.newsletter_issues
  for each row execute function public.touch_updated_at();

-- 7. 한국 공휴일 (멘토 답변 기한 계산용). 2028년 것은 2027년 말에 추가해요
create table public.kr_holidays (
  day  date primary key,
  name text not null
);
insert into public.kr_holidays (day, name) values
  ('2026-12-25', '성탄절'),
  ('2027-01-01', '신정'),
  ('2027-02-06', '설날 연휴'), ('2027-02-07', '설날'), ('2027-02-08', '설날 연휴'), ('2027-02-09', '설날 대체공휴일'),
  ('2027-03-01', '삼일절'),
  ('2027-05-01', '노동절'), ('2027-05-03', '노동절 대체공휴일'),
  ('2027-05-05', '어린이날'),
  ('2027-05-13', '부처님오신날'),
  ('2027-06-06', '현충일'),
  ('2027-07-17', '제헌절'), ('2027-07-19', '제헌절 대체공휴일'),
  ('2027-08-15', '광복절'), ('2027-08-16', '광복절 대체공휴일'),
  ('2027-09-14', '추석 연휴'), ('2027-09-15', '추석'), ('2027-09-16', '추석 연휴'),
  ('2027-10-03', '개천절'), ('2027-10-04', '개천절 대체공휴일'),
  ('2027-10-09', '한글날'), ('2027-10-11', '한글날 대체공휴일'),
  ('2027-12-25', '성탄절'), ('2027-12-27', '성탄절 대체공휴일');

-- 8. 접근 권한
alter table public.app_settings          enable row level security;
alter table public.diary_photos          enable row level security;
alter table public.subscriptions         enable row level security;
alter table public.subscription_payments enable row level security;
alter table public.payment_events        enable row level security;
alter table public.ai_corrections        enable row level security;
alter table public.newsletter_issues     enable row level security;
alter table public.kr_holidays           enable row level security;

revoke all on public.app_settings, public.diary_photos, public.subscriptions, public.subscription_payments,
  public.payment_events, public.ai_corrections, public.newsletter_issues, public.kr_holidays
  from anon, authenticated;
grant select on public.app_settings, public.subscriptions, public.ai_corrections to authenticated;
grant select, insert, delete on public.diary_photos to authenticated;
grant select, insert, update, delete on public.newsletter_issues to authenticated;

create policy settings_read on public.app_settings for select to authenticated using (true);

-- 사진은 본인만. 멘토도 볼 수 없어요
create policy photos_owner_select on public.diary_photos for select to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid()));
create policy photos_owner_insert on public.diary_photos for insert to authenticated
  with check (
    path like 'r2:' || auth.uid()::text || '/%'
    and exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid())
  );
create policy photos_owner_delete on public.diary_photos for delete to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid()));
create policy photos_block_deletion_pending on public.diary_photos as restrictive for all to authenticated
  using (not public.is_deletion_pending()) with check (not public.is_deletion_pending());

create policy subscriptions_owner_select on public.subscriptions for select to authenticated
  using (member_id = auth.uid() or public.is_operator());
create policy ai_owner_select on public.ai_corrections for select to authenticated
  using (member_id = auth.uid() and not public.is_deletion_pending());

create policy newsletter_read on public.newsletter_issues for select to authenticated
  using (published_at <= now() and (is_sample or public.is_paid() or public.is_leader()));
create policy newsletter_operator on public.newsletter_issues for all to authenticated
  using (public.is_operator()) with check (public.is_operator());

revoke execute on function
  public.is_operator(), public.record_my_consent(text, text, boolean), public.setting_int(text),
  public.member_today(uuid), public.is_paid_member(uuid), public.is_paid(), public.clear_deleted_diary_ai(),
  public.start_ai_correction(uuid, uuid), public.finish_ai_correction(uuid, jsonb)
  from public, anon, authenticated;
grant execute on function
  public.is_operator(), public.record_my_consent(text, text, boolean), public.is_paid() to authenticated;
grant execute on function
  public.start_ai_correction(uuid, uuid), public.finish_ai_correction(uuid, jsonb),
  public.is_paid_member(uuid) to service_role;

commit;
