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
