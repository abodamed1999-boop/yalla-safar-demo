drop trigger if exists rides_commission on public.rides;
drop function if exists public.log_commission(), public.my_cash_owed(), public.admin_settle_driver(uuid,numeric), public.admin_pending_topups(), public.my_wallet(), public.provider_settle_topup(text,boolean,numeric), public.admin_decide_topup(uuid,boolean), public.request_topup(numeric,text), public.ledger_immutable() cascade;
drop table if exists public.driver_cash_ledger, public.wallet_ledger, public.topups;
