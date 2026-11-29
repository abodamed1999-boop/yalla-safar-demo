-- Rollback 017: حذف توصيل الطرود (أعمدة الطرود على rides بتتشال،
-- وصفوف الطرود القديمة حتفضل كرحلات عادية من غير بياناتها).
drop function if exists public.parcel_details(uuid);
drop function if exists public.open_parcel_info();
drop function if exists public.request_ride5(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz, boolean, text, text, text, text, text);
drop function if exists public._parcel_multiplier(text);
alter table public.rides drop column if exists parcel_size;
alter table public.rides drop column if exists item_desc;
alter table public.rides drop column if exists receiver_phone;
alter table public.rides drop column if exists receiver_name;
alter table public.rides drop column if exists kind;
