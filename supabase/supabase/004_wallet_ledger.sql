-- 004: ride-credit ledger (NOT a stored-value e-wallet: credit is bought manually/sandbox, used only for rides), top-ups, driver cash-owed ledger. Additive. Rollback: 004_rollback.sql
create table if not exists public.topups (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  amount numeric(10,2) not null check (amount between 5 and 500),
  method text not null check (method in ('manual','sandbox')),
  status text not null default 'pending' check (status in ('pending','confirmed','rejected','expired')),
  provider_session text unique,
  note text,
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid
);
create table if not exists public.wallet_ledger (
  id bigserial primary key,
  user_id uuid not null references public.profiles(id),
  kind text not null check (kind in ('topup','ride_charge','ride_refund','adjust','promo')),
  amount numeric(10,2) not null check (amount <> 0),
  topup_id uuid unique references public.topups(id),
  ride_id uuid,
  note text,
  created_at timestamptz not null default now()
);
create table if not exists public.driver_cash_ledger (
  id bigserial primary key,
  driver_id uuid not null references public.drivers(id),
  kind text not null check (kind in ('commission','settlement','adjust')),
  amount numeric(10,2) not null check (amount <> 0),
  ride_id uuid unique,
  note text,
  created_at timestamptz not null default now()
);
-- immutability: no update/delete, ever
create or replace function public.ledger_immutable() returns trigger language plpgsql as $f$
begin raise exception 'ledger_is_immutable'; end $f$;
drop trigger if exists wl_imm on public.wallet_ledger;
create trigger wl_imm before update or delete on public.wallet_ledger for each row execute function public.ledger_immutable();
drop trigger if exists dcl_imm on public.driver_cash_ledger;
create trigger dcl_imm before update or delete on public.driver_cash_ledger for each row execute function public.ledger_immutable();
-- RLS: read own or admin; no write policies, no write grants
alter table public.topups enable row level security;
alter table public.wallet_ledger enable row level security;
alter table public.driver_cash_ledger enable row level security;
revoke all on public.topups, public.wallet_ledger, public.driver_cash_ledger from anon, authenticated;
grant select on public.topups, public.wallet_ledger, public.driver_cash_ledger to authenticated;
drop policy if exists topups_read on public.topups;
create policy topups_read on public.topups for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists wl_read on public.wallet_ledger;
create policy wl_read on public.wallet_ledger for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists dcl_read on public.driver_cash_ledger;
create policy dcl_read on public.driver_cash_ledger for select to authenticated using (driver_id = auth.uid() or public.is_admin());

-- rider asks for a top-up (manual = pay the office in cash, admin confirms; sandbox = fake provider session)
create or replace function public.request_topup(p_amount numeric, p_method text default 'manual')
returns topups language plpgsql security definer set search_path to 'public' as $f$
declare t topups;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_method not in ('manual','sandbox') then raise exception 'bad_method'; end if;
  if p_amount is null or p_amount < 5 or p_amount > 500 then raise exception 'bad_amount'; end if;
  if (select count(*) from topups where user_id = auth.uid() and status = 'pending') >= 3 then raise exception 'too_many_pending'; end if;
  insert into topups(user_id, amount, method, provider_session)
  values (auth.uid(), round(p_amount,2), p_method, case when p_method='sandbox' then 'sbx_' || replace(gen_random_uuid()::text,'-','') end)
  returning * into t;
  return t;
end $f$;
revoke all on function public.request_topup from public, anon;
grant execute on function public.request_topup to authenticated;

-- admin confirms/rejects a manual top-up; credit is written to the ledger exactly once
create or replace function public.admin_decide_topup(p_id uuid, p_ok boolean)
returns topups language plpgsql security definer set search_path to 'public' as $f$
declare t topups;
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  select * into t from topups where id = p_id for update;
  if not found then raise exception 'not_found'; end if;
  if t.status <> 'pending' then raise exception 'already_decided'; end if;
  update topups set status = case when p_ok then 'confirmed' else 'rejected' end, decided_at = now(), decided_by = auth.uid() where id = p_id returning * into t;
  if p_ok then insert into wallet_ledger(user_id, kind, amount, topup_id, note) values (t.user_id, 'topup', t.amount, t.id, t.method); end if;
  return t;
end $f$;
revoke all on function public.admin_decide_topup from public, anon;
grant execute on function public.admin_decide_topup to authenticated;

-- provider adapter, step 3: called ONLY by the payments-webhook Edge Function (service role) after it re-verified with the gateway
create or replace function public.provider_settle_topup(p_session text, p_paid boolean, p_amount numeric)
returns text language plpgsql security definer set search_path to 'public' as $f$
declare t topups;
begin
  select * into t from topups where provider_session = p_session for update;
  if not found then return 'unknown_session'; end if;
  if t.status <> 'pending' then return 'already_' || t.status; end if;
  if p_amount is distinct from t.amount then return 'amount_mismatch'; end if;
  update topups set status = case when p_paid then 'confirmed' else 'rejected' end, decided_at = now() where id = t.id;
  if p_paid then insert into wallet_ledger(user_id, kind, amount, topup_id, note) values (t.user_id, 'topup', t.amount, t.id, 'provider:' || t.method); end if;
  return case when p_paid then 'confirmed' else 'rejected' end;
end $f$;
revoke all on function public.provider_settle_topup from public, anon, authenticated;
grant execute on function public.provider_settle_topup to service_role;

-- balance + history
create or replace function public.my_wallet()
returns json language sql stable security definer set search_path to 'public' as $f$
  select json_build_object(
    'balance', coalesce((select sum(amount) from wallet_ledger where user_id = auth.uid()),0),
    'pending', coalesce((select sum(amount) from topups where user_id = auth.uid() and status='pending'),0),
    'history', coalesce((select json_agg(x) from (select kind, amount, note, created_at from wallet_ledger where user_id = auth.uid() order by id desc limit 30) x),'[]'::json),
    'topups', coalesce((select json_agg(y) from (select id, amount, method, status, provider_session, created_at from topups where user_id = auth.uid() order by created_at desc limit 10) y),'[]'::json));
$f$;
revoke all on function public.my_wallet from public, anon;
grant execute on function public.my_wallet to authenticated;

create or replace function public.admin_pending_topups()
returns table(id uuid, full_name text, phone text, amount numeric, method text, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select t.id, p.full_name, p.phone, t.amount, t.method, t.created_at from topups t join profiles p on p.id = t.user_id where t.status='pending' and t.method='manual' order by t.created_at;
end $f$;
revoke all on function public.admin_pending_topups from public, anon;
grant execute on function public.admin_pending_topups to authenticated;

-- driver cash-owed: platform commission (10%) on completed cash rides, written once per ride
create or replace function public.log_commission() returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  if new.status = 'completed' and old.status is distinct from 'completed' and new.driver_id is not null and new.fare_lyd is not null then
    insert into driver_cash_ledger(driver_id, kind, amount, ride_id, note)
    values (new.driver_id, 'commission', round(new.fare_lyd * 0.10, 2), new.id, '10% of ' || new.fare_lyd)
    on conflict (ride_id) do nothing;
  end if;
  return new;
end $f$;
drop trigger if exists rides_commission on public.rides;
create trigger rides_commission after update on public.rides for each row execute function public.log_commission();

create or replace function public.my_cash_owed()
returns json language sql stable security definer set search_path to 'public' as $f$
  select json_build_object(
    'owed', coalesce((select sum(amount) from driver_cash_ledger where driver_id = auth.uid()),0),
    'history', coalesce((select json_agg(x) from (select kind, amount, note, created_at from driver_cash_ledger where driver_id = auth.uid() order by id desc limit 30) x),'[]'::json));
$f$;
revoke all on function public.my_cash_owed from public, anon;
grant execute on function public.my_cash_owed to authenticated;

-- admin records that a driver paid the commission in cash (settlement, negative amount)
create or replace function public.admin_settle_driver(p_driver uuid, p_amount numeric)
returns numeric language plpgsql security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'bad_amount'; end if;
  insert into driver_cash_ledger(driver_id, kind, amount, note) values (p_driver, 'settlement', -round(p_amount,2), 'settled by admin');
  return (select sum(amount) from driver_cash_ledger where driver_id = p_driver);
end $f$;
revoke all on function public.admin_settle_driver from public, anon;
grant execute on function public.admin_settle_driver to authenticated;
