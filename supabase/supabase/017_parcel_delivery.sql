-- 017: توصيل الطرود — نفس جدول rides ونفس دورة الحياة (قبول/وصول/بدء/
-- إتمام) ونفس الدفع (نقدًا أو رصيد، بتريجر 010) ونفس العمولة، الفرق:
-- rides.kind='parcel' + بيانات المستلم والطرد، وسعر مضروب فى معامل
-- الحجم (صغير ×١٫٠ — متوسط ×١٫٢٥ — كبير ×١٫٥) قبل أى خصم برومو.
-- مدخل جديد request_ride5 = request_ride4 + الطرود؛ تدفّق المشاوير
-- العادية مش بيتأثر (kind الافتراضى 'ride').
-- بيانات المستلم (الاسم والهاتف) ما بتظهرش فى قائمة الانتظار — بتظهر
-- بس عبر parcel_details للراكب صاحب الطلب أو السائق المقبول للرحلة.
-- Rollback: 017_rollback.sql

-- 1) أعمدة الطرود على rides
alter table public.rides add column if not exists kind text not null default 'ride'
  check (kind in ('ride','parcel'));
alter table public.rides add column if not exists receiver_name text;
alter table public.rides add column if not exists receiver_phone text;
alter table public.rides add column if not exists item_desc text;
alter table public.rides add column if not exists parcel_size text
  check (parcel_size is null or parcel_size in ('small','medium','large'));

-- معامل سعر الحجم (داخلى)
create or replace function public._parcel_multiplier(p_size text)
returns numeric language sql immutable as $f$
  select case p_size when 'medium' then 1.25 when 'large' then 1.5 else 1.0 end;
$f$;
revoke all on function public._parcel_multiplier(text) from public, anon, authenticated;

-- 2) طلب v5: نفس request_ride4 + kind وبيانات الطرد
create or replace function public.request_ride5(p_type text, p_pickup_lat double precision, p_pickup_lng double precision, p_pickup_label text, p_dropoff_lat double precision, p_dropoff_lng double precision, p_dropoff_label text, p_distance_m integer, p_duration_s integer, p_pay_method text default 'cash', p_promo text default null, p_scheduled_at timestamptz default null, p_women_only boolean default false, p_kind text default 'ride', p_receiver_name text default null, p_receiver_phone text default null, p_item_desc text default null, p_parcel_size text default null)
returns rides language plpgsql security definer set search_path to 'public' as $f$
declare v_fare numeric; v_ride rides; v_air double precision;
        v_code text; v_promo promo_codes; v_discount numeric := 0; v_bal numeric;
        v_kind text := coalesce(p_kind, 'ride'); v_size text;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if current_role_of() <> 'rider' then raise exception 'riders_only'; end if;
  if v_kind not in ('ride','parcel') then raise exception 'bad_kind'; end if;
  if abs(p_pickup_lat) > 90 or abs(p_dropoff_lat) > 90 or abs(p_pickup_lng) > 180 or abs(p_dropoff_lng) > 180 then raise exception 'bad_coordinates'; end if;
  if (select count(*) from rides where rider_id = auth.uid() and requested_at > now() - interval '10 minutes') >= 5 then raise exception 'too_many_requests'; end if;
  v_air := haversine_m(p_pickup_lat, p_pickup_lng, p_dropoff_lat, p_dropoff_lng);
  if v_air < 100 then raise exception 'trip_too_short'; end if;
  if v_air > 60000 then raise exception 'trip_too_long'; end if;
  if p_distance_m < v_air * 0.95 or p_distance_m > v_air * 2.5 + 1500 then raise exception 'distance_mismatch'; end if;
  if p_duration_s is null or p_duration_s < p_distance_m / 30.0 or p_duration_s > p_distance_m / 2.0 + 600 then raise exception 'distance_mismatch'; end if;
  v_fare := quote_fare(p_type, p_distance_m, p_duration_s);
  if v_fare is null then raise exception 'unknown_ride_type'; end if;
  -- بيانات الطرد إلزامية لو النوع طرد، ومعامل الحجم بيتركب على الأجرة
  if v_kind = 'parcel' then
    v_size := coalesce(p_parcel_size, 'small');
    if v_size not in ('small','medium','large') then raise exception 'bad_parcel_size'; end if;
    if p_receiver_name is null or length(trim(p_receiver_name)) = 0
       or p_item_desc is null or length(trim(p_item_desc)) = 0 then
      raise exception 'bad_parcel';
    end if;
    if p_receiver_phone is null or length(regexp_replace(p_receiver_phone, '\D', '', 'g')) < 6 then
      raise exception 'bad_receiver_phone';
    end if;
    v_fare := round(v_fare * _parcel_multiplier(v_size), 2);
  end if;
  if p_pay_method is null or p_pay_method not in ('cash','credit') then raise exception 'bad_pay_method'; end if;
  if p_promo is not null and length(trim(p_promo)) > 0 then
    v_code := upper(trim(p_promo));
    select * into v_promo from promo_codes where code = v_code;
    if not found or not v_promo.active
       or (v_promo.expires_at is not null and v_promo.expires_at <= now())
       or (v_promo.max_uses is not null and v_promo.used_count >= v_promo.max_uses) then
      raise exception 'promo_invalid';
    end if;
    if v_promo.kind = 'pct' then
      v_discount := round(v_fare * v_promo.value / 100, 2);
    else
      v_discount := v_promo.value;
    end if;
    v_discount := least(v_discount, v_fare);
    update promo_codes set used_count = used_count + 1 where code = v_code;
  end if;
  v_fare := v_fare - v_discount;
  if p_pay_method = 'credit' then
    select coalesce(sum(amount), 0) into v_bal from wallet_ledger where user_id = auth.uid();
    if coalesce(v_bal, 0) < v_fare then raise exception 'insufficient_credit'; end if;
  end if;
  if p_scheduled_at is not null and p_scheduled_at < now() - interval '5 minutes' then raise exception 'bad_schedule'; end if;
  insert into rides(rider_id, ride_type, pickup_lat, pickup_lng, pickup_label, dropoff_lat, dropoff_lng, dropoff_label, distance_m, duration_s, fare_lyd, pay_method, promo_code, discount_lyd, scheduled_at, women_only, kind, receiver_name, receiver_phone, item_desc, parcel_size)
  values (auth.uid(), p_type, p_pickup_lat, p_pickup_lng, left(p_pickup_label,200), p_dropoff_lat, p_dropoff_lng, left(p_dropoff_label,200), p_distance_m, p_duration_s, v_fare, p_pay_method, v_code, v_discount, p_scheduled_at, coalesce(p_women_only, false), v_kind,
          case when v_kind = 'parcel' then left(trim(p_receiver_name), 100) end,
          case when v_kind = 'parcel' then left(trim(p_receiver_phone), 30) end,
          case when v_kind = 'parcel' then left(trim(p_item_desc), 300) end,
          case when v_kind = 'parcel' then v_size end)
  returning * into v_ride;
  return v_ride;
end $f$;
revoke all on function public.request_ride5(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz, boolean, text, text, text, text, text) from public, anon;
grant execute on function public.request_ride5(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz, boolean, text, text, text, text, text) to authenticated;

-- 3) قائمة الانتظار: وصف الطرد وحجمه بس (من غير بيانات المستلم) —
-- العميل بيجمعها مع open_rides() الأساسية للتمييز البصرى.
create or replace function public.open_parcel_info()
returns table(id uuid, item_desc text, parcel_size text)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_drv drivers;
begin
  select * into v_drv from drivers where id = auth.uid();
  if not found or v_drv.status <> 'approved' then raise exception 'driver_not_approved'; end if;
  if not coalesce(v_drv.online, false) then raise exception 'driver_offline'; end if;
  return query select r.id, r.item_desc, r.parcel_size
    from rides r
    where r.status = 'requested' and r.driver_id is null and r.kind = 'parcel';
end $f$;
revoke all on function public.open_parcel_info() from public, anon;
grant execute on function public.open_parcel_info() to authenticated;

-- 4) تفاصيل الطرد الكاملة (بالمستلم) — لصاحب الطلب أو سائق الرحلة أو الإدارة بس
create or replace function public.parcel_details(p_ride uuid)
returns json language plpgsql stable security definer set search_path to 'public' as $f$
declare v_ride rides;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into v_ride from rides where id = p_ride;
  if not found or v_ride.kind <> 'parcel' then raise exception 'not_found'; end if;
  if v_ride.rider_id <> auth.uid() and coalesce(v_ride.driver_id, '00000000-0000-0000-0000-000000000000'::uuid) <> auth.uid()
     and not is_admin() then
    raise exception 'not_found';
  end if;
  return json_build_object(
    'ride_id', v_ride.id, 'kind', v_ride.kind,
    'receiver_name', v_ride.receiver_name, 'receiver_phone', v_ride.receiver_phone,
    'item_desc', v_ride.item_desc, 'parcel_size', v_ride.parcel_size,
    'status', v_ride.status);
end $f$;
revoke all on function public.parcel_details(uuid) from public, anon;
grant execute on function public.parcel_details(uuid) to authenticated;
