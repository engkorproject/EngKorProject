-- 48_paypal_subscriptions: PayPal 월 구독을 저장하는 함수와 설정값
-- 회원, 일기, 기존 표의 데이터는 지우거나 바꾸지 않아요.
begin;

-- 1. 설정값: 결제는 꺼진 채로 시작해요. 시험하거나 열 때 payments_open을 on으로 바꿔요
insert into public.app_settings (key, value, note) values
  ('payments_open', 'off', '유료 구독 받기: on이면 열림, off면 닫힘. 이미 구독한 회원의 갱신과 해지는 계속 돼요');
update public.app_settings
set note = '유료 월 가격(달러). 바꾸면 새로 구독하는 회원부터 이 가격으로 결제돼요. 기존 회원은 가입 당시 가격 그대로예요'
where key = 'price_usd';

-- 2. 지금 유료인 구독인가
-- PayPal이 갱신일에 결제를 처리하는 몇 시간 동안 끊기지 않게, 정상 구독은 결제일 뒤로 이틀을 더 기다려요
create function public.subscription_open(s public.subscriptions) returns boolean
language sql stable set search_path = public as $$
  select s.status <> 'expired'
     and s.current_period_end + case when s.status = 'active' then interval '2 days' else interval '0' end > now();
$$;

create or replace function public.is_paid_member(p_member uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.subscriptions s where s.member_id = p_member and public.subscription_open(s));
$$;

create or replace function public.coupon_status(p_member uuid)
returns table (paid boolean, total integer, remaining integer, period_end timestamptz, renews boolean)
language plpgsql stable security definer set search_path = public as $$
declare
  v_sub   public.subscriptions%rowtype;
  v_total integer;
  v_used  integer;
begin
  select * into v_sub from public.subscriptions s
  where s.member_id = p_member and public.subscription_open(s);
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

-- 3. PayPal에서 방금 읽은 구독 상태를 저장해요 (서버 함수 paypal만 불러요)
-- p_state: active(정상) / payment_failed(결제 실패) / ended(해지되거나 끝남)
-- p_paid_at: 마지막으로 결제에 성공한 시각. 같은 내용을 여러 번 보내도 결과가 같아요
create function public.apply_paypal_subscription(
  p_member uuid, p_subscription text, p_state text,
  p_price numeric, p_currency text, p_paid_at timestamptz, p_next_billing timestamptz
) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_row    public.subscriptions%rowtype;
  v_end    timestamptz;
  v_status text;
begin
  if p_state not in ('active', 'payment_failed', 'ended') then raise exception 'INVALID_STATE'; end if;
  if not exists (select 1 from public.profiles where id = p_member) then return 'NO_MEMBER'; end if;
  perform pg_advisory_xact_lock(hashtextextended('subscription:' || p_member::text, 0));

  -- 다음 결제일이 이상하면 결제일부터 한 달로 계산해요
  v_end := case when p_next_billing between p_paid_at + interval '1 day' and p_paid_at + interval '40 days'
                then p_next_billing else p_paid_at + interval '1 month' end;

  select * into v_row from public.subscriptions
  where provider = 'paypal' and provider_subscription_id = p_subscription for update;

  if not found then
    if p_paid_at is null then return 'NOT_PAID'; end if;
    update public.subscriptions set status = 'expired'
    where member_id = p_member and status = 'cancel_scheduled' and current_period_end <= now();
    if exists (select 1 from public.subscriptions where member_id = p_member and status <> 'expired') then
      return 'DUPLICATE';
    end if;
    v_status := case when p_state <> 'ended' then p_state when v_end > now() then 'cancel_scheduled' else 'expired' end;
    insert into public.subscriptions
      (member_id, provider, provider_subscription_id, status, started_at, current_period_start, current_period_end, price, currency)
    values (p_member, 'paypal', p_subscription, v_status, p_paid_at, p_paid_at, v_end, p_price, p_currency);
    return v_status;
  end if;

  if v_row.member_id <> p_member then raise exception 'MEMBER_MISMATCH'; end if;
  if v_row.status = 'expired' then return 'expired'; end if; -- 환불했거나 끝난 구독은 다시 살아나지 않아요

  -- 새로 결제됐을 때만 기간을 옮겨요 (쿠폰도 이때 새로 채워져요)
  if p_paid_at > v_row.current_period_start + interval '1 day' then
    v_row.current_period_start := p_paid_at;
    v_row.current_period_end := v_end;
  end if;
  v_status := case when p_state <> 'ended' then p_state
                   when v_row.current_period_end > now() then 'cancel_scheduled' else 'expired' end;
  update public.subscriptions set status = v_status,
    current_period_start = v_row.current_period_start, current_period_end = v_row.current_period_end
  where id = v_row.id;
  return v_status;
end $$;

-- 4. 결제를 전액 환불했을 때: 환불을 기록하고, 이번 기간 결제였으면 유료를 바로 끝내요
-- 돌려주는 값: 끝낸 구독의 PayPal ID. 끝낼 것이 없으면 null
create function public.refund_paypal_payment(p_payment text, p_refunded_at timestamptz) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_pay public.subscription_payments%rowtype;
  v_sub text;
begin
  update public.subscription_payments set refunded_at = coalesce(refunded_at, p_refunded_at)
  where provider = 'paypal' and provider_payment_id = p_payment returning * into v_pay;
  if not found then raise exception 'PAYMENT_NOT_FOUND'; end if;
  update public.subscriptions set status = 'expired'
  where provider = 'paypal' and provider_subscription_id = v_pay.provider_subscription_id
    and v_pay.paid_at >= current_period_start - interval '1 day'
  returning provider_subscription_id into v_sub;
  return v_sub;
end $$;

-- 5. 권한: 저장 함수는 서버만 불러요
revoke execute on function
  public.subscription_open(public.subscriptions), public.is_paid_member(uuid), public.coupon_status(uuid),
  public.apply_paypal_subscription(uuid, text, text, numeric, text, timestamptz, timestamptz),
  public.refund_paypal_payment(text, timestamptz)
  from public, anon, authenticated;
grant execute on function
  public.is_paid_member(uuid),
  public.apply_paypal_subscription(uuid, text, text, numeric, text, timestamptz, timestamptz),
  public.refund_paypal_payment(text, timestamptz)
  to service_role;
grant select, insert, update on public.subscriptions, public.subscription_payments, public.payment_events to service_role;
grant select, insert on public.app_settings to service_role;

commit;

-- 확인: 네 줄이 모두 true여야 해요
select '1 결제는 꺼진 상태' as item, (select value from public.app_settings where key = 'payments_open') = 'off' as ok
union all select '2 저장 함수는 서버만', not has_function_privilege('authenticated', 'public.apply_paypal_subscription(uuid, text, text, numeric, text, timestamptz, timestamptz)', 'execute')
union all select '3 환불 함수는 서버만', not has_function_privilege('authenticated', 'public.refund_paypal_payment(text, timestamptz)', 'execute')
union all select '4 회원은 구독을 직접 못 바꿈', not has_table_privilege('authenticated', 'public.subscriptions', 'insert, update, delete')
order by 1;
