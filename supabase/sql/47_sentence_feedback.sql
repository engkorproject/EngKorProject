-- 47_sentence_feedback: 문장별 멘토 피드백, 결제 주기 쿠폰, AI 동의와 나이, 오늘의 주제, 옛 멘토 권한 삭제
-- 새 요청/답변/구독 표에 데이터가 있으면 멈추고 아무것도 바꾸지 않아요. 회원과 일기는 지우지 않아요.
begin;

do $$
begin
  if exists (select 1 from public.feedback_requests) or exists (select 1 from public.mentor_feedback)
     or exists (select 1 from public.subscriptions) then
    raise exception 'NOT_EMPTY: 요청, 답변, 구독 데이터가 있어서 멈췄어요';
  end if;
end $$;

-- 1. 설정값
delete from public.app_settings where key = 'first_month_coupons';
update public.app_settings set note = '결제할 때마다 주는 쿠폰 수. 다음 결제일까지 쓸 수 있고 이월되지 않아요'
where key = 'monthly_coupons';
insert into public.app_settings (key, value, note) values
  ('signup_min_age', '14', '가입할 수 있는 나이(만)'),
  ('ai_min_age',     '19', 'AI 교정을 쓸 수 있는 나이(만)');

-- 2. 구독: 가입 당시 가격 (나중에 가격을 올려도 기존 회원은 그대로 두기 위해)
alter table public.subscriptions
  add column price    numeric(10, 2) not null check (price >= 0),
  add column currency text not null default 'USD';

-- 3. 쿠폰: 달력의 달 대신 결제 주기(current_period_start ~ current_period_end)로 세요
--    따로 적어 두지 않고 요청 기록으로 계산해서, 취소와 기한 넘김은 저절로 돌아와요
drop function public.my_coupons();
drop function public.coupon_status(uuid);
drop table public.coupon_grants;
drop index public.feedback_requests_member_month;
alter table public.feedback_requests drop column coupon_month;
create index feedback_requests_member_time on public.feedback_requests (member_id, requested_at);

create function public.coupon_status(p_member uuid)
returns table (paid boolean, total integer, remaining integer, period_end timestamptz, renews boolean)
language plpgsql stable security definer set search_path = public as $$
declare
  v_sub   public.subscriptions%rowtype;
  v_total integer;
  v_used  integer;
begin
  select * into v_sub from public.subscriptions s
  where s.member_id = p_member and s.status <> 'expired' and s.current_period_end > now();
  if not found then
    return query select false, 0, 0, null::timestamptz, false;
    return;
  end if;
  -- 지난 주기에 한 요청을 이번 주기에 멘토가 놓쳤으면 1장 더 줘요
  select public.setting_int('monthly_coupons') + count(*)::integer into v_total
  from public.feedback_requests r
  where r.member_id = p_member and r.status = 'missed'
    and r.requested_at < v_sub.current_period_start and r.closed_at >= v_sub.current_period_start;
  select count(*)::integer into v_used from public.feedback_requests r
  where r.member_id = p_member and r.status in ('waiting', 'answered')
    and r.requested_at >= v_sub.current_period_start;
  return query select true, v_total, greatest(v_total - v_used, 0), v_sub.current_period_end, v_sub.status = 'active';
end $$;

create function public.my_coupons()
returns table (paid boolean, total integer, remaining integer, period_end timestamptz, renews boolean)
language sql stable security definer set search_path = public as $$
  select * from public.coupon_status(auth.uid());
$$;

create or replace function public.request_mentor_feedback(p_diary uuid, p_question text default null)
returns table (request_id uuid, due_at timestamptz, coupons_remaining integer)
language plpgsql security definer set search_path = public as $$
declare
  v_uid    uuid := auth.uid();
  v_q      text := nullif(btrim(p_question), '');
  v_diary  public.diaries%rowtype;
  v_coupon record;
  v_id     uuid;
  v_due    timestamptz;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if public.is_deletion_pending() then raise exception 'ACCOUNT_DELETION_PENDING'; end if;
  perform pg_advisory_xact_lock(hashtextextended('coupon:' || v_uid::text, 0));

  select * into v_diary from public.diaries d where d.id = p_diary and d.member_id = v_uid;
  if not found then raise exception 'DIARY_NOT_FOUND'; end if;
  if char_length(v_q) > public.setting_int('question_max_chars') then raise exception 'QUESTION_TOO_LONG'; end if;

  select * into v_coupon from public.coupon_status(v_uid);
  if not v_coupon.paid then raise exception 'PAID_ONLY'; end if;
  if exists (select 1 from public.feedback_requests r
             where r.diary_id = p_diary and r.status in ('waiting', 'answered')) then
    raise exception 'ALREADY_REQUESTED';
  end if;
  if v_coupon.remaining < 1 then raise exception 'NO_COUPONS_LEFT'; end if;

  v_due := public.feedback_due_at(now());
  insert into public.feedback_requests (member_id, diary_id, mentor_id, entry_date, entry_body, question, due_at)
  values (v_uid, p_diary, public.pick_mentor(), v_diary.date, v_diary.body, v_q, v_due)
  returning id into v_id;
  return query select v_id, v_due, v_coupon.remaining - 1;
end $$;

create or replace function public.expire_overdue_requests() returns integer
language plpgsql security definer set search_path = public as $$
declare v_count integer;
begin
  update public.feedback_requests set status = 'missed', closed_at = now()
  where status = 'waiting' and due_at < now();
  get diagnostics v_count = row_count;
  return v_count;
end $$;

-- 4. 멘토 피드백: 질문 답변 + 문장별 교정 + 총평
-- 문장 나누기는 여기서만 해요. 줄바꿈, 또는 마침표/물음표/느낌표/말줄임표 뒤의 띄어쓰기에서 나눠요
create function public.split_sentences(p_body text) returns text[]
language sql immutable set search_path = public as $$
  select coalesce(array_agg(btrim(s) order by n), '{}')
  from regexp_split_to_table(
         regexp_replace(p_body, '([.!?。！？…~]["''”’)]*)[ \t]+', E'\\1\n', 'g'), '[\r\n]+'
       ) with ordinality as x(s, n)
  where btrim(s) <> '';
$$;

alter table public.mentor_feedback
  drop column body,
  add column answer    text check (char_length(answer) <= 3000),
  add column sentences jsonb not null check (jsonb_typeof(sentences) = 'array'),
  add column overall   text not null check (char_length(btrim(overall)) > 0 and char_length(overall) <= 3000);

drop function public.my_mentor_requests();
create function public.my_mentor_requests()
returns table (request_id uuid, learner_name text, learner_timezone text, entry_date date, entry_body text,
               sentences text[], question text, requested_at timestamptz, due_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, coalesce(p.nickname, 'Learner'), p.timezone, r.entry_date, r.entry_body,
         public.split_sentences(r.entry_body), r.question, r.requested_at, r.due_at
  from public.feedback_requests r join public.profiles p on p.id = r.member_id
  where public.is_leader() and r.mentor_id = auth.uid() and r.status = 'waiting'
  order by r.due_at;
$$;

-- p_sentences: 문장 순서대로 [{"status":"natural","comment":"..."}, {"status":"fix","corrected":"...","comment":"..."}]
-- 원문은 받지 않고 요청에 복사해 둔 글에서 가져와요
drop function public.send_mentor_feedback(uuid, text);
create function public.send_mentor_feedback(p_request uuid, p_answer text, p_sentences jsonb, p_overall text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_request   public.feedback_requests%rowtype;
  v_originals text[];
  v_answer    text  := nullif(btrim(p_answer), '');
  v_overall   text  := nullif(btrim(p_overall), '');
  v_out       jsonb := '[]'::jsonb;
  v_item      jsonb;
  v_status    text;
  v_corrected text;
  v_comment   text;
begin
  if not public.is_leader() then raise exception 'MENTORS_ONLY'; end if;
  select * into v_request from public.feedback_requests
  where id = p_request and mentor_id = auth.uid() and status = 'waiting' for update;
  if not found then raise exception 'REQUEST_NOT_OPEN'; end if;

  if v_request.question is not null and v_answer is null then raise exception 'ANSWER_REQUIRED'; end if;
  if v_overall is null then raise exception 'OVERALL_REQUIRED'; end if;
  if char_length(v_answer) > 3000 or char_length(v_overall) > 3000 then raise exception 'FEEDBACK_TOO_LONG'; end if;

  v_originals := public.split_sentences(v_request.entry_body);
  if jsonb_typeof(p_sentences) is distinct from 'array'
     or jsonb_array_length(p_sentences) <> cardinality(v_originals) then
    raise exception 'SENTENCES_MISMATCH';
  end if;
  for i in 1 .. cardinality(v_originals) loop
    v_item      := p_sentences -> (i - 1);
    v_status    := v_item ->> 'status';
    v_corrected := nullif(btrim(v_item ->> 'corrected'), '');
    v_comment   := nullif(btrim(v_item ->> 'comment'), '');
    if v_status is null or v_status not in ('natural', 'fix') then raise exception 'SENTENCE_STATUS_REQUIRED'; end if;
    if v_comment is null then raise exception 'COMMENT_REQUIRED'; end if;
    if v_status = 'fix' and v_corrected is null then raise exception 'CORRECTION_REQUIRED'; end if;
    if char_length(v_corrected) > 5000 or char_length(v_comment) > 1500 then raise exception 'FEEDBACK_TOO_LONG'; end if;
    v_out := v_out || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'no', i, 'original', v_originals[i], 'status', v_status,
      'corrected', case when v_status = 'fix' then v_corrected end, 'comment', v_comment)));
  end loop;

  update public.feedback_requests set status = 'answered', closed_at = now() where id = p_request;
  insert into public.mentor_feedback (request_id, mentor_id, mentor_name, answer, sentences, overall)
  select p_request, id, coalesce(nickname, name), v_answer, v_out, v_overall
  from public.profiles where id = auth.uid();
end $$;

-- 5. 동의: 가입 동의와 AI 동의를 따로 받아요
create function public.member_age(p_member uuid) returns integer
language sql stable security definer set search_path = public as $$
  select extract(year from age(public.member_today(p_member), p.birthdate))::integer
  from public.profiles p where p.id = p_member;
$$;

drop function public.record_my_consent(text, text, boolean);
-- 가입: 약관, 개인정보, 생년월일. 이미 저장된 생년월일은 바꾸지 않아요
create function public.record_my_consent(p_terms_version text, p_privacy_version text, p_birthdate date default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if nullif(btrim(p_terms_version), '') is null or nullif(btrim(p_privacy_version), '') is null then
    raise exception 'CONSENT_REQUIRED';
  end if;
  update public.profiles set
    birthdate = coalesce(birthdate, p_birthdate),
    terms_version = p_terms_version, terms_agreed_at = now(),
    privacy_version = p_privacy_version, privacy_agreed_at = now()
  where id = auth.uid();
  if public.member_age(auth.uid()) is null then raise exception 'BIRTHDATE_REQUIRED'; end if;
  if public.member_age(auth.uid()) < public.setting_int('signup_min_age') then raise exception 'UNDER_AGE'; end if;
end $$;

-- AI 버튼을 처음 누를 때 true, 계정 화면에서 철회하면 false
create function public.set_my_ai_consent(p_agree boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if p_agree and coalesce(public.member_age(auth.uid()), 0) < public.setting_int('ai_min_age') then
    raise exception 'AI_AGE_LIMIT';
  end if;
  update public.profiles set ai_consent_at = case when p_agree then coalesce(ai_consent_at, now()) end
  where id = auth.uid();
end $$;

create or replace function public.start_ai_correction(p_member uuid, p_diary uuid)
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
  if coalesce(public.member_age(p_member), 0) < public.setting_int('ai_min_age') then
    raise exception 'AI_AGE_LIMIT';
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

-- 6. 오늘의 주제: Table Editor에서 줄을 추가하면 돼요. active를 false로 바꾸면 숨겨져요
create table public.journal_topics (
  id         uuid primary key default gen_random_uuid(),
  ko         text not null unique check (char_length(btrim(ko)) > 0),
  en         text not null check (char_length(btrim(en)) > 0),
  active     boolean not null default true,
  created_at timestamptz not null default now()
);
insert into public.journal_topics (ko, en) values
  ('오늘 뭐가 제일 좋았어요?', 'What was the best part of your day?'),
  ('오늘 뭐 먹었어요?',       'What did you eat today?'),
  ('요즘 뭐에 빠져 있어요?',   'What are you into these days?');
alter table public.journal_topics enable row level security;
revoke all on public.journal_topics from anon, authenticated;
grant select on public.journal_topics to authenticated;
create policy topics_read on public.journal_topics for select to authenticated using (active);

-- 7. 일기 삭제: 사진 파일까지 함께 지우도록 서버 함수 media로만 지워요
revoke delete on public.diaries from authenticated;

-- 8. 옛 멘토 권한 삭제: 회원 이름과 이메일, 담당 회원의 일기, 옛 과제와 신청서를 볼 수 없어요
do $$
declare p record;
begin
  for p in
    select policyname, tablename from pg_policies
    where schemaname = 'public'
      and tablename in ('profiles', 'diaries', 'submissions', 'weekly_feedback', 'applications')
      and (coalesce(qual, '') || coalesce(with_check, '')) ~ '(is_leader|is_assigned_mentor)\('
  loop
    execute format('drop policy %I on public.%I', p.policyname, p.tablename);
  end loop;
end $$;
drop function if exists public.set_assigned_leader(uuid, uuid);
drop function public.claim_member(uuid);
drop function public.is_assigned_mentor(uuid);

-- 9. 함수 권한
revoke execute on function
  public.coupon_status(uuid), public.my_coupons(), public.split_sentences(text), public.my_mentor_requests(),
  public.send_mentor_feedback(uuid, text, jsonb, text), public.member_age(uuid),
  public.record_my_consent(text, text, date), public.set_my_ai_consent(boolean)
  from public, anon, authenticated;
grant execute on function
  public.my_coupons(), public.my_mentor_requests(), public.send_mentor_feedback(uuid, text, jsonb, text),
  public.record_my_consent(text, text, date), public.set_my_ai_consent(boolean) to authenticated;

commit;
