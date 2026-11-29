-- 015: وضع «نساء فقط» + حقل النوع (gender) فى الملف الشخصى.
-- profiles.gender (nullable: 'male'|'female') يتظبط من تعديل الملف أو من
-- استمارة التسجيل كسائق. rides.women_only: الراكبة تقدر تطلب سائقة فقط —
-- الطلبات دى بتظهر فى قائمة السائق المفتوحة للسائقات بس (عبر
-- open_ride_extras + ترشيح العميل)، والأهم: تريجر على rides بيمنع أى
-- سائق غير أنثى من قبولها على مستوى قاعدة البيانات نفسها، فالحماية مش
-- معتمدة على الواجهة. الطلبات العادية سلوكها زى request_ride3 بالظبط.
-- Rollback: 015_rollback.sql

-- 1) النوع فى الملف الشخصى + علم «نساء فقط» على الرحلات
alter table public.profiles add column if not exists gender text
  check (gender is null or gender in ('male','female'));
alter table public.rides add column if not exists women_only boolean not null default false;

-- 2) قراءة/تعديل نوع المستخدم الحالى (me() الأساسية ما بتتلمسش)
create or replace function public.my_profile_extras()
returns json language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return (select json_build_object('gender', p.gender) from profiles p where p.id = auth.uid());
end $f$;
revoke all on function public.my_profile_extras() from public, anon;
grant execute on function public.my_profile_extras() to authenticated;

create or replace function public.set_my_gender(p_gender text)
returns json language plpgsql security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_gender is not null and p_gender not in ('male','female') then raise exception 'bad_gender'; end if;
  update profiles set gender = p_gender where id = auth.uid();
  return json_build_object('gender', p_gender);
end $f$;
revoke all on function public.set_my_gender(text) from public, anon;
grant execute on function public.set_my_gender(text) to authenticated;

-- 3) طلب رحلة v4 = request_ride3 حرفيًا + women_only.
-- (نفس تحققات 001 و010: إحداثيات/معدل طلبات/مسافة/أجرة/برومو/رصيد/جدولة.)
create or replace function public.request_ride4(p_type text, p_pickup_lat double precision, p_pickup_lng double precision, p_pickup_label text, p_dropoff_lat double precision, p_dropoff_lng double precision, p_dropoff_label text, p_distance_m integer, p_duration_s integer, p_pay_method text default 'cash', p_promo text default null, p_scheduled_at timestamptz default null, p_women_only boolean default false)
returns rides language plpgsql security definer set search_path to 'public' as $f$
declare v_fare numeric; v_ride rides; v_air double precision;
        v_code text; v_promo promo_codes; v_discount numeric := 0; v_bal numeric;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if current_role_of() <> 'rider' then raise exception 'riders_only'; end if;
  if abs(p_pickup_lat) > 90 or abs(p_dropoff_lat) > 90 or abs(p_pickup_lng) > 180 or abs(p_dropoff_lng) > 180 then raise exception 'bad_coordinates'; end if;
  if (select count(*) from rides where rider_id = auth.uid() and requested_at > now() - interval '10 minutes') >= 5 then raise exception 'too_many_requests'; end if;
  v_air := haversine_m(p_pickup_lat, p_pickup_lng, p_dropoff_lat, p_dropoff_lng);
  if v_air < 100 then raise exception 'trip_too_short'; end if;
  if v_air > 60000 then raise exception 'trip_too_long'; end if;
  if p_distance_m < v_air * 0.95 or p_distance_m > v_air * 2.5 + 1500 then raise exception 'distance_mismatch'; end if;
  if p_duration_s is null or p_duration_s < p_distance_m / 30.0 or p_duration_s > p_distance_m / 2.0 + 600 then raise exception 'distance_mismatch'; end if;
  v_fare := quote_fare(p_type, p_distance_m, p_duration_s);
  if v_fare is null then raise exception 'unknown_ride_type'; end if;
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
  insert into rides(rider_id, ride_type, pickup_lat, pickup_lng, pickup_label, dropoff_lat, dropoff_lng, dropoff_label, distance_m, duration_s, fare_lyd, pay_method, promo_code, discount_lyd, scheduled_at, women_only)
  values (auth.uid(), p_type, p_pickup_lat, p_pickup_lng, left(p_pickup_label,200), p_dropoff_lat, p_dropoff_lng, left(p_dropoff_label,200), p_distance_m, p_duration_s, v_fare, p_pay_method, v_code, v_discount, p_scheduled_at, coalesce(p_women_only, false)) returning * into v_ride;
  return v_ride;
end $f$;
revoke all on function public.request_ride4(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz, boolean) from public, anon;
grant execute on function public.request_ride4(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz, boolean) to authenticated;

-- 4) أعلام إضافية لقائمة السائق المفتوحة: العميل بيجمعها مع open_rides()
-- الأساسية ويرشّح: طلب women_only ما يظهرش إلا للسائقات.
-- (open_rides الأساسية تعريفها فى المخطط الأصلى ومش بتتلمس.)
create or replace function public.open_ride_extras()
returns table(id uuid, women_only boolean)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_drv drivers;
begin
  select * into v_drv from drivers where id = auth.uid();
  if not found or v_drv.status <> 'approved' then raise exception 'driver_not_approved'; end if;
  if not coalesce(v_drv.online, false) then raise exception 'driver_offline'; end if;
  return query select r.id, r.women_only
    from rides r
    where r.status = 'requested' and r.driver_id is null and r.women_only;
end $f$;
revoke all on function public.open_ride_extras() from public, anon;
grant execute on function public.open_ride_extras() to authenticated;

-- 5) الحماية الحقيقية: تريجر يمنع قبول رحلة «نساء فقط» من غير سائقة —
-- حتى لو واجهة قديمة أو عميل معدل حاول يقبلها.
create or replace function public.enforce_women_only_accept()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  if coalesce(new.women_only, false) and new.driver_id is not null then
    if coalesce((select gender from profiles where id = new.driver_id), '') <> 'female' then
      raise exception 'women_only_driver';
    end if;
  end if;
  return new;
end $f$;
revoke all on function public.enforce_women_only_accept() from public, anon, authenticated;

drop trigger if exists rides_women_only_guard on public.rides;
create trigger rides_women_only_guard
  before update on public.rides
  for each row
  when (new.status = 'accepted' and old.status is distinct from 'accepted')
  execute function public.enforce_women_only_accept();

-- 6) شاشة سائقين الإدارة تعرض النوع كمان (نفس نمط 003: حذف وإعادة تعريف
-- بنفس الأعمدة + عمود gender من profiles).
drop function if exists public.admin_list_drivers();
create function public.admin_list_drivers()
returns table(id uuid, full_name text, phone text, status driver_status, vehicle text, plate text, ride_type text, online boolean,
  vehicle_year smallint, car_options jsonb, licence_ok boolean, licence_expiry date, clean_avg numeric, clean_n int, clean_flag boolean, gender text)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select d.id, p.full_name, p.phone, d.status, d.vehicle_make || ' ' || d.vehicle_model, d.plate, d.ride_type, d.online,
    d.vehicle_year, d.car_options,
    coalesce(dd.licence_expiry > current_date, false), dd.licence_expiry,
    (select round(avg(r.clean_rating)::numeric,1) from rides r where r.driver_id = d.id and r.clean_rating is not null),
    (select count(*)::int from rides r where r.driver_id = d.id and r.clean_rating is not null),
    coalesce((select count(*) >= 3 and avg(r.clean_rating) < 3.5 from rides r where r.driver_id = d.id and r.clean_rating is not null), false),
    p.gender
  from drivers d join profiles p on p.id = d.id left join driver_docs dd on dd.driver_id = d.id order by d.created_at desc;
end $f$;
revoke all on function public.admin_list_drivers() from public, anon;
grant execute on function public.admin_list_drivers() to authenticated;
