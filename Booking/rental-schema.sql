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
  );

-- 2) 빈 시간 확인용 함수 — 이름·연락처 없이 '사용 중인 시간'만 돌려줌
--    · 임대 예약(취소 제외)
--    · 기존 부킹 사이트의 문신 예약(캔슬·연기대기 제외) → 베드 1 사용으로 표시
create or replace function public.rental_busy(d_from date, d_to date)
returns table(d text, t_start text, t_end text, bed text, src text)
language sql
security definer
set search_path = public
as $$
  select data->>'date', data->>'start', data->>'end', coalesce(data->>'bed','room'), 'rental'
    from rentals
   where coalesce(data->>'status','') <> 'cancelled'
     and data->>'kind' in ('tattoo-bed','tattoo-room')
     and (data->>'date') between d_from::text and d_to::text
  union all
  select data->>'date', data->>'time', null, '1', 'shop'
    from bookings
   where jsonb_typeof(data->'tat') = 'object'
     and coalesce(data->>'status','') not in ('캔슬','연기대기')
     and (data->>'date') between d_from::text and d_to::text;
$$;

revoke all on function public.rental_busy(date, date) from public;
grant execute on function public.rental_busy(date, date) to anon, authenticated;

-- 3) Realtime (직원 화면 자동 갱신)
do $$
begin
  begin
    alter publication supabase_realtime add table public.rentals;
  exception when duplicate_object then null;
  end;
end $$;
