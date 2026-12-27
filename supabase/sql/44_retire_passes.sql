-- 44_retire_passes
-- 이용권·결제·갱신 장치를 끄고, 옛 사진·녹음 과제는 담당 멘토만 보게 해요.
-- 회원 데이터, 표, 함수는 지우지 않아요.
begin;

-- 1) 갱신 메일과 매일 알림 예약 작업 끄기 (지우지 않고 비활성화)
select cron.alter_job(jobid, active := false)
from cron.job
where jobname in ('notify-renewal-daily', 'daily-reminder-hourly');

-- 2) 신청·결제 알림 웹훅 끄기
alter table public.applications disable trigger notify_beta_application;
alter table public.payment_records disable trigger notify_admin_payment;

-- 3) 새 이용권·체험을 만들 수 없게 하기
do $$
declare f regprocedure;
begin
  for f in
    select p.oid::regprocedure
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in ('start_free_trial', 'enroll_with_code', 'enroll_for_challenge_test')
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- 4) 순위표 닫기 (로그인 없이도 읽을 수 있었어요)
revoke all on public.leaderboard from public, anon, authenticated;

-- 5) 옛 과제: 모든 멘토 -> 담당 멘토만
drop policy if exists leader_select_all_submissions on public.submissions;
drop policy if exists leader_manage_all_submissions_feedback on public.submissions;
drop policy if exists assigned_mentor_manage_submissions on public.submissions;
create policy assigned_mentor_manage_submissions on public.submissions
  for all to authenticated
  using (public.is_assigned_mentor(member_id))
  with check (public.is_assigned_mentor(member_id));

commit;
