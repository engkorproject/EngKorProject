-- 43_diary_storage: 글 일기 저장 구조와 접근 권한
-- 열람: 작성자 본인 + 담당 멘토(profiles.assigned_leader_id)만.
-- 새 표만 추가한다. 기존 submissions, applications 등은 바꾸지 않는다.

begin;

-- 1. 일기: 회원당 하루 한 편
create table public.diaries (
  id          uuid primary key default gen_random_uuid(),
  member_id   uuid not null references public.profiles(id) on delete cascade,
  date        date not null,
  body        text not null check (char_length(btrim(body)) > 0 and char_length(body) <= 5000),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (member_id, date)
);

-- 2. 멘토 피드백 요청: 일기 한 편에 한 번
create table public.feedback_requests (
  diary_id      uuid primary key references public.diaries(id) on delete cascade,
  requested_at  timestamptz not null default now()
);

-- 3. 멘토 답변: sent_at이 비어 있으면 임시 저장 (회원에게 안 보임)
create table public.mentor_feedback (
  diary_id    uuid primary key references public.diaries(id) on delete cascade,
  mentor_id   uuid references public.profiles(id) on delete set null,
  body        text not null default '' check (char_length(body) <= 5000),
  audio       jsonb not null default '[]'::jsonb
              check (jsonb_typeof(audio) = 'array' and jsonb_array_length(audio) <= 3),
  sent_at     timestamptz,
  seen_at     timestamptz,
  updated_at  timestamptz not null default now()
);

create function public.touch_updated_at() returns trigger
language plpgsql set search_path = public as $$
begin
  new.updated_at := now();
  return new;
end $$;

create trigger diaries_touch before update on public.diaries
  for each row execute function public.touch_updated_at();
create trigger mentor_feedback_touch before update on public.mentor_feedback
  for each row execute function public.touch_updated_at();

-- 4. 내가 이 회원의 담당 멘토인가 (탈퇴 신청한 회원은 제외)
create function public.is_assigned_mentor(p_member uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_leader() and exists (
    select 1 from public.profiles
    where id = p_member
      and assigned_leader_id = auth.uid()
      and deletion_requested_at is null
  );
$$;

create function public.is_deletion_pending() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and deletion_requested_at is not null
  );
$$;

-- 5. 접근 권한
alter table public.diaries           enable row level security;
alter table public.feedback_requests enable row level security;
alter table public.mentor_feedback   enable row level security;

revoke all on public.diaries, public.feedback_requests, public.mentor_feedback from anon, authenticated;
grant select, insert, update, delete on public.diaries to authenticated;
grant select, insert, delete          on public.feedback_requests to authenticated;
grant select, insert, update, delete  on public.mentor_feedback to authenticated;

create policy diaries_owner_select on public.diaries for select to authenticated
  using (member_id = auth.uid());
create policy diaries_owner_insert on public.diaries for insert to authenticated
  with check (member_id = auth.uid() and date <= current_date + 1);
create policy diaries_owner_update on public.diaries for update to authenticated
  using (member_id = auth.uid())
  with check (member_id = auth.uid() and date <= current_date + 1);
create policy diaries_owner_delete on public.diaries for delete to authenticated
  using (member_id = auth.uid());
create policy diaries_mentor_select on public.diaries for select to authenticated
  using (public.is_assigned_mentor(member_id));
create policy diaries_block_deletion_pending on public.diaries as restrictive for all to authenticated
  using (not public.is_deletion_pending())
  with check (not public.is_deletion_pending());

create policy requests_owner_select on public.feedback_requests for select to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid()));
create policy requests_owner_insert on public.feedback_requests for insert to authenticated
  with check (exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid()));
create policy requests_owner_cancel on public.feedback_requests for delete to authenticated
  using (
    exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid())
    and not exists (select 1 from public.mentor_feedback f
                    where f.diary_id = feedback_requests.diary_id and f.sent_at is not null)
  );
create policy requests_mentor_select on public.feedback_requests for select to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and public.is_assigned_mentor(d.member_id)));
create policy requests_block_deletion_pending on public.feedback_requests as restrictive for all to authenticated
  using (not public.is_deletion_pending())
  with check (not public.is_deletion_pending());

create policy feedback_owner_select on public.mentor_feedback for select to authenticated
  using (
    sent_at is not null
    and exists (select 1 from public.diaries d where d.id = diary_id and d.member_id = auth.uid())
  );
create policy feedback_mentor_select on public.mentor_feedback for select to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and public.is_assigned_mentor(d.member_id)));
create policy feedback_mentor_insert on public.mentor_feedback for insert to authenticated
  with check (
    mentor_id = auth.uid()
    and exists (select 1 from public.diaries d where d.id = diary_id and public.is_assigned_mentor(d.member_id))
  );
create policy feedback_mentor_update on public.mentor_feedback for update to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and public.is_assigned_mentor(d.member_id)))
  with check (
    mentor_id = auth.uid()
    and exists (select 1 from public.diaries d where d.id = diary_id and public.is_assigned_mentor(d.member_id))
  );
create policy feedback_mentor_delete on public.mentor_feedback for delete to authenticated
  using (exists (select 1 from public.diaries d where d.id = diary_id and public.is_assigned_mentor(d.member_id)));
create policy feedback_block_deletion_pending on public.mentor_feedback as restrictive for all to authenticated
  using (not public.is_deletion_pending())
  with check (not public.is_deletion_pending());

-- 6. 회원: 받은 피드백을 읽음으로 표시
create function public.mark_feedback_seen(p_diary uuid) returns void
language sql security definer set search_path = public as $$
  update public.mentor_feedback f set seen_at = now()
  where f.diary_id = p_diary
    and f.sent_at is not null
    and f.seen_at is null
    and not public.is_deletion_pending()
    and exists (select 1 from public.diaries d where d.id = f.diary_id and d.member_id = auth.uid());
$$;

-- 7. 멘토: 담당이 없는 회원의 요청 목록 (닉네임과 날짜만, 본문 없음)
create function public.list_unassigned_requests()
returns table (member_id uuid, member_name text, diary_date date, requested_at timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, coalesce(p.nickname, p.name), d.date, r.requested_at
  from public.feedback_requests r
  join public.diaries d on d.id = r.diary_id
  join public.profiles p on p.id = d.member_id
  where public.is_leader()
    and p.role = 'member'
    and p.assigned_leader_id is null
    and p.deletion_requested_at is null
  order by r.requested_at;
$$;

-- 8. 멘토: 담당 없는 회원을 내 담당으로 (이미 담당이 있으면 false)
create function public.claim_member(p_member uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_leader() then
    raise exception 'NOT_LEADER';
  end if;
  update public.profiles set assigned_leader_id = auth.uid()
  where id = p_member and role = 'member'
    and assigned_leader_id is null and deletion_requested_at is null;
  return found;
end $$;

revoke execute on function
  public.is_assigned_mentor(uuid), public.is_deletion_pending(), public.mark_feedback_seen(uuid),
  public.list_unassigned_requests(), public.claim_member(uuid), public.touch_updated_at()
  from public, anon;
grant execute on function
  public.is_assigned_mentor(uuid), public.is_deletion_pending(), public.mark_feedback_seen(uuid),
  public.list_unassigned_requests(), public.claim_member(uuid)
  to authenticated;

commit;
