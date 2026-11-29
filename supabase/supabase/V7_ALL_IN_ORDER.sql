-- V7_ALL_IN_ORDER.sql — Migrations 014–018 فقط، بالترتيب. (001–013 مطبقة حية أصلًا — ما تعيدش تشغيلها.)

-- 014: إشعارات Push للهاتف (FCM) — تسجيل توكنات الأجهزة.
-- الجدول device_tokens + دوال register/unregister، وقراءة التوكنات محفوظة
-- لدور الخدمة (service_role) فقط عشان تستخدمها Edge Function الإرسال
-- (functions/send-push) — العميل ما يقدرش يقرأ توكنات حد تاني أبدًا.
-- الإضافة دى ما تلمسش أي حاجة من 001–013. Rollback: 014_rollback.sql

-- 1) جدول توكنات الأجهزة (RLS مقفول — الوصول عبر RPCs فقط زى باقى النظام)
create table if not exists public.device_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  token text not null unique,
  platform text not null default 'web' check (platform in ('web','android','ios')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists device_tokens_user_idx on public.device_tokens(user_id);
alter table public.device_tokens enable row level security;
revoke all on public.device_tokens from anon, authenticated;

-- 2) تسجيل/تحديث توكن الجهاز الحالى للمستخدم المسجّل دخوله.
-- التوكن فريد عالميًا: لو كان مسجلًا لحساب تانى (نفس الجهاز اتباع/اتبدّل
-- صاحبه) بيتنقل للحساب الحالى.
create or replace function public.register_device_token(p_token text, p_platform text default 'web')
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_token is null or length(trim(p_token)) < 10 then raise exception 'bad_token'; end if;
  insert into device_tokens(user_id, token, platform, updated_at)
  values (auth.uid(), trim(p_token),
          case when p_platform in ('web','android','ios') then p_platform else 'web' end, now())
  on conflict (token) do update
    set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
  return true;
end $f$;
revoke all on function public.register_device_token(text, text) from public, anon;
grant execute on function public.register_device_token(text, text) to authenticated;

-- 3) إلغاء تسجيل توكن (عند تسجيل الخروج أو إيقاف الإشعارات من الملف الشخصى)
create or replace function public.unregister_device_token(p_token text)
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  delete from device_tokens where token = trim(coalesce(p_token, '')) and user_id = auth.uid();
  return found;
end $f$;
revoke all on function public.unregister_device_token(text) from public, anon;
grant execute on function public.unregister_device_token(text) to authenticated;

-- 4) قراءة توكنات مستخدم — للمرسِل فقط (Edge Function بدور الخدمة).
-- ممنوعة على anon و authenticated نهائيًا.
create or replace function public.push_tokens_for_user(p_user uuid)
returns table(token text, platform text)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  return query select dt.token, dt.platform from device_tokens dt where dt.user_id = p_user;
end $f$;
revoke all on function public.push_tokens_for_user(uuid) from public, anon, authenticated;
grant execute on function public.push_tokens_for_user(uuid) to service_role;

-- 5) حذف توكن بايظ/منتهى (FCM رجّع إنه غير صالح) — للمرسِل فقط، عشان
-- الجدول ما يتمليش توكنات ميتة.
create or replace function public.push_prune_token(p_token text)
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  delete from device_tokens where token = p_token;
  return found;
end $f$;
revoke all on function public.push_prune_token(text) from public, anon, authenticated;
grant execute on function public.push_prune_token(text) to service_role;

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

-- 016: رحلات بين المدن — السائق ينشر رحلة (مدينة ← مدينة، موعد، مقاعد،
-- سعر المقعد) والراكب يحجز مقاعد. الدفع: نقدًا عند الركوب، أو من الرصيد.
--
-- قرار الدفع (موثّق): الحجز بالرصيد بيتحصّل وقت الحجز مش وقت الإتمام —
-- لأن المقعد مخزون محدود: التحصيل المسبق بيمنع الحجز الوهمى والحجوزات
-- اللى ما بتظهرش، والاسترداد عند الإلغاء قبل المغادرة بسيط ومتناظر
-- (wallet_ledger kind='ride_refund' — نوع موجود أصلًا فى دفتر نيون).
-- إلغاء الحجز قبل المغادرة = استرداد كامل للرصيد. إلغاء السائق للرحلة =
-- استرداد كامل لكل الحجوزات بالرصيد. عند إتمام الرحلة: عمولة المنصة ١٠٪
-- على الإجمالى + أرباح الرصيد للسائق فى driver_cash_ledger بنفس نمط 010
-- (صف 'adjust' بقيمة −إجمالى الرصيد وride_id=NULL، وصف 'commission'
-- +١٠٪ وride_id=NULL — عمود ride_id هناك UNIQUE ومحجوز لرحلات المدينة).
-- Rollback: 016_rollback.sql

-- 1) الجداول (RLS مقفول — RPCs فقط)
create table if not exists public.intercity_trips (
  id uuid primary key default gen_random_uuid(),
  driver_id uuid not null references public.profiles(id),
  from_city text not null,
  to_city text not null,
  departure_at timestamptz not null,
  seats_total int not null check (seats_total between 1 and 50),
  seats_taken int not null default 0 check (seats_taken >= 0),
  price_per_seat numeric not null check (price_per_seat > 0),
  status text not null default 'open' check (status in ('open','cancelled','completed')),
  note text,
  created_at timestamptz not null default now()
);
create index if not exists intercity_trips_open_idx
  on public.intercity_trips(departure_at) where status = 'open';
alter table public.intercity_trips enable row level security;
revoke all on public.intercity_trips from anon, authenticated;

create table if not exists public.intercity_bookings (
  id uuid primary key default gen_random_uuid(),
  trip_id uuid not null references public.intercity_trips(id),
  rider_id uuid not null references public.profiles(id),
  seats int not null check (seats between 1 and 10),
  total_lyd numeric not null check (total_lyd >= 0),
  pay_method text not null default 'cash' check (pay_method in ('cash','credit')),
  charged boolean not null default false,
  status text not null default 'booked' check (status in ('booked','cancelled')),
  created_at timestamptz not null default now(),
  cancelled_at timestamptz
);
create index if not exists intercity_bookings_trip_idx on public.intercity_bookings(trip_id);
create index if not exists intercity_bookings_rider_idx on public.intercity_bookings(rider_id);
alter table public.intercity_bookings enable row level security;
revoke all on public.intercity_bookings from anon, authenticated;

-- قائمة المدن المعتمدة (نفس القائمة فى واجهة العميل)
create or replace function public._intercity_city_ok(p_city text)
returns boolean language sql immutable as $f$
  select p_city in ('طرابلس','مصراتة','بنغازي','الزاوية','زليتن','الخمس','سبها','طبرق','البيضاء','الزنتان');
$f$;
revoke all on function public._intercity_city_ok(text) from public, anon, authenticated;

-- استرداد رصيد حجز (داخلى): بيتنادى بس من دوال الإلغاء بعد تغيير الحالة،
-- وعلَم charged بيمنع الاسترداد المزدوج.
create or replace function public._intercity_refund(p_booking intercity_bookings)
returns void language plpgsql security definer set search_path to 'public' as $f$
begin
  if p_booking.pay_method = 'credit' and p_booking.charged and p_booking.total_lyd > 0 then
    insert into wallet_ledger(user_id, kind, amount, ride_id, note)
    values (p_booking.rider_id, 'ride_refund', p_booking.total_lyd, null,
            'استرداد حجز بين المدن ' || p_booking.id::text);
  end if;
end $f$;
revoke all on function public._intercity_refund(intercity_bookings) from public, anon, authenticated;

-- 2) السائق ينشر رحلة
create or replace function public.intercity_create(p_from_city text, p_to_city text, p_departure_at timestamptz, p_seats int, p_price_per_seat numeric, p_note text default null)
returns intercity_trips language plpgsql security definer set search_path to 'public' as $f$
declare v_drv drivers; v_trip intercity_trips;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into v_drv from drivers where id = auth.uid();
  if not found or v_drv.status <> 'approved' then raise exception 'driver_not_approved'; end if;
  if not _intercity_city_ok(p_from_city) or not _intercity_city_ok(p_to_city) or p_from_city = p_to_city then
    raise exception 'bad_city';
  end if;
  if p_departure_at is null or p_departure_at < now() + interval '30 minutes' then raise exception 'bad_departure'; end if;
  if p_seats is null or p_seats < 1 or p_seats > 50 then raise exception 'bad_seats'; end if;
  if p_price_per_seat is null or p_price_per_seat <= 0 or p_price_per_seat > 1000 then raise exception 'bad_price'; end if;
  insert into intercity_trips(driver_id, from_city, to_city, departure_at, seats_total, price_per_seat, note)
  values (auth.uid(), p_from_city, p_to_city, p_departure_at, p_seats, p_price_per_seat, left(p_note, 300))
  returning * into v_trip;
  return v_trip;
end $f$;
revoke all on function public.intercity_create(text, text, timestamptz, integer, numeric, text) from public, anon;
grant execute on function public.intercity_create(text, text, timestamptz, integer, numeric, text) to authenticated;

-- 3) تصفّح الرحلات القادمة المتاحة
create or replace function public.intercity_list()
returns table(id uuid, driver_id uuid, driver_name text, vehicle text, plate text,
  from_city text, to_city text, departure_at timestamptz, seats_total int,
  seats_left int, price_per_seat numeric, note text)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return query select t.id, t.driver_id, p.full_name, d.vehicle_make || ' ' || d.vehicle_model, d.plate,
      t.from_city, t.to_city, t.departure_at, t.seats_total,
      (t.seats_total - t.seats_taken), t.price_per_seat, t.note
    from intercity_trips t
    join profiles p on p.id = t.driver_id
    join drivers d on d.id = t.driver_id
    where t.status = 'open' and t.departure_at > now() and t.seats_taken < t.seats_total
    order by t.departure_at asc limit 100;
end $f$;
revoke all on function public.intercity_list() from public, anon;
grant execute on function public.intercity_list() to authenticated;

-- 4) حجز مقاعد (تحصيل الرصيد فورًا لو الدفع بالرصيد)
create or replace function public.intercity_book(p_trip uuid, p_seats int, p_pay_method text default 'cash')
returns intercity_bookings language plpgsql security definer set search_path to 'public' as $f$
declare v_trip intercity_trips; v_total numeric; v_bal numeric; v_bk intercity_bookings;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if current_role_of() <> 'rider' then raise exception 'riders_only'; end if;
  if p_pay_method is null or p_pay_method not in ('cash','credit') then raise exception 'bad_pay_method'; end if;
  if p_seats is null or p_seats < 1 or p_seats > 10 then raise exception 'bad_seats'; end if;
  select * into v_trip from intercity_trips where id = p_trip for update;
  if not found or v_trip.status <> 'open' then raise exception 'trip_unavailable'; end if;
  if v_trip.departure_at <= now() then raise exception 'trip_departed'; end if;
  if v_trip.driver_id = auth.uid() then raise exception 'own_trip'; end if;
  if v_trip.seats_total - v_trip.seats_taken < p_seats then raise exception 'not_enough_seats'; end if;
  v_total := v_trip.price_per_seat * p_seats;
  if p_pay_method = 'credit' then
    select coalesce(sum(amount), 0) into v_bal from wallet_ledger where user_id = auth.uid();
    if coalesce(v_bal, 0) < v_total then raise exception 'insufficient_credit'; end if;
  end if;
  insert into intercity_bookings(trip_id, rider_id, seats, total_lyd, pay_method, charged)
  values (p_trip, auth.uid(), p_seats, v_total, p_pay_method, p_pay_method = 'credit')
  returning * into v_bk;
  if p_pay_method = 'credit' then
    insert into wallet_ledger(user_id, kind, amount, ride_id, note)
    values (auth.uid(), 'ride_charge', -v_total, null, 'حجز بين المدن ' || v_bk.id::text);
  end if;
  update intercity_trips set seats_taken = seats_taken + p_seats where id = p_trip;
  perform _notify(v_trip.driver_id, 'intercity', 'حجز جديد بين المدن',
    'اتحجز ' || p_seats || ' مقعد فى رحلتك ' || v_trip.from_city || ' ← ' || v_trip.to_city, null);
  return v_bk;
end $f$;
revoke all on function public.intercity_book(uuid, integer, text) from public, anon;
grant execute on function public.intercity_book(uuid, integer, text) to authenticated;

-- 5) حجوزاتى (راكب)
create or replace function public.intercity_my_bookings()
returns table(booking_id uuid, trip_id uuid, seats int, total_lyd numeric, pay_method text,
  booking_status text, from_city text, to_city text, departure_at timestamptz,
  trip_status text, driver_name text, driver_phone text, vehicle text, plate text, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return query select b.id, b.trip_id, b.seats, b.total_lyd, b.pay_method, b.status,
      t.from_city, t.to_city, t.departure_at, t.status, p.full_name, p.phone,
      d.vehicle_make || ' ' || d.vehicle_model, d.plate, b.created_at
    from intercity_bookings b
    join intercity_trips t on t.id = b.trip_id
    join profiles p on p.id = t.driver_id
    join drivers d on d.id = t.driver_id
    where b.rider_id = auth.uid()
    order by t.departure_at desc limit 50;
end $f$;
revoke all on function public.intercity_my_bookings() from public, anon;
grant execute on function public.intercity_my_bookings() to authenticated;

-- 6) إلغاء حجز (قبل المغادرة بس) + استرداد كامل للرصيد
create or replace function public.intercity_cancel_booking(p_booking uuid)
returns intercity_bookings language plpgsql security definer set search_path to 'public' as $f$
declare v_bk intercity_bookings; v_trip intercity_trips;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into v_bk from intercity_bookings where id = p_booking and rider_id = auth.uid() for update;
  if not found then raise exception 'not_found'; end if;
  if v_bk.status <> 'booked' then raise exception 'invalid_transition'; end if;
  select * into v_trip from intercity_trips where id = v_bk.trip_id for update;
  if v_trip.status = 'completed' or v_trip.departure_at <= now() then raise exception 'trip_departed'; end if;
  update intercity_bookings set status = 'cancelled', cancelled_at = now()
    where id = p_booking returning * into v_bk;
  if v_trip.status = 'open' then
    update intercity_trips set seats_taken = greatest(seats_taken - v_bk.seats, 0) where id = v_trip.id;
  end if;
  perform _intercity_refund(v_bk);
  return v_bk;
end $f$;
revoke all on function public.intercity_cancel_booking(uuid) from public, anon;
grant execute on function public.intercity_cancel_booking(uuid) to authenticated;

-- 7) رحلاتى كسائق + قائمة الركاب لكل رحلة
create or replace function public.intercity_driver_trips()
returns json language plpgsql stable security definer set search_path to 'public' as $f$
declare v_drv drivers;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into v_drv from drivers where id = auth.uid();
  if not found then raise exception 'driver_not_approved'; end if;
  return (select coalesce(json_agg(x), '[]'::json) from (
    select t.id, t.from_city, t.to_city, t.departure_at, t.seats_total, t.seats_taken,
      t.price_per_seat, t.status, t.note, t.created_at,
      (select coalesce(json_agg(json_build_object(
          'booking_id', b.id, 'rider_name', p.full_name, 'rider_phone', p.phone,
          'seats', b.seats, 'total_lyd', b.total_lyd, 'pay_method', b.pay_method,
          'status', b.status)), '[]'::json)
       from intercity_bookings b join profiles p on p.id = b.rider_id
       where b.trip_id = t.id and b.status = 'booked') as passengers
    from intercity_trips t where t.driver_id = auth.uid()
    order by t.departure_at desc limit 50) x);
end $f$;
revoke all on function public.intercity_driver_trips() from public, anon;
grant execute on function public.intercity_driver_trips() to authenticated;

-- 8) السائق يلغى رحلته: استرداد كامل لكل حجز رصيد سارى + إشعار الركاب
create or replace function public.intercity_cancel_trip(p_trip uuid)
returns intercity_trips language plpgsql security definer set search_path to 'public' as $f$
declare v_trip intercity_trips; v_bk intercity_bookings;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into v_trip from intercity_trips where id = p_trip and driver_id = auth.uid() for update;
  if not found then raise exception 'not_found'; end if;
  if v_trip.status <> 'open' then raise exception 'invalid_transition'; end if;
  update intercity_trips set status = 'cancelled' where id = p_trip returning * into v_trip;
  for v_bk in select * from intercity_bookings where trip_id = p_trip and status = 'booked' for update loop
    update intercity_bookings set status = 'cancelled', cancelled_at = now()
      where id = v_bk.id returning * into v_bk;
    perform _intercity_refund(v_bk);
    perform _notify(v_bk.rider_id, 'intercity', 'اتلغت رحلة بين المدن',
      'السائق لغى رحلة ' || v_trip.from_city || ' ← ' || v_trip.to_city ||
      case when v_bk.pay_method = 'credit' then ' — رجعلك رصيدك كامل' else '' end, null);
  end loop;
  return v_trip;
end $f$;
revoke all on function public.intercity_cancel_trip(uuid) from public, anon;
grant execute on function public.intercity_cancel_trip(uuid) to authenticated;

-- 9) السائق يتمّم الرحلة بعد المغادرة: عمولة ١٠٪ على الإجمالى +
-- أرباح حجوزات الرصيد فى driver_cash_ledger (نمط 010: ride_id=NULL).
create or replace function public.intercity_complete_trip(p_trip uuid)
returns intercity_trips language plpgsql security definer set search_path to 'public' as $f$
declare v_trip intercity_trips; v_total numeric; v_credit numeric; v_comm numeric;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into v_trip from intercity_trips where id = p_trip and driver_id = auth.uid() for update;
  if not found then raise exception 'not_found'; end if;
  if v_trip.status <> 'open' then raise exception 'invalid_transition'; end if;
  if v_trip.departure_at > now() + interval '15 minutes' then raise exception 'too_early'; end if;
  select coalesce(sum(total_lyd), 0), coalesce(sum(total_lyd) filter (where pay_method = 'credit'), 0)
    into v_total, v_credit
    from intercity_bookings where trip_id = p_trip and status = 'booked';
  update intercity_trips set status = 'completed' where id = p_trip returning * into v_trip;
  if v_total > 0 then
    v_comm := round(v_total * _setting_num('commission_pct', 10) / 100, 2);
    if v_comm > 0 then
      insert into driver_cash_ledger(driver_id, kind, amount, ride_id, note)
      values (auth.uid(), 'commission', v_comm, null,
              'عمولة رحلة بين المدن ' || p_trip::text);
    end if;
    if v_credit > 0 then
      insert into driver_cash_ledger(driver_id, kind, amount, ride_id, note)
      values (auth.uid(), 'adjust', -v_credit, null,
              'رحلة بين المدن بالرصيد ' || p_trip::text || ' — الصافى للسائق = الرصيد − العمولة');
    end if;
  end if;
  return v_trip;
end $f$;
revoke all on function public.intercity_complete_trip(uuid) from public, anon;
grant execute on function public.intercity_complete_trip(uuid) to authenticated;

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

-- 018: فتح التسجيل للجميع — إلغاء شرط الدعوة.
--
-- اللى اتلقى فى البحث (موثّق فى v7/REPORT.md):
-- * العميل ما فيهوش أى حقل دعوة أصلًا — استمارة التسجيل إيميل + كلمة سر
--   + اسم (+ كود إحالة اختيارى، وده نظام تانى خالص ومقصود يفضل).
-- * القفل على الخادم: api.ts بيربط رسالة "Database error saving new user"
--   بخطأ signup_closed («التسجيل بدعوة فقط») — ودى العلامة الكلاسيكية
--   لتريجر إنشاء الملف (handle_new_user) على auth.users بيرفض أى إيميل
--   مش موجود فى جدول دعوات. تعريف التريجر ده فى المخطط الأصلى ومش
--   موجود فى أى ملف محلى، عشان كده الملف ده دفاعى بالكامل:
--
-- الإستراتيجية (من غير ما نلمس التريجر المجهول ولا نكسّر إنشاء الملف):
-- 1) تريجر BEFORE INSERT جديد على auth.users اسمه aaa_open_signup
--    (بيتنفذ قبل أى تريجر تانى — الترتيب أبجدى) بيضيف إيميل المسجّل
--    تلقائيًا لجدول الدعوات لو الجدول موجود — ففحص الدعوة الأصلى
--    بينجح دايمًا، وإنشاء الملف بيكمل زى ما هو، والدعوات اللى الإدارة
--    بتبعتها بتفضل شغالة وبتتسجل «مسجّلة» عادى.
-- 2) لو فيه مفتاح إعدادات شبه invite فى app_settings بيتحط false.
-- 3) RAISE NOTICE بيطبع التريجرات والدوال اللى على auth.users عشان
--    اللى بيطبّق يشوف آلية القفل بعينه فى نتيجة التشغيل.
-- كل الخطوات محروسة بـ DO blocks و EXCEPTION — الملف بيعدّى نضيف حتى
-- لو الآلية مختلفة، ومستحيل يكسّر تسجيل شغال.
-- Rollback: 018_rollback.sql

-- 0) تقرير تشخيصى: اطبع تريجرات auth.users ودوالها
do $$
declare r record;
begin
  for r in
    select t.tgname as trigger_name, p.proname as function_name
    from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
    join pg_namespace n on n.oid = c.relnamespace
    join pg_proc p on p.oid = t.tgfoid
    where n.nspname = 'auth' and c.relname = 'users' and not t.tgisinternal
  loop
    raise notice 'auth.users trigger: % -> function %', r.trigger_name, r.function_name;
  end loop;
  for r in
    select p.proname as function_name
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and pg_get_functiondef(p.oid) ilike '%invite%'
  loop
    raise notice 'public function mentioning invite: %', r.function_name;
  end loop;
end $$;

-- 1) دالة الإضافة التلقائية للدعوات (داخلية)
create or replace function public._open_signup_autoinvite()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
declare
  v_table text; v_sql text;
begin
  -- دور على جدول دعوات: اسم فيه invite وفيه عمود email نصى
  select c.relname into v_table
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  join pg_attribute a on a.attrelid = c.oid and a.attname = 'email' and not a.attisdropped
  where n.nspname = 'public' and c.relkind = 'r' and c.relname ilike '%invite%'
  order by c.relname limit 1;
  if v_table is not null and new.email is not null then
    v_sql := format('insert into public.%I(email) values ($1) on conflict do nothing', v_table);
    begin
      execute v_sql using new.email;
    exception when others then
      -- أى اختلاف فى شكل الجدول (أعمدة إلزامية تانية) ما يوقّعش التسجيل
      null;
    end;
  end if;
  return new;
end $f$;
revoke all on function public._open_signup_autoinvite() from public, anon, authenticated;

drop trigger if exists aaa_open_signup on auth.users;
create trigger aaa_open_signup
  before insert on auth.users
  for each row execute function public._open_signup_autoinvite();

-- 2) أى مفتاح إعدادات «دعوة فقط» فى app_settings يتحط false
do $$
begin
  if exists (select 1 from information_schema.tables
             where table_schema = 'public' and table_name = 'app_settings') then
    update public.app_settings set value = 'false'::jsonb, updated_at = now()
    where key ilike '%invite%only%' or key ilike '%signup%invite%' or key = 'invite_only';
  end if;
exception when others then
  null; -- app_settings بشكل مختلف — تجاهل
end $$;

-- ملحوظة للمراجعة اليدوية (لو التسجيل فضل مقفول بعد الملف ده):
-- الآلية البديلة الوحيدة المعروفة هى إن handle_new_user نفسه بيقرأ
-- كود دعوة من raw_user_meta_data — فى الحالة دى الحل هو تعديل جسم
-- الدالة يدويًا من SQL Editor وحذف شرط الـ invite بس، والإبقاء على
-- جزء إنشاء الـ profile زى ما هو. نتيجة الـ NOTICE فوق بتوضح اسم
-- الدالة المسؤولة بالظبط.

