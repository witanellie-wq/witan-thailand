-- ============================================================
-- HANAHAYAN 렌탈 — 본인 예약 확인·연장·사물함 추가·취소 (2026-12-20)
-- 손님은 로그인 없이 "예약번호(R123456) + 전화번호"로 자기 예약만 봄
-- Supabase Dashboard → SQL Editor 에 붙여넣고 [Run]
-- ============================================================

create or replace function public.rental_digits(t text) returns text
language sql immutable as $$ select regexp_replace(coalesce(t,''), '\D', '', 'g') $$;

-- 1) 조회: 예약번호 끝 6자리 + 전화번호가 맞는 예약만 (최근 것 먼저)
create or replace function public.rental_lookup(p_ref text, p_phone text)
returns jsonb language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id::text, 'ref', 'R'||right(id::text,6),
           'kind', data->>'kind', 'date', data->>'date', 'start', data->>'start', 'end', data->>'end',
           'hours', data->'hours', 'unit', data->>'unit', 'startDate', data->>'startDate', 'period', data->>'period',
           'chairs', data->'chairs', 'seats', data->>'seats', 'chair', data->'chair',
           'price', data->'price', 'base_price', data->'base_price', 'ext_min', data->'ext_min', 'ext_fee', data->'ext_fee',
           'lockers', data->'lockers', 'locker_fee', data->'locker_fee', 'space_deposit', data->'space_deposit', 'key_deposit', data->'key_deposit', 'lockers_free', data->'lockers_free', 'status', data->>'status', 'pay', data->>'pay',
           'adds', coalesce(data->'adds','[]'::jsonb), 'cancel_req', data->>'cancel_req', 'name', data->>'name'
         ) order by id desc), '[]'::jsonb)
    from rentals
   where right(id::text,6) = right(rental_digits(p_ref),6)
     and length(rental_digits(p_ref)) >= 6
     and rental_digits(data->>'phone') = rental_digits(p_phone)
     and length(rental_digits(p_phone)) >= 8;
$$;
revoke all on function public.rental_lookup(text, text) from public;
grant execute on function public.rental_lookup(text, text) to anon, authenticated;

-- 2) 요청: extend(19:30 이후 연장, 30분 단위·최대 21:00) · locker(주·월 사물함 추가) · cancel(3시간 전까지) · addpaid(추가분 결제했어요)
create or replace function public.rental_request(p_id bigint, p_phone text, p_action text, p_value int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r rentals; d jsonb; k text; e int; ne int; fee int := 0; dep int := 0; add jsonb; t text; det text;
        st text; tz timestamptz; n int; cur int;
begin
  select * into r from rentals where id = p_id for update;
  if not found or rental_digits(r.data->>'phone') <> rental_digits(p_phone) then
    return jsonb_build_object('ok',false,'err','notfound'); end if;
  d := r.data; k := d->>'kind'; st := coalesce(d->>'status','');
  if st in ('cancelled','checkout') then return jsonb_build_object('ok',false,'err','closed'); end if;

  if p_action = 'extend' then
    if k not in ('hair-hour','tattoo-room') then return jsonb_build_object('ok',false,'err','kind'); end if;
    e := split_part(d->>'end',':',1)::int*60 + split_part(d->>'end',':',2)::int;
    if e < 1170 then return jsonb_build_object('ok',false,'err','notclose'); end if;   -- 19:30에 끝나는 예약만
    if p_value is null or p_value <= 0 or p_value % 30 <> 0 then return jsonb_build_object('ok',false,'err','step'); end if;
    ne := e + p_value;
    if ne > 1260 then return jsonb_build_object('ok',false,'err','max'); end if;     -- 최대 21:00
    fee := (p_value/30) * case when k='hair-hour' then 150 else 200 end;
    add := jsonb_build_object('type','extend','min',p_value,'fee',fee,'at',now()::text,'pay','due');
    d := d || jsonb_build_object('end', lpad((ne/60)::text,2,'0')||':'||lpad((ne%60)::text,2,'0'),
               'ext_min', coalesce((d->>'ext_min')::int,0)+p_value,
               'ext_fee', coalesce((d->>'ext_fee')::int,0)+fee,
               'price', coalesce((d->>'price')::int,0)+fee,
               'adds', coalesce(d->'adds','[]'::jsonb) || add);
    t := '⏰ 렌탈 연장 요청 · ขอต่อเวลา';
    det := '+'||p_value||'분 → '||(d->>'end')||' · ฿'||fee;

  elsif p_action = 'locker' then
    if coalesce(d->>'period','') not in ('week','month') then return jsonb_build_object('ok',false,'err','kind'); end if;
    if p_value is null or p_value < 1 or p_value > 4 then return jsonb_build_object('ok',false,'err','count'); end if;
    cur := coalesce((d->>'lockers')::int,0); n := cur + p_value;
    if d->>'period' = 'week' then fee := 0; dep := 300*p_value;
    else fee := 300*(greatest(0,n-1) - greatest(0,cur-1)); dep := 1000*p_value; end if;
    add := jsonb_build_object('type','locker','count',p_value,'fee',fee,'deposit',dep,'at',now()::text,'pay','due');
    d := d || jsonb_build_object('lockers', n,
               'locker_fee', coalesce((d->>'locker_fee')::int,0)+fee,
               'key_deposit', coalesce((d->>'key_deposit')::int,0)+dep,
               'price', coalesce((d->>'price')::int,0)+fee+dep,
               'adds', coalesce(d->'adds','[]'::jsonb) || add);
    t := '🔐 사물함 추가 요청 · ขอเพิ่มล็อกเกอร์';
    det := '+'||p_value||'개 (총 '||n||') · 사용료 ฿'||fee||' + 보증금 ฿'||dep;
    fee := fee + dep;

  elsif p_action = 'cancel' then
    tz := ((coalesce(d->>'date', d->>'startDate'))||' '||coalesce(d->>'start','10:30'))::timestamp at time zone 'Asia/Bangkok';
    if tz - now() < interval '3 hours' then return jsonb_build_object('ok',false,'err','late'); end if;
    if st = 'pending' and coalesce(d->>'pay','') = '' then
      d := d || jsonb_build_object('status','cancelled','cancel_by','customer','cancel_at',now()::text);
      t := '❌ 렌탈 취소 (미결제) · ยกเลิก';
    else
      d := d || jsonb_build_object('cancel_req','yes','cancel_at',now()::text);   -- 결제한 예약은 직원이 환불 처리
      t := '❌ 렌탈 취소 요청 (환불 확인) · ขอยกเลิก/คืนเงิน';
    end if;
    det := '';

  elsif p_action = 'addpaid' then
    d := d || jsonb_build_object('adds', (select coalesce(jsonb_agg(case when x->>'pay'='due' then x || '{"pay":"claimed"}' else x end),'[]'::jsonb)
                                            from jsonb_array_elements(coalesce(d->'adds','[]'::jsonb)) x));
    t := '💸 추가분 결제했다고 함 · แจ้งชำระส่วนเพิ่ม (เช็กสลิป)';
    det := '';
  else
    return jsonb_build_object('ok',false,'err','action');
  end if;

  update rentals set data = d where id = p_id;
  det := coalesce(k,'')||' · '||coalesce(d->>'date', d->>'startDate','')||' '||coalesce(d->>'start','')||coalesce('–'||(d->>'end'),'')
         ||E'\n'||coalesce(nullif(det,'')||E'\n','')||'👤 '||coalesce(d->>'name','')||' · ☎ '||coalesce(d->>'phone','')
         ||E'\nR'||right(p_id::text,6)||' · 합계 ฿'||coalesce(d->>'price','?');
  perform net.http_post(url := 'https://witan.app.n8n.cloud/webhook/witan-report-f134cd61db1e',
    body := jsonb_build_object('team','rental','title',t,'detail',det,'raw',true,'no_remind',true),
    headers := '{"Content-Type":"application/json"}'::jsonb);
  perform net.http_post(url := 'https://witan.app.n8n.cloud/webhook/witan-report-f134cd61db1e',
    body := jsonb_build_object('team','rental','chat','staff','title',t,'detail',det,'raw',true,'no_remind',true),
    headers := '{"Content-Type":"application/json"}'::jsonb);
  return jsonb_build_object('ok',true,'due',fee,'status',d->>'status','end',d->>'end','price',d->'price');
end $$;
revoke all on function public.rental_request(bigint, text, text, int) from public;
grant execute on function public.rental_request(bigint, text, text, int) to anon, authenticated;
