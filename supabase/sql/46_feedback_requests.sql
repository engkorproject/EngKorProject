-- 46_feedback_requests: 멘토 피드백 요청, 쿠폰, 순서 배정, 답변
-- 비어 있는 옛 요청/답변 표를 새 구조로 바꿔요. 데이터가 있으면 멈추고 아무것도 바꾸지 않아요.
begin;

do $$
begin
  if exists (select 1 from public.feedback_requests) or exists (select 1 from public.mentor_feedback) then
    raise exception 'NOT_EMPTY: 요청이나 답변 데이터가 있어서 멈췄어요';
  end if;
end $$;

drop function public.list_unassigned_requests();
drop function public.mark_feedback_seen(uuid);
drop table public.mentor_feedback, public.feedback_requests;

-- 1. 멘토 배정 설정: 쉬는 멘토는 accepting을 false로 바꿔요
create table public.mentor_settings (
  mentor_id        uuid primary key references public.profiles(id) on delete cascade,
  accepting        boolean not null default true,
  last_assigned_at timestamptz
);
insert into public.mentor_settings (mentor_id)
  select id from public.profiles where role = 'leader' and deletion_requested_at is null;

-- 2. 요청: 요청한 순간의 글을 복사해 둬요 (사진은 넣지 않아요)
create table public.feedback_requests (
  id                 uuid primary key default gen_random_uuid(),
  member_id          uuid not null references public.profiles(id) on delete cascade,
  diary_id           uuid references public.diaries(id) on delete set null,
  mentor_id          uuid references public.profiles(id) on delete set null,
  entry_date         date not null,
  entry_body         text,
  question           text check (char_length(question) <= 300),
  status             text not null default 'waiting' check (status in ('waiting', 'answered', 'canceled', 'missed')),
  coupon_month       date not null,
  requested_at       timestamptz not null default now(),
  due_at             timestamptz not null,
  closed_at          timestamptz,
  mentor_notified_at timestamptz
);
create unique index feedback_requests_one_per_diary on public.feedback_requests (diary_id)
  where status in ('waiting', 'answered');
create index feedback_requests_member_month on public.feedback_requests (member_id, coupon_month);
create index feedback_requests_mentor_due on public.feedback_requests (mentor_id, due_at) where status = 'waiting';

-- 3. 답변: 요청 한 건에 하나
create table public.mentor_feedback (
  request_id         uuid primary key references public.feedback_requests(id) on delete cascade,
  mentor_id          uuid references public.profiles(id) on delete set null,
  mentor_name        text not null,
  body               text not null check (char_length(btrim(body)) > 0 and char_length(body) <= 5000),
  sent_at            timestamptz not null default now(),
  seen_at            timestamptz,
  member_notified_at timestamptz
);

-- 4. 추가 쿠폰: 지난달 요청이 기한을 넘기면 이번 달 쿠폰으로 1장 줘요
create table public.coupon_grants (
  request_id uuid primary key references public.feedback_requests(id) on delete cascade,
  member_id  uuid not null references public.profiles(id) on delete cascade,
  month      date not null,
  created_at timestamptz not null default now()
);

-- 5. 일기를 지우면: 답변 대기 중이면 취소, 글과 질문과 답변은 지우고 쿠폰 사용 기록만 남겨요
create function public.clear_deleted_diary_request() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.diary_id is not null and new.diary_id is null then
    if new.status = 'waiting' then
      new.status := 'canceled';
      new.closed_at := now();
    end if;
    new.entry_body := null;
    new.question := null;
    delete from public.mentor_feedback where request_id = new.id;
  end if;
  return new;
end $$;
create trigger feedback_requests_clear before update of diary_id on public.feedback_requests
  for each row execute function public.clear_deleted_diary_request();

-- 계정 삭제를 신청하면 대기 중인 요청을 자동으로 취소해요
create function public.cancel_requests_on_deletion() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.deletion_requested_at is null and new.deletion_requested_at is not null then
    update public.feedback_requests set status = 'canceled', closed_at = now()
    where member_id = new.id and status = 'waiting';
  end if;
  return new;
end $$;
create trigger cancel_requests_on_deletion after update of deletion_requested_at on public.profiles
  for each row execute function public.cancel_requests_on_deletion();

-- 6. 답변 기한: 주말과 공휴일을 뺀 48시간. 쉬는 날 요청하면 다음 영업일 0시(한국 시각)부터 세요
create function public.feedback_due_at(p_from timestamptz) returns timestamptz
language plpgsql stable security definer set search_path = public as $$
declare
  t      timestamp := p_from at time zone 'Asia/Seoul';
  v_left interval  := make_interval(hours => public.setting_int('reply_hours'));
  v_next timestamp;
begin
  loop
    v_next := date_trunc('day', t) + interval '1 day';
    if extract(isodow from t) < 6 and not exists (select 1 from public.kr_holidays where day = t::date) then
      if v_left <= v_next - t then
        return (t + v_left) at time zone 'Asia/Seoul';
      end if;
      v_left := v_left - (v_next - t);
    end if;
    t := v_next;
  end loop;
end $$;

-- 7. 배정: 마지막으로 배정된 지 가장 오래된 멘토. 그래서 한 명씩 돌아가요
create function public.pick_mentor() returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended('pick_mentor', 0));
  select m.mentor_id into v_id
  from public.mentor_settings m join public.profiles p on p.id = m.mentor_id
  where m.accepting and p.role = 'leader' and p.deletion_requested_at is null
  order by m.last_assigned_at nulls first, m.mentor_id
  limit 1;
  if v_id is null then raise exception 'NO_MENTOR_AVAILABLE'; end if;
  update public.mentor_settings set last_assigned_at = clock_timestamp() where mentor_id = v_id;
  return v_id;
end $$;

-- 8. 이번 달 쿠폰
create function public.coupon_status(p_member uuid)
returns table (paid boolean, month date, total integer, remaining integer)
language plpgsql stable security definer set search_path = public as $$
declare
  v_month date := date_trunc('month', public.member_today(p_member))::date;
  v_start date;
  v_tz    text;
  v_total integer := 0;
  v_used  integer;
begin
  if public.is_paid_member(p_member) then
    select p.timezone into v_tz from public.profiles p where p.id = p_member;
    if v_tz is null or not exists (select 1 from pg_timezone_names where name = v_tz) then
      v_tz := 'Asia/Seoul';
    end if;
    select date_trunc('month', s.started_at at time zone v_tz)::date into v_start
    from public.subscriptions s where s.member_id = p_member and s.status <> 'expired';
    v_total := case when v_start = v_month
                    then coalesce(public.setting_int('first_month_coupons'), public.setting_int('monthly_coupons'))
                    else public.setting_int('monthly_coupons') end
             + (select count(*)::integer from public.coupon_grants g where g.member_id = p_member and g.month = v_month);
  end if;
  select count(*)::integer into v_used from public.feedback_requests r
  where r.member_id = p_member and r.coupon_month = v_month and r.status in ('waiting', 'answered');
  return query select public.is_paid_member(p_member), v_month, v_total, greatest(v_total - v_used, 0);
end $$;

create function public.my_coupons()
returns table (paid boolean, month date, total integer, remaining integer)
language sql stable security definer set search_path = public as $$
  select * from public.coupon_status(auth.uid());
$$;

-- 요청 확인 창에 보여줄 예상 기한
create function public.next_feedback_due() returns timestamptz
language sql stable security definer set search_path = public as $$
  select public.feedback_due_at(now());
$$;

-- 9. 회원: 요청하기
create function public.request_mentor_feedback(p_diary uuid, p_question text default null)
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
  insert into public.feedback_requests
    (member_id, diary_id, mentor_id, entry_date, entry_body, question, coupon_month, due_at)
  values
    (v_uid, p_diary, public.pick_mentor(), v_diary.date, v_diary.body, v_q, v_coupon.month, v_due)
  returning id into v_id;
  return query select v_id, v_due, v_coupon.remaining - 1;
end $$;

-- 10. 회원: 답변 전에 취소 (쿠폰은 자동으로 돌아와요)
create function public.cancel_feedback_request(p_request uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.feedback_requests set status = 'canceled', closed_at = now()
  where id = p_request and member_id = auth.uid() and status = 'waiting';
  if not found then raise exception 'CANNOT_CANCEL'; end if;
end $$;

-- 11. 멘토: 나에게 배정된 대기 중인 요청 (닉네임과 시간대만, 이메일과 실명 없음)
create function public.my_mentor_requests()
returns table (request_id uuid, learner_name text, learner_timezone text, entry_date date,
               entry_body text, question text, requested_at timestamptz, due_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, coalesce(p.nickname, 'Learner'), p.timezone, r.entry_date, r.entry_body, r.question,
         r.requested_at, r.due_at
  from public.feedback_requests r join public.profiles p on p.id = r.member_id
  where public.is_leader() and r.mentor_id = auth.uid() and r.status = 'waiting'
  order by r.due_at;
$$;

-- 12. 멘토: 답변 보내기
create function public.send_mentor_feedback(p_request uuid, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_leader() then raise exception 'MENTORS_ONLY'; end if;
  if nullif(btrim(p_body), '') is null then raise exception 'FEEDBACK_EMPTY'; end if;
  if char_length(p_body) > 5000 then raise exception 'FEEDBACK_TOO_LONG'; end if;
  update public.feedback_requests set status = 'answered', closed_at = now()
  where id = p_request and mentor_id = auth.uid() and status = 'waiting';
  if not found then raise exception 'REQUEST_NOT_OPEN'; end if;
  insert into public.mentor_feedback (request_id, mentor_id, mentor_name, body)
  select p_request, id, coalesce(nickname, name), p_body from public.profiles where id = auth.uid();
end $$;

-- 13. 회원: 읽음 표시
create function public.mark_feedback_seen(p_request uuid) returns void
language sql security definer set search_path = public as $$
  update public.mentor_feedback f set seen_at = now()
  where f.request_id = p_request and f.seen_at is null and not public.is_deletion_pending()
    and exists (select 1 from public.feedback_requests r where r.id = f.request_id and r.member_id = auth.uid());
$$;

-- 14. 기한을 넘긴 요청 처리 (매시간 5분에 실행)
create function public.expire_overdue_requests() returns integer
language plpgsql security definer set search_path = public as $$
declare v_count integer;
begin
  with missed as (
    update public.feedback_requests set status = 'missed', closed_at = now()
    where status = 'waiting' and due_at < now()
    returning id, member_id, coupon_month
  ), granted as (
    insert into public.coupon_grants (request_id, member_id, month)
    select m.id, m.member_id, date_trunc('month', public.member_today(m.member_id))::date
    from missed m
    where date_trunc('month', public.member_today(m.member_id))::date > m.coupon_month
    returning 1
  )
  select count(*)::integer into v_count from missed;
  return v_count;
end $$;
select cron.schedule('expire-overdue-requests', '5 * * * *', 'select public.expire_overdue_requests()');

-- 15. 접근 권한: 읽기만 열고, 쓰기는 위 함수로만
alter table public.mentor_settings   enable row level security;
alter table public.feedback_requests enable row level security;
alter table public.mentor_feedback   enable row level security;
alter table public.coupon_grants     enable row level security;
revoke all on public.mentor_settings, public.feedback_requests, public.mentor_feedback, public.coupon_grants
  from anon, authenticated;
grant select on public.feedback_requests, public.mentor_feedback to authenticated;

create policy requests_owner_select on public.feedback_requests for select to authenticated
  using (member_id = auth.uid() and not public.is_deletion_pending());
create policy requests_mentor_select on public.feedback_requests for select to authenticated
  using (public.is_leader() and mentor_id = auth.uid() and status in ('waiting', 'answered'));
create policy requests_operator_select on public.feedback_requests for select to authenticated
  using (public.is_operator());

-- 볼 수 있는 요청의 답변만 보여요 (위 규칙을 그대로 따라요)
create policy feedback_select on public.mentor_feedback for select to authenticated
  using (exists (select 1 from public.feedback_requests r where r.id = request_id));

revoke execute on function
  public.clear_deleted_diary_request(), public.cancel_requests_on_deletion(), public.feedback_due_at(timestamptz),
  public.pick_mentor(), public.coupon_status(uuid), public.my_coupons(), public.next_feedback_due(),
  public.request_mentor_feedback(uuid, text), public.cancel_feedback_request(uuid), public.my_mentor_requests(),
  public.send_mentor_feedback(uuid, text), public.mark_feedback_seen(uuid), public.expire_overdue_requests()
  from public, anon, authenticated;
grant execute on function
  public.my_coupons(), public.next_feedback_due(), public.request_mentor_feedback(uuid, text),
  public.cancel_feedback_request(uuid), public.my_mentor_requests(), public.send_mentor_feedback(uuid, text),
  public.mark_feedback_seen(uuid) to authenticated;

commit;
