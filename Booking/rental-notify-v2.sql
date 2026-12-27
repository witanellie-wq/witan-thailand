-- 12/27 알림 정리: 제목을 본문 첫 줄에 넣고(텔레그램에서 제목이 안 보여 두 알림이 똑같아 보였음),
-- 결제 알림은 짧게 한 줄로. 직원방에는 새 예약 요청만, 결제 알림은 보고방에만.
create or replace function public.rental_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare d jsonb := new.data; t text; det text; k text; ref text := 'R'||right(new.id::text, 6); is_pay boolean := false;
begin
  if tg_op = 'INSERT' then
    t := '🏠 렌탈 예약 요청 · คำขอเช่าพื้นที่';
  elsif tg_op = 'UPDATE' and coalesce(old.data->>'pay','') <> 'claimed' and d->>'pay' = 'claimed' then
    t := '💸 결제했다고 함 · แจ้งชำระแล้ว (เช็กสลิป)'; is_pay := true;
  else
    return new;
  end if;
  k := case d->>'kind' when 'tattoo-room' then '문신방 ห้องสัก' when 'hair-hour' then '헤어 의자 เก้าอี้ผม'
        when 'tattoo-room-month' then '문신방 월 ห้องสักรายเดือน' when 'tattoo-room-week' then '문신방 주 ห้องสักรายสัปดาห์'
        when 'hair-month' then '헤어 월 เก้าอี้ผมรายเดือน' when 'hair-week' then '헤어 주 เก้าอี้ผมรายสัปดาห์' else d->>'kind' end;
  if is_pay then
    det := t || E'\n' || ref || ' · ' || coalesce(d->>'name','') || ' · ฿' || coalesce(d->>'price','?');
  else
    det := t || E'\n' || k
      || coalesce(' · '||(d->>'date')||' '||(d->>'start')||'–'||(d->>'end'), '')
      || coalesce(' · เริ่ม '||(d->>'startDate'), '')
      || coalesce(' · '||(d->>'chairs')||'개', '')
      || coalesce(' · 자리 '||(d->>'chair'), '')
      || ' · ฿'||coalesce(d->>'price','?')
      || E'\n👤 '||coalesce(d->>'name','')||' · ☎ '||coalesce(d->>'phone','')
      || coalesce(' · LINE '||nullif(d->>'line',''), '')
      || coalesce(E'\n🔗 '||nullif(d->>'social',''), '')
      || E'\n'||ref;
  end if;
  perform net.http_post(url := 'https://witan.app.n8n.cloud/webhook/witan-report-f134cd61db1e',
    body := jsonb_build_object('team','rental','title',t,'detail',det,'raw',true,'no_remind',true),
    headers := '{"Content-Type":"application/json"}'::jsonb);
  if not is_pay then
    perform net.http_post(url := 'https://witan.app.n8n.cloud/webhook/witan-report-f134cd61db1e',
      body := jsonb_build_object('team','rental','chat','staff','title',t,'detail',det,'raw',true,'no_remind',true),
      headers := '{"Content-Type":"application/json"}'::jsonb);
  end if;
  return new;
end $$;
