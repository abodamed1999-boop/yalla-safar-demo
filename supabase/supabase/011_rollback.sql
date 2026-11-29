-- 011 rollback: removes the referral trigger/functions and the
-- scheduled-rides RPC added by 011, plus the referral columns.
-- WARNING: referral codes/links stored in the dropped columns are LOST.
-- wallet_ledger bonus rows already written stay (Neon's ledger is
-- immutable by design and is NOT touched here).

-- trigger first
drop trigger if exists rides_referral_bonus on public.rides;

-- functions (exact signatures)
drop function if exists public.open_scheduled();
drop function if exists public.referral_bonus_on_ride();
drop function if exists public.apply_referral(text);
drop function if exists public.referral_me();

-- added columns
alter table public.profiles drop column if exists referral_code;
alter table public.profiles drop column if exists referred_by;
alter table public.profiles drop column if exists referral_bonus_done;
