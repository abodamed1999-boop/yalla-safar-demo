-- 011: referrals (automatic bonus on the referred rider's first
-- completed ride, paid into Neon's wallet_ledger as kind 'promo') and
-- due scheduled rides for drivers.
-- Additive only. Depends on 010 (app_settings + _setting_num + _notify).
-- Rollback: 011_rollback.sql

-- 1) referral columns on profiles
alter table public.profiles add column if not exists referral_code text unique;
alter table public.profiles add column if not exists referred_by uuid references public.profiles(id);
alter table public.profiles add column if not exists referral_bonus_done boolean not null default false;

-- 2) my referral code (created lazily), how many people used it, and the
-- current bonus amount.
create or replace function public.referral_me()
returns json language plpgsql security definer set search_path to 'public' as $f$
declare v_uid uuid := auth.uid(); v_code text;
begin
  if v_uid is null then raise exception 'not_authenticated'; end if;
  select referral_code into v_code from profiles where id = v_uid;
  if v_code is null then
    v_code := 'YS' || upper(substr(md5(v_uid::text), 1, 6));
    begin
      update profiles set referral_code = v_code where id = v_uid;
    exception when unique_violation then
      v_code := 'YS' || upper(substr(md5(v_uid::text || clock_timestamp()::text), 1, 6));
      update profiles set referral_code = v_code where id = v_uid;
    end;
  end if;
  return json_build_object(
    'code', v_code,
    'referred_count', (select count(*)::int from profiles where referred_by = v_uid),
    'bonus_lyd', _setting_num('referral_bonus_lyd', 5));
end $f$;
revoke all on function public.referral_me() from public, anon;
grant execute on function public.referral_me() to authenticated;

-- 3) attach someone's referral code before your first completed ride.
create or replace function public.apply_referral(p_code text)
returns json language plpgsql security definer set search_path to 'public' as $f$
declare v_me profiles; v_ref uuid; v_code text;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select id into v_ref from profiles where referral_code = upper(trim(coalesce(p_code, '')));
  if not found then raise exception 'bad_referral'; end if;
  if v_ref = auth.uid() then raise exception 'referral_self'; end if;
  select * into v_me from profiles where id = auth.uid();
  if v_me.referred_by is not null then raise exception 'referral_already'; end if;
  if exists (select 1 from rides where rider_id = auth.uid() and status = 'completed') then raise exception 'referral_late'; end if;
  -- generate the caller's own code too, if they don't have one yet
  v_code := v_me.referral_code;
  if v_code is null then
    v_code := 'YS' || upper(substr(md5(auth.uid()::text), 1, 6));
    begin
      update profiles set referred_by = v_ref, referral_code = v_code where id = auth.uid();
    exception when unique_violation then
      v_code := 'YS' || upper(substr(md5(auth.uid()::text || clock_timestamp()::text), 1, 6));
      update profiles set referred_by = v_ref, referral_code = v_code where id = auth.uid();
    end;
  else
    update profiles set referred_by = v_ref where id = auth.uid();
  end if;
  return json_build_object('ok', true);
end $f$;
revoke all on function public.apply_referral(text) from public, anon;
grant execute on function public.apply_referral(text) to authenticated;

-- 4) automatic bonus: when a referred rider completes their FIRST ride,
-- credit the referrer in wallet_ledger (kind 'promo', ride_id NULL) and
-- mark the rider done — no claim step. Fires once: after it runs,
-- referral_bonus_done is true, and any later completion also fails the
-- "no other completed ride" check.
create or replace function public.referral_bonus_on_ride()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
declare v_rider profiles; v_amt numeric;
begin
  select * into v_rider from profiles where id = new.rider_id;
  if found and v_rider.referred_by is not null and not v_rider.referral_bonus_done
     and not exists (select 1 from rides
                     where rider_id = new.rider_id and status = 'completed' and id <> new.id) then
    v_amt := _setting_num('referral_bonus_lyd', 5);
    if v_amt is not null and v_amt <> 0 then
      insert into wallet_ledger(user_id, kind, amount, ride_id, note)
      values (v_rider.referred_by, 'promo', v_amt, null, 'مكافأة إحالة — أول رحلة لصديق');
    end if;
    update profiles set referral_bonus_done = true where id = new.rider_id;
    perform _notify(v_rider.referred_by, 'referral', 'مكافأة إحالة',
      'جتك ' || v_amt || ' د.ل مكافأة إحالة', null);
  end if;
  return new;
end $f$;
revoke all on function public.referral_bonus_on_ride() from public, anon, authenticated;

drop trigger if exists rides_referral_bonus on public.rides;
create trigger rides_referral_bonus
  after update on public.rides
  for each row
  when (new.status = 'completed' and old.status is distinct from 'completed')
  execute function public.referral_bonus_on_ride();

-- 5) scheduled rides that are due (within 60 minutes) for online drivers
create or replace function public.open_scheduled()
returns table(id uuid, pickup_label text, dropoff_label text, distance_m int, duration_s int, fare_lyd numeric, pay_method text, scheduled_at timestamptz, pickup_lat double precision, pickup_lng double precision, dropoff_lat double precision, dropoff_lng double precision, ride_type text)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_drv drivers;
begin
  select * into v_drv from drivers where id = auth.uid();
  if not found or v_drv.status <> 'approved' then raise exception 'driver_not_approved'; end if;
  if not coalesce(v_drv.online, false) then raise exception 'driver_offline'; end if;
  return query select r.id, r.pickup_label, r.dropoff_label, r.distance_m, r.duration_s, r.fare_lyd, r.pay_method, r.scheduled_at,
      r.pickup_lat, r.pickup_lng, r.dropoff_lat, r.dropoff_lng, r.ride_type
    from rides r
    where r.status = 'requested' and r.driver_id is null
      and r.scheduled_at is not null
      and r.scheduled_at <= now() + interval '60 minutes'
    order by r.scheduled_at;
end $f$;
revoke all on function public.open_scheduled() from public, anon;
grant execute on function public.open_scheduled() to authenticated;
