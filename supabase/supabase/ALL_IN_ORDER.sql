-- 010: ride credit on Neon's wallet_ledger (charge-on-completion),
-- promo codes, app settings, notifications centre.
-- Additive only. Neon's 001-004 are LIVE and are NOT recreated, modified
-- or re-run here: topups / wallet_ledger / driver_cash_ledger and the
-- my_wallet / request_topup / admin_decide_topup / my_cash_owed /
-- admin_settle_driver RPCs already exist. This file only ADDS a unique
-- partial index on wallet_ledger plus its own tables/columns/RPCs.
-- request_ride is NOT touched; the new entry point is request_ride3.
-- No new rides.status values are introduced.
-- Rollback: 010_rollback.sql
--
-- ACCOUNTING NOTE (credit rides): on completion Neon's rides_commission
-- trigger already writes driver_cash_ledger 'commission' +10% of fare
-- with ride_id = the ride (ride_id is UNIQUE there). The settle trigger
-- below therefore writes the driver's credit-ride 'adjust' row with
-- ride_id = NULL (ride uuid goes in note) and amount = -fare_lyd, so the
-- driver's net ledger position for the ride is -(fare - 10%), i.e. the
-- platform owes the driver fare minus commission.

-- 1) tables (RPC-only: RLS on, no direct grants to anon/authenticated)
create table if not exists public.app_settings (
  key text primary key,
  value jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.app_settings enable row level security;
revoke all on public.app_settings from anon, authenticated;

-- live-compat: an app_settings table may already exist from an earlier
-- builder with value as text and no updated_at — normalize it.
alter table public.app_settings add column if not exists updated_at timestamptz not null default now();
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema='public' and table_name='app_settings'
               and column_name='value' and data_type <> 'jsonb') then
    alter table public.app_settings alter column value type jsonb using value::jsonb;
  end if;
end $$;

create table if not exists public.promo_codes (
  code text primary key,
  kind text not null check (kind in ('pct','fixed')),
  value numeric not null check (value >= 0),
  max_uses int,
  used_count int not null default 0,
  active boolean not null default true,
  expires_at timestamptz,
  created_at timestamptz not null default now()
);
alter table public.promo_codes enable row level security;
revoke all on public.promo_codes from anon, authenticated;

create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  kind text not null,
  title text not null,
  body text,
  ride_id uuid references public.rides(id),
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.notifications enable row level security;
revoke all on public.notifications from anon, authenticated;

-- 2) new columns on rides (fare_lyd stores the FINAL, post-discount fare;
-- discount_lyd stores the discount that was applied)
alter table public.rides add column if not exists pay_method text not null default 'cash' check (pay_method in ('cash','credit'));
alter table public.rides add column if not exists promo_code text;
alter table public.rides add column if not exists discount_lyd numeric not null default 0;
alter table public.rides add column if not exists scheduled_at timestamptz;

-- 3) exactly-once backstop for credit charges: at most one 'ride_charge'
-- row per ride in Neon's wallet_ledger (the settle trigger also guards
-- with NOT EXISTS before inserting).
create unique index if not exists wallet_ledger_ride_charge_uidx
  on public.wallet_ledger(ride_id)
  where kind = 'ride_charge' and ride_id is not null;

-- 4) settings seeds. pay_gateways stay DISABLED until Abdo has a real
-- merchant account for each gateway — never fake a gateway charge.
insert into public.app_settings(key, value) values
  ('commission_pct', '10'::jsonb),
  ('referral_bonus_lyd', '5'::jsonb),
  ('pay_gateways', '{"sadad":{"enabled":false,"merchant_id":"","note":"يحتاج حساب تاجر"},"tadawul":{"enabled":false,"merchant_id":"","note":"يحتاج حساب تاجر"},"onepay":{"enabled":false,"merchant_id":"","note":"يحتاج حساب تاجر"},"local_cards":{"enabled":false,"merchant_id":"","note":"يحتاج حساب تاجر"}}'::jsonb)
on conflict (key) do nothing;

-- 5) internal helpers (not callable by any client role)
create or replace function public._setting_num(p_key text, p_default numeric)
returns numeric language sql stable security definer set search_path to 'public' as $f$
  select coalesce((select (value::jsonb #>> '{}')::numeric from public.app_settings where key = p_key), p_default);
$f$;
revoke all on function public._setting_num(text, numeric) from public, anon, authenticated;

create or replace function public._notify(p_user uuid, p_kind text, p_title text, p_body text, p_ride uuid)
returns void language plpgsql security definer set search_path to 'public' as $f$
begin
  if p_user is null then return; end if;
  insert into notifications(user_id, kind, title, body, ride_id)
  values (p_user, p_kind, p_title, p_body, p_ride);
end $f$;
revoke all on function public._notify(uuid, text, text, text, uuid) from public, anon, authenticated;

-- 6) notification centre (list/read side; creation is server-side via _notify)
create or replace function public.notif_list()
returns table(id uuid, kind text, title text, body text, ride_id uuid, is_read boolean, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return query select n.id, n.kind, n.title, n.body, n.ride_id, n.is_read, n.created_at
    from notifications n where n.user_id = auth.uid()
    order by n.created_at desc limit 50;
end $f$;
revoke all on function public.notif_list() from public, anon;
grant execute on function public.notif_list() to authenticated;

create or replace function public.notif_mark_read(p_id uuid)
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  update notifications set is_read = true where id = p_id and user_id = auth.uid();
  return found;
end $f$;
revoke all on function public.notif_mark_read(uuid) from public, anon;
grant execute on function public.notif_mark_read(uuid) to authenticated;

create or replace function public.notif_mark_all()
returns int language plpgsql security definer set search_path to 'public' as $f$
declare v_n int;
begin
  update notifications set is_read = true where user_id = auth.uid() and is_read = false;
  get diagnostics v_n = row_count;
  return v_n;
end $f$;
revoke all on function public.notif_mark_all() from public, anon;
grant execute on function public.notif_mark_all() to authenticated;

-- 7) promo preview: pure calculation, NO side effects (used_count is only
-- incremented by request_ride3 when a ride is actually created).
create or replace function public.promo_preview(p_code text, p_fare numeric)
returns json language plpgsql stable security definer set search_path to 'public' as $f$
declare v_promo promo_codes; v_discount numeric := 0;
begin
  if p_code is null or length(trim(p_code)) = 0 or p_fare is null or p_fare < 0 then
    return json_build_object('valid', false, 'discount', 0, 'final_fare', coalesce(p_fare, 0), 'reason', 'promo_invalid');
  end if;
  select * into v_promo from promo_codes where code = upper(trim(p_code));
  if not found or not v_promo.active
     or (v_promo.expires_at is not null and v_promo.expires_at <= now())
     or (v_promo.max_uses is not null and v_promo.used_count >= v_promo.max_uses) then
    return json_build_object('valid', false, 'discount', 0, 'final_fare', p_fare, 'reason', 'promo_invalid');
  end if;
  if v_promo.kind = 'pct' then
    v_discount := round(p_fare * v_promo.value / 100, 2);
  else
    v_discount := v_promo.value;
  end if;
  v_discount := least(v_discount, p_fare);
  return json_build_object('valid', true, 'discount', v_discount, 'final_fare', p_fare - v_discount, 'reason', null);
end $f$;
revoke all on function public.promo_preview(text, numeric) from public, anon;
grant execute on function public.promo_preview(text, numeric) to authenticated;

-- 8) request a ride v3: 001 validations verbatim, then pay method,
-- promo discount, credit balance check and scheduling.
-- (No _log call here, per the v6 contract.)
create or replace function public.request_ride3(p_type text, p_pickup_lat double precision, p_pickup_lng double precision, p_pickup_label text, p_dropoff_lat double precision, p_dropoff_lng double precision, p_dropoff_label text, p_distance_m integer, p_duration_s integer, p_pay_method text default 'cash', p_promo text default null, p_scheduled_at timestamptz default null)
returns rides language plpgsql security definer set search_path to 'public' as $f$
declare v_fare numeric; v_ride rides; v_air double precision;
        v_code text; v_promo promo_codes; v_discount numeric := 0; v_bal numeric;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if current_role_of() <> 'rider' then raise exception 'riders_only'; end if;
  if abs(p_pickup_lat) > 90 or abs(p_dropoff_lat) > 90 or abs(p_pickup_lng) > 180 or abs(p_dropoff_lng) > 180 then raise exception 'bad_coordinates'; end if;
  -- rate limit: at most 5 requests per rider per 10 minutes
  if (select count(*) from rides where rider_id = auth.uid() and requested_at > now() - interval '10 minutes') >= 5 then raise exception 'too_many_requests'; end if;
  v_air := haversine_m(p_pickup_lat, p_pickup_lng, p_dropoff_lat, p_dropoff_lng);
  if v_air < 100 then raise exception 'trip_too_short'; end if;
  if v_air > 60000 then raise exception 'trip_too_long'; end if;
  -- client supplies route distance and time; keep them inside a realistic road envelope
  if p_distance_m < v_air * 0.95 or p_distance_m > v_air * 2.5 + 1500 then raise exception 'distance_mismatch'; end if;
  if p_duration_s is null or p_duration_s < p_distance_m / 30.0 or p_duration_s > p_distance_m / 2.0 + 600 then raise exception 'distance_mismatch'; end if;
  v_fare := quote_fare(p_type, p_distance_m, p_duration_s);
  if v_fare is null then raise exception 'unknown_ride_type'; end if;
  -- pay method
  if p_pay_method is null or p_pay_method not in ('cash','credit') then raise exception 'bad_pay_method'; end if;
  -- promo code (an empty string is treated as "no code")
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
  -- credit rides are only balance-checked here; the charge itself happens
  -- exactly once, on completion, in settle_credit_ride() below.
  if p_pay_method = 'credit' then
    select coalesce(sum(amount), 0) into v_bal from wallet_ledger where user_id = auth.uid();
    if coalesce(v_bal, 0) < v_fare then raise exception 'insufficient_credit'; end if;
  end if;
  -- scheduling: never in the past (5 minutes of slack for clock drift)
  if p_scheduled_at is not null and p_scheduled_at < now() - interval '5 minutes' then raise exception 'bad_schedule'; end if;
  insert into rides(rider_id, ride_type, pickup_lat, pickup_lng, pickup_label, dropoff_lat, dropoff_lng, dropoff_label, distance_m, duration_s, fare_lyd, pay_method, promo_code, discount_lyd, scheduled_at)
  values (auth.uid(), p_type, p_pickup_lat, p_pickup_lng, left(p_pickup_label,200), p_dropoff_lat, p_dropoff_lng, left(p_dropoff_label,200), p_distance_m, p_duration_s, v_fare, p_pay_method, v_code, v_discount, p_scheduled_at) returning * into v_ride;
  return v_ride;
end $f$;
revoke all on function public.request_ride3(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz) from public, anon;
grant execute on function public.request_ride3(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz) to authenticated;

-- 9) settle a credit ride on completion, exactly once: charge the rider's
-- wallet_ledger and record the driver's platform-held earnings.
-- driver_cash_ledger.ride_id is UNIQUE and Neon's commission trigger has
-- already claimed it for this ride, so the 'adjust' row MUST use
-- ride_id = NULL with the ride uuid in note.
create or replace function public.settle_credit_ride()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  if new.fare_lyd is not null and new.fare_lyd <> 0 then
    insert into wallet_ledger(user_id, kind, amount, ride_id, note)
    select new.rider_id, 'ride_charge', -new.fare_lyd, new.id, 'دفع رحلة بالرصيد'
    where not exists (
      select 1 from wallet_ledger
      where ride_id = new.id and kind = 'ride_charge'
    );
    if new.driver_id is not null then
      insert into driver_cash_ledger(driver_id, kind, amount, ride_id, note)
      values (new.driver_id, 'adjust', -new.fare_lyd, null,
        'رحلة بالرصيد ' || new.id::text || ' — أجرة محفوظة عند المنصة، الصافي للسائق = الأجرة − عمولة ١٠٪ التلقائية');
    end if;
    perform _notify(new.rider_id, 'payment', 'اتدفعت رحلتك من رصيدك',
      'اتخصم ' || new.fare_lyd || ' د.ل من رصيدك', new.id);
  end if;
  return new;
end $f$;
revoke all on function public.settle_credit_ride() from public, anon, authenticated;

drop trigger if exists rides_credit_settle on public.rides;
create trigger rides_credit_settle
  after update on public.rides
  for each row
  when (new.status = 'completed' and old.status is distinct from 'completed' and new.pay_method = 'credit')
  execute function public.settle_credit_ride();

-- 10) give the promo use back when a ride that consumed one is cancelled
-- (cancelled is terminal, so this fires at most once per ride).
create or replace function public.release_promo_on_cancel()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  update promo_codes set used_count = greatest(used_count - 1, 0)
    where code = new.promo_code;
  return new;
end $f$;
revoke all on function public.release_promo_on_cancel() from public, anon, authenticated;

drop trigger if exists rides_promo_release on public.rides;
create trigger rides_promo_release
  after update on public.rides
  for each row
  when (new.status = 'cancelled' and old.status is distinct from 'cancelled' and new.promo_code is not null)
  execute function public.release_promo_on_cancel();

-- 11) promo admin
create or replace function public.admin_promos()
returns table(code text, kind text, value numeric, max_uses int, used_count int, active boolean, expires_at timestamptz, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select pc.code, pc.kind, pc.value, pc.max_uses, pc.used_count, pc.active, pc.expires_at, pc.created_at
    from promo_codes pc order by pc.created_at desc;
end $f$;
revoke all on function public.admin_promos() from public, anon;
grant execute on function public.admin_promos() to authenticated;

create or replace function public.admin_promo_save(p_code text, p_kind text, p_value numeric, p_max_uses int, p_active boolean, p_expires_at timestamptz default null)
returns promo_codes language plpgsql security definer set search_path to 'public' as $f$
declare v_row promo_codes; v_code text;
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  v_code := upper(trim(coalesce(p_code, '')));
  if length(v_code) = 0 or p_kind is null or p_kind not in ('pct','fixed')
     or p_value is null or p_value < 0 or (p_kind = 'pct' and p_value > 100) then
    raise exception 'bad_promo';
  end if;
  insert into promo_codes(code, kind, value, max_uses, active, expires_at)
  values (v_code, p_kind, p_value, p_max_uses, coalesce(p_active, true), p_expires_at)
  on conflict (code) do update set kind = excluded.kind, value = excluded.value,
    max_uses = excluded.max_uses, active = excluded.active, expires_at = excluded.expires_at
  returning * into v_row;
  return v_row;
end $f$;
revoke all on function public.admin_promo_save(text, text, numeric, integer, boolean, timestamptz) from public, anon;
grant execute on function public.admin_promo_save(text, text, numeric, integer, boolean, timestamptz) to authenticated;

create or replace function public.admin_promo_delete(p_code text)
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  delete from promo_codes where code = upper(trim(coalesce(p_code, '')));
  return found;
end $f$;
revoke all on function public.admin_promo_delete(text) from public, anon;
grant execute on function public.admin_promo_delete(text) to authenticated;

-- 12) admin settings + daily report
create or replace function public.admin_settings()
returns json language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return (select coalesce(json_object_agg(key, value), '{}'::json) from app_settings);
end $f$;
revoke all on function public.admin_settings() from public, anon;
grant execute on function public.admin_settings() to authenticated;

create or replace function public.admin_setting_set(p_key text, p_value jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  if p_key is null or p_key not in ('commission_pct','referral_bonus_lyd','pay_gateways') then raise exception 'bad_setting'; end if;
  insert into app_settings(key, value, updated_at) values (p_key, p_value, now())
  on conflict (key) do update set value = excluded.value, updated_at = now();
  return p_value;
end $f$;
revoke all on function public.admin_setting_set(text, jsonb) from public, anon;
grant execute on function public.admin_setting_set(text, jsonb) to authenticated;

create or replace function public.admin_report(p_days int default 14)
returns table(day date, rides int, completed int, revenue numeric, cash_lyd numeric, credit_lyd numeric)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_days int := coalesce(p_days, 14);
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query
    select g.d::date,
      (select count(*)::int from rides r where r.requested_at::date = g.d::date),
      (select count(*)::int from rides r where r.requested_at::date = g.d::date and r.status = 'completed'),
      (select coalesce(sum(r.fare_lyd), 0) from rides r where r.requested_at::date = g.d::date and r.status = 'completed'),
      (select coalesce(sum(r.fare_lyd), 0) from rides r where r.requested_at::date = g.d::date and r.status = 'completed' and r.pay_method = 'cash'),
      (select coalesce(sum(r.fare_lyd), 0) from rides r where r.requested_at::date = g.d::date and r.status = 'completed' and r.pay_method = 'credit')
    from generate_series(current_date - (v_days - 1), current_date, interval '1 day') as g(d)
    order by g.d;
end $f$;
revoke all on function public.admin_report(integer) from public, anon;
grant execute on function public.admin_report(integer) to authenticated;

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

-- 012: per-ride chat, ride-status notifications trigger, support tickets.
-- Additive only. Rollback: 012_rollback.sql
--
-- DEPENDENCY: this migration requires 010 to be applied first — the
-- notifications table and the _notify() helper are created by 010 and are
-- NOT recreated here.
--
-- rides.status values used below ('accepted','arrived','in_progress',
-- 'completed','cancelled') are the existing ones from 001-003; no new
-- status values are introduced.

-- 1) ride chat messages (RPC-only: RLS on, no direct grants)
create table if not exists public.ride_messages (
  id uuid primary key default gen_random_uuid(),
  ride_id uuid not null references public.rides(id) on delete cascade,
  sender_id uuid not null references public.profiles(id),
  body text not null check (char_length(body) between 1 and 500),
  created_at timestamptz not null default now()
);
alter table public.ride_messages enable row level security;
revoke all on public.ride_messages from anon, authenticated;

create or replace function public.chat_list(p_ride uuid)
returns table(id uuid, sender_id uuid, mine boolean, body text, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_ride rides;
begin
  select * into v_ride from rides where id = p_ride;
  if not found or (auth.uid() is distinct from v_ride.rider_id and auth.uid() is distinct from v_ride.driver_id) then
    raise exception 'not_found';
  end if;
  return query select m.id, m.sender_id, (m.sender_id = auth.uid()) as mine, m.body, m.created_at
    from ride_messages m where m.ride_id = p_ride
    order by m.created_at asc limit 100;
end $f$;
revoke all on function public.chat_list(uuid) from public, anon;
grant execute on function public.chat_list(uuid) to authenticated;

create or replace function public.chat_send(p_ride uuid, p_body text)
returns ride_messages language plpgsql security definer set search_path to 'public' as $f$
declare v_ride rides; v_msg ride_messages; v_body text; v_other uuid;
begin
  select * into v_ride from rides where id = p_ride;
  if not found or (auth.uid() is distinct from v_ride.rider_id and auth.uid() is distinct from v_ride.driver_id) then
    raise exception 'not_found';
  end if;
  if v_ride.status not in ('accepted','arrived','in_progress') then raise exception 'invalid_transition'; end if;
  v_body := trim(coalesce(p_body, ''));
  if length(v_body) = 0 or length(v_body) > 500 then raise exception 'bad_message'; end if;
  insert into ride_messages(ride_id, sender_id, body)
  values (p_ride, auth.uid(), v_body) returning * into v_msg;
  v_other := case when auth.uid() = v_ride.rider_id then v_ride.driver_id else v_ride.rider_id end;
  perform _notify(v_other, 'chat', 'رسالة جديدة في رحلتك', left(v_body, 80), p_ride);
  return v_msg;
end $f$;
revoke all on function public.chat_send(uuid, text) from public, anon;
grant execute on function public.chat_send(uuid, text) to authenticated;

-- 2) notify the rider (and, on cancellation, the driver) whenever a
-- ride's status changes. Uses _notify() + notifications from 010.
create or replace function public._ride_status_notify()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  if new.status is distinct from old.status then
    case new.status::text
      when 'accepted' then
        perform _notify(new.rider_id, 'ride', 'قبل السائق رحلتك', null, new.id);
      when 'arrived' then
        perform _notify(new.rider_id, 'ride', 'السائق وصل', null, new.id);
      when 'in_progress' then
        perform _notify(new.rider_id, 'ride', 'بدأت رحلتك', null, new.id);
      when 'completed' then
        perform _notify(new.rider_id, 'ride', 'اكتملت رحلتك', null, new.id);
      when 'cancelled' then
        perform _notify(new.rider_id, 'ride', 'اتلغت رحلتك', null, new.id);
        if new.driver_id is not null then
          perform _notify(new.driver_id, 'ride', 'اتلغت الرحلة', null, new.id);
        end if;
      else
        null;
    end case;
  end if;
  return new;
end $f$;
revoke all on function public._ride_status_notify() from public, anon, authenticated;

drop trigger if exists rides_status_notify on public.rides;
create trigger rides_status_notify
  after update of status on public.rides
  for each row execute function public._ride_status_notify();

-- 3) support tickets (RPC-only: RLS on, no direct grants)
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  subject text not null,
  body text not null,
  status text not null default 'open' check (status in ('open','answered','closed')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.support_tickets enable row level security;
revoke all on public.support_tickets from anon, authenticated;

create table if not exists public.ticket_replies (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references public.support_tickets(id) on delete cascade,
  sender_id uuid not null references public.profiles(id),
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now()
);
alter table public.ticket_replies enable row level security;
revoke all on public.ticket_replies from anon, authenticated;

create or replace function public.ticket_create(p_subject text, p_body text)
returns support_tickets language plpgsql security definer set search_path to 'public' as $f$
declare v_t support_tickets;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if length(trim(coalesce(p_subject, ''))) = 0 or length(trim(coalesce(p_body, ''))) = 0 then raise exception 'bad_ticket'; end if;
  insert into support_tickets(user_id, subject, body)
  values (auth.uid(), left(trim(p_subject), 200), left(trim(p_body), 2000))
  returning * into v_t;
  return v_t;
end $f$;
revoke all on function public.ticket_create(text, text) from public, anon;
grant execute on function public.ticket_create(text, text) to authenticated;

create or replace function public.my_tickets()
returns table(id uuid, subject text, body text, status text, created_at timestamptz, updated_at timestamptz, replies int)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return query select t.id, t.subject, t.body, t.status, t.created_at, t.updated_at,
      (select count(*)::int from ticket_replies tr where tr.ticket_id = t.id)
    from support_tickets t where t.user_id = auth.uid()
    order by t.created_at desc;
end $f$;
revoke all on function public.my_tickets() from public, anon;
grant execute on function public.my_tickets() to authenticated;

create or replace function public.ticket_replies_list(p_ticket uuid)
returns table(id uuid, sender_id uuid, mine boolean, body text, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_t support_tickets;
begin
  select * into v_t from support_tickets where id = p_ticket;
  if not found or (v_t.user_id <> auth.uid() and not is_admin()) then raise exception 'not_found'; end if;
  return query select tr.id, tr.sender_id, (tr.sender_id = auth.uid()) as mine, tr.body, tr.created_at
    from ticket_replies tr where tr.ticket_id = p_ticket
    order by tr.created_at asc;
end $f$;
revoke all on function public.ticket_replies_list(uuid) from public, anon;
grant execute on function public.ticket_replies_list(uuid) to authenticated;

create or replace function public.ticket_reply(p_ticket uuid, p_body text)
returns ticket_replies language plpgsql security definer set search_path to 'public' as $f$
declare v_t support_tickets; v_r ticket_replies; v_body text;
begin
  select * into v_t from support_tickets where id = p_ticket and user_id = auth.uid();
  if not found then raise exception 'not_found'; end if;
  if v_t.status = 'closed' then raise exception 'invalid_transition'; end if;
  v_body := trim(coalesce(p_body, ''));
  if length(v_body) = 0 or length(v_body) > 1000 then raise exception 'bad_ticket'; end if;
  insert into ticket_replies(ticket_id, sender_id, body)
  values (p_ticket, auth.uid(), v_body) returning * into v_r;
  update support_tickets set status = 'open', updated_at = now() where id = p_ticket;
  return v_r;
end $f$;
revoke all on function public.ticket_reply(uuid, text) from public, anon;
grant execute on function public.ticket_reply(uuid, text) to authenticated;

create or replace function public.admin_tickets()
returns table(id uuid, user_id uuid, full_name text, subject text, status text, created_at timestamptz, updated_at timestamptz, replies int)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select t.id, t.user_id, p.full_name, t.subject, t.status, t.created_at, t.updated_at,
      (select count(*)::int from ticket_replies tr where tr.ticket_id = t.id)
    from support_tickets t join profiles p on p.id = t.user_id
    order by (t.status = 'open') desc, t.created_at desc limit 50;
end $f$;
revoke all on function public.admin_tickets() from public, anon;
grant execute on function public.admin_tickets() to authenticated;

create or replace function public.admin_ticket_reply(p_ticket uuid, p_body text, p_close boolean default false)
returns ticket_replies language plpgsql security definer set search_path to 'public' as $f$
declare v_t support_tickets; v_r ticket_replies; v_body text;
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  select * into v_t from support_tickets where id = p_ticket;
  if not found then raise exception 'not_found'; end if;
  v_body := trim(coalesce(p_body, ''));
  if length(v_body) = 0 or length(v_body) > 1000 then raise exception 'bad_ticket'; end if;
  insert into ticket_replies(ticket_id, sender_id, body)
  values (p_ticket, auth.uid(), v_body) returning * into v_r;
  update support_tickets
    set status = case when coalesce(p_close, false) then 'closed' else 'answered' end,
        updated_at = now()
    where id = p_ticket;
  perform _notify(v_t.user_id, 'support', 'رد على تذكرتك', v_t.subject, null);
  return v_r;
end $f$;
revoke all on function public.admin_ticket_reply(uuid, text, boolean) from public, anon;
grant execute on function public.admin_ticket_reply(uuid, text, boolean) to authenticated;

-- 013: mutual rating (driver rates the rider) and the v6 driver
-- earnings summary, built on Neon's driver_cash_ledger.
-- Additive only. Depends on 010 (rides.pay_method cash/credit).
-- Rollback: 013_rollback.sql

-- 1) driver_rating column (the rider's own rating column, rider_rating,
-- already exists in the base schema and is not touched)
alter table public.rides add column if not exists driver_rating smallint check (driver_rating between 1 and 5);

-- 2) driver rates the rider after a completed trip (same semantics as
-- v5: completed ride only, once; bad_rating / invalid_transition).
create or replace function public.rate_rider(p_ride uuid, p_stars int)
returns rides language plpgsql security definer set search_path to 'public' as $f$
declare r rides;
begin
  if p_stars is null or p_stars not between 1 and 5 then raise exception 'bad_rating'; end if;
  update rides set driver_rating = p_stars
    where id = p_ride and driver_id = auth.uid() and status = 'completed' and driver_rating is null
    returning * into r;
  if not found then raise exception 'invalid_transition'; end if;
  return r;
end $f$;
revoke all on function public.rate_rider(uuid, integer) from public, anon;
grant execute on function public.rate_rider(uuid, integer) to authenticated;

-- 3) driver earnings: completed-ride totals per period (by requested_at),
-- split cash/credit by pay_method and summing the FINAL fare_lyd, plus
-- the driver's live cash-ledger position and recent ledger history.
-- cash_owed is the raw sum of driver_cash_ledger: commissions owed to
-- the platform minus settlements and credit-ride earnings held by the
-- platform — a negative total means the platform owes the driver.
create or replace function public.driver_earnings()
returns json language plpgsql security definer set search_path to 'public' as $f$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'not_authenticated'; end if;
  return json_build_object(
    'today', (select json_build_object(
        'count', count(*),
        'cash', coalesce(sum(fare_lyd) filter (where pay_method = 'cash'), 0),
        'credit', coalesce(sum(fare_lyd) filter (where pay_method = 'credit'), 0),
        'total', coalesce(sum(fare_lyd), 0))
      from rides where driver_id = v_uid and status = 'completed' and requested_at >= current_date),
    'week', (select json_build_object(
        'count', count(*),
        'cash', coalesce(sum(fare_lyd) filter (where pay_method = 'cash'), 0),
        'credit', coalesce(sum(fare_lyd) filter (where pay_method = 'credit'), 0),
        'total', coalesce(sum(fare_lyd), 0))
      from rides where driver_id = v_uid and status = 'completed' and requested_at >= now() - interval '7 days'),
    'month', (select json_build_object(
        'count', count(*),
        'cash', coalesce(sum(fare_lyd) filter (where pay_method = 'cash'), 0),
        'credit', coalesce(sum(fare_lyd) filter (where pay_method = 'credit'), 0),
        'total', coalesce(sum(fare_lyd), 0))
      from rides where driver_id = v_uid and status = 'completed' and requested_at >= now() - interval '30 days'),
    'cash_owed', coalesce((select sum(amount) from driver_cash_ledger where driver_id = v_uid), 0),
    'ledger', coalesce((select json_agg(t) from (
      select kind, amount, note, created_at
      from driver_cash_ledger where driver_id = v_uid order by created_at desc, id desc limit 20) t), '[]'::json));
end $f$;
revoke all on function public.driver_earnings() from public, anon;
grant execute on function public.driver_earnings() to authenticated;
