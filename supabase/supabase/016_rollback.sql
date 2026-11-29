-- Rollback 016: حذف رحلات بين المدن وحجوزاتها ودوالها.
-- تحذير: حذف الجداول بيضيّع سجل الرحلات والحجوزات، وقيود المحفظة
-- (شحن/استرداد الحجوزات) حتفضل فى wallet_ledger كسجل تاريخى.
drop function if exists public.intercity_complete_trip(uuid);
drop function if exists public.intercity_cancel_trip(uuid);
drop function if exists public.intercity_driver_trips();
drop function if exists public.intercity_cancel_booking(uuid);
drop function if exists public.intercity_my_bookings();
drop function if exists public.intercity_book(uuid, integer, text);
drop function if exists public.intercity_list();
drop function if exists public.intercity_create(text, text, timestamptz, integer, numeric, text);
drop function if exists public._intercity_refund(intercity_bookings);
drop function if exists public._intercity_city_ok(text);
drop table if exists public.intercity_bookings;
drop table if exists public.intercity_trips;
