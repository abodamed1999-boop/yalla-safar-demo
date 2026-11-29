-- 013 rollback: removes the rating/earnings functions and the
-- driver_rating column added by 013.
-- WARNING: driver ratings stored in the dropped column are LOST.
-- Neon's driver_cash_ledger rows are NOT touched (the ledger is
-- immutable by design).

-- functions (exact signatures)
drop function if exists public.driver_earnings();
drop function if exists public.rate_rider(uuid, integer);

-- added column
alter table public.rides drop column if exists driver_rating;
