-- ============================================================
-- HANAHAYAN 자리 임대(헤어 의자 · 문신 독방) — Supabase 추가 스키마
-- 기존 bookings/customers/staff/settings 는 건드리지 않습니다.
-- Supabase Dashboard → SQL Editor 에 전체를 붙여넣고 [Run]
-- ============================================================

-- 1) 임대 예약·신청 (행당 1건, jsonb)
--    data 예시:
--    { kind: 'tattoo-bed'|'tattoo-room'|'hair-month'|'tattoo-bed-month'|'tattoo-room-month',
--      bed: '1'|'2'|'room', date:'2026-12-20', start:'13:00', end:'16:00', hours:3,
--      chairs:1, startDate:'2027-01-01', price:450,
--      name, phone, line, note, lang,
--      status: 'pending'|'confirmed'|'paid'|'cancelled',
--      terms_v:'v1-2026-12-14', agreed_at, created_at, staff_memo }
create table if not exists public.rentals (
  id          bigint primary key,
  data        jsonb  not null,
  updated_at  timestamptz not null default now()
);

drop trigger if exists trg_touch_rentals on public.rentals;
create trigger trg_touch_rentals before insert or update on public.rentals
  for each row execute function public.touch_updated_at();

alter table public.rentals enable row level security;

-- 직원(공유 로그인 계정)은 전부 읽기/쓰기
drop policy if exists "authenticated all" on public.rentals;
create policy "authenticated all" on public.rentals
  for all to authenticated using (true) with check (true);

-- 외부 아티스트(로그인 없음)는 '대기(pending)' 상태로, 수칙에 동의한 신청만 넣을 수 있음.
-- 읽기·수정·삭제는 불가 (다른 사람 이름·연락처가 보이지 않음)
drop policy if exists "anon insert pending" on public.rentals;
create policy "anon insert pending" on public.rentals
  for insert to anon
  with check (
    (data->>'status') = 'pending'
    and coalesce(data->>'terms_v','') <> ''
    and coalesce(data->>'agreed_at','') <> ''
    and coalesce(data->>'name','') <> ''
    and coalesce(data->>'phone','') <> ''
    and length(coalesce(data->>'social','')) >= 4
  );

-- 2) 빈 시간·달력용 함수 — 이름·연락처 없이 '사용 중인 시간'만 돌려줌
--    · 시간제 임대(문신 독방·헤어 의자), 주·월 임대(시작일·기간·의자 수)
--    · 기존 부킹 사이트의 문신 예약(캔슬·연기대기 제외) → 문신 독방 사용으로 표시
drop function if exists public.rental_busy(date, date);
create or replace function public.rental_busy(d_from date, d_to date)
returns table(d text, t_start text, t_end text, bed text, src text, kind text, chairs int, s_date text, period text)
language sql
security definer
set search_path = public
as $$
  select data->>'date', data->>'start', data->>'end', coalesce(data->>'bed','room'), 'rental',
         data->>'kind', null::int, null, null
    from rentals
   where coalesce(data->>'status','') not in ('cancelled','checkout')
     and data->>'kind' in ('tattoo-bed','tattoo-room','hair-hour')
     and (data->>'date') between d_from::text and d_to::text
  union all
  select null, null, null, null, 'rental', data->>'kind', coalesce((data->>'chairs')::int,1),
         data->>'startDate', coalesce(data->>'period','month')
    from rentals
   where coalesce(data->>'status','') not in ('cancelled','checkout')
     and data->>'kind' in ('hair-month','hair-week','tattoo-room-month','tattoo-room-week')
     and (data->>'startDate') <= d_to::text
     and (data->>'startDate') >= (d_from - interval '1 month')::date::text
  union all
  select data->>'date', data->>'time', null, 'room', 'shop', 'shop-tattoo', null, null, null
    from bookings
   where jsonb_typeof(data->'tat') = 'object'
     and coalesce(data->>'status','') not in ('캔슬','연기대기')
     and (data->>'date') between d_from::text and d_to::text;
$$;

revoke all on function public.rental_busy(date, date) from public;
grant execute on function public.rental_busy(date, date) to anon, authenticated;

-- 2-1) 새 렌탈 신청 → 텔레그램 알림 (pg_net)
--      아래 rental_config 에 봇 토큰과 채팅방 id 를 한 번만 넣으면 됨
create extension if not exists pg_net;
create table if not exists public.rental_config (k text primary key, v text not null);
alter table public.rental_config enable row level security;  -- 정책 없음 = 외부 접근 불가
-- insert into public.rental_config values ('tg_token','<봇 토큰>'),('tg_chats','<보고방 id>,<직원방 id>')  -- 보고방 + 직원방 둘 다 (직원방에서 입실·퇴실 체크)
--   on conflict (k) do update set v = excluded.v;

create or replace function public.rental_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare tok text; chats text; c text; msg text; x jsonb := new.data;
begin
  select v into tok from rental_config where k='tg_token';
  select v into chats from rental_config where k='tg_chats';
  if tok is null or chats is null then return new; end if;
  msg := '🪑 렌탈 신청 · คำขอเช่า' || E'\n' ||
         coalesce(x->>'kind','') || ' · ฿' || coalesce(x->>'price','') || E'\n' ||
         coalesce(x->>'date', x->>'startDate','') || ' ' || coalesce(x->>'start','') ||
         case when x->>'end' is not null then '–'||(x->>'end') else '' end ||
         case when x->>'chairs' is not null then ' · 의자 '||(x->>'chairs') else '' end || E'\n' ||
         coalesce(x->>'name','') || ' · ' || coalesce(x->>'phone','') ||
         case when coalesce(x->>'line','')<>'' then ' · LINE '||(x->>'line') else '' end ||
         case when coalesce(x->>'social','')<>'' then E'\n🔗 '||(x->>'social') else '' end ||
         case when coalesce(x->>'note','')<>'' then E'\n📝 '||(x->>'note') else '' end || E'\n' ||
         'https://witan-thailand.vercel.app/rental.html#staff';
  foreach c in array string_to_array(chats, ',') loop
    perform net.http_post(
      url := 'https://api.telegram.org/bot'||tok||'/sendMessage',
      body := jsonb_build_object('chat_id', trim(c), 'text', msg),
      headers := '{"Content-Type":"application/json"}'::jsonb);
  end loop;
  return new;
end $$;

drop trigger if exists trg_rental_notify on public.rentals;
create trigger trg_rental_notify after insert on public.rentals
  for each row execute function public.rental_notify();

-- 3) Realtime (직원 화면 자동 갱신)
do $$
begin
  begin
    alter publication supabase_realtime add table public.rentals;
  exception when duplicate_object then null;
  end;
end $$;

-- 3) 손님이 결제 QR 화면에서 "결제했어요"를 누르면 결제 알림만 표시 (상태는 그대로 pending, 직원이 슬립 확인 후 확정)
create or replace function public.rental_pay_claim(p_id bigint, p_phone text)
returns void language sql security definer set search_path = public as $$
  update rentals set data = data || jsonb_build_object('pay','claimed','pay_at', now()::text)
   where id = p_id and data->>'phone' = p_phone and data->>'status' = 'pending';
$$;
revoke all on function public.rental_pay_claim(bigint, text) from public;
grant execute on function public.rental_pay_claim(bigint, text) to anon;

-- 4) 텔레그램 알림 (보고방 + 직원방) — 새 렌탈 요청, 손님 결제 알림
create extension if not exists pg_net;
create or replace function public.rental_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare d jsonb := new.data; t text; det text; k text;
begin
  if tg_op = 'INSERT' then
    t := '🏠 렌탈 예약 요청 · คำขอเช่าพื้นที่';
  elsif tg_op = 'UPDATE' and coalesce(old.data->>'pay','') <> 'claimed' and d->>'pay' = 'claimed' then
    t := '💸 렌탈 결제했다고 함 · ลูกค้าแจ้งชำระแล้ว (เช็กสลิป)';
  else
    return new;
  end if;
  k := case d->>'kind' when 'tattoo-room' then '문신방 ห้องสัก' when 'hair-hour' then '헤어 의자 เก้าอี้ผม'
        when 'tattoo-room-month' then '문신방 월 ห้องสักรายเดือน' when 'tattoo-room-week' then '문신방 주 ห้องสักรายสัปดาห์'
        when 'hair-month' then '헤어 월 เก้าอี้ผมรายเดือน' when 'hair-week' then '헤어 주 เก้าอี้ผมรายสัปดาห์' else d->>'kind' end;
  det := k
    || coalesce(' · '||(d->>'date')||' '||(d->>'start')||'–'||(d->>'end'), '')
    || coalesce(' · เริ่ม '||(d->>'startDate'), '')
    || coalesce(' · '||(d->>'chairs')||'개', '')
    || ' · ฿'||coalesce(d->>'price','?')
    || E'\n👤 '||coalesce(d->>'name','')||' · ☎ '||coalesce(d->>'phone','')
    || coalesce(' · LINE '||nullif(d->>'line',''), '')
    || coalesce(E'\n🔗 '||nullif(d->>'social',''), '')
    || E'\nR'||right(new.id::text, 6);
  perform net.http_post(url := 'https://witan.app.n8n.cloud/webhook/witan-report-f134cd61db1e',
    body := jsonb_build_object('team','rental','title',t,'detail',det,'raw',true,'no_remind',true),
    headers := '{"Content-Type":"application/json"}'::jsonb);
  perform net.http_post(url := 'https://witan.app.n8n.cloud/webhook/witan-report-f134cd61db1e',
    body := jsonb_build_object('team','rental','chat','staff','title',t,'detail',det,'raw',true,'no_remind',true),
    headers := '{"Content-Type":"application/json"}'::jsonb);
  return new;
end $$;
drop trigger if exists trg_rental_notify on public.rentals;
create trigger trg_rental_notify after insert or update on public.rentals
  for each row execute function public.rental_notify();

-- 5) 헤어 의자 자리(1~8) — 월·주 임대의 선택 자리를 bed 칸으로 돌려줌, 알림에 자리 표시 (12/17)
create or replace function public.rental_busy(d_from date, d_to date)
returns table(d text, t_start text, t_end text, bed text, src text, kind text, chairs int, s_date text, period text)
language sql security definer set search_path = public as $$
  select data->>'date', data->>'start', data->>'end', coalesce(data->>'bed','room'), 'rental',
         data->>'kind', null::int, null, null
    from rentals
   where coalesce(data->>'status','') not in ('cancelled','checkout')
     and data->>'kind' in ('tattoo-bed','tattoo-room','hair-hour')
     and (data->>'date') between d_from::text and d_to::text
  union all
  select null, null, null, data->>'seats', 'rental', data->>'kind', coalesce((data->>'chairs')::int,1),
         data->>'startDate', coalesce(data->>'period','month')
    from rentals
   where coalesce(data->>'status','') not in ('cancelled','checkout')
     and data->>'kind' in ('hair-month','hair-week','tattoo-room-month','tattoo-room-week')
     and (data->>'startDate') <= d_to::text
     and (data->>'startDate') >= (d_from - interval '1 month')::date::text
  union all
  select data->>'date', data->>'time', null, 'room', 'shop', 'shop-tattoo', null, null, null
    from bookings
   where jsonb_typeof(data->'tat') = 'object'
     and coalesce(data->>'status','') not in ('캔슬','연기대기')
     and (data->>'date') between d_from::text and d_to::text;
$$;
