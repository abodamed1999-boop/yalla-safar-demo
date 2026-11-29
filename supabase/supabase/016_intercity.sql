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
