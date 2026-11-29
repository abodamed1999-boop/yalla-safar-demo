-- 010 rollback: removes everything 010 added.
-- WARNING: data in the dropped tables (promo codes, notifications,
-- settings) is LOST. Neon's 001-004 objects (topups, wallet_ledger,
-- driver_cash_ledger, my_wallet, request_topup, ...) are NOT touched —
-- only the unique partial index 010 added on wallet_ledger is dropped.
-- The original request_ride from 001 is untouched and keeps working.

-- triggers first
drop trigger if exists rides_credit_settle on public.rides;
drop trigger if exists rides_promo_release on public.rides;

-- functions (exact signatures)
drop function if exists public.admin_report(integer);
drop function if exists public.admin_setting_set(text, jsonb);
drop function if exists public.admin_settings();
drop function if exists public.admin_promo_delete(text);
drop function if exists public.admin_promo_save(text, text, numeric, integer, boolean, timestamptz);
drop function if exists public.admin_promos();
drop function if exists public.release_promo_on_cancel();
drop function if exists public.settle_credit_ride();
drop function if exists public.request_ride3(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz);
drop function if exists public.promo_preview(text, numeric);
drop function if exists public.notif_mark_all();
drop function if exists public.notif_mark_read(uuid);
drop function if exists public.notif_list();
drop function if exists public._notify(uuid, text, text, text, uuid);
drop function if exists public._setting_num(text, numeric);

-- index added on Neon's wallet_ledger (the table itself stays)
drop index if exists public.wallet_ledger_ride_charge_uidx;

-- tables
drop table if exists public.notifications;
drop table if exists public.promo_codes;
drop table if exists public.app_settings;

-- added columns
alter table public.rides drop column if exists pay_method;
alter table public.rides drop column if exists promo_code;
alter table public.rides drop column if exists discount_lyd;
alter table public.rides drop column if exists scheduled_at;
