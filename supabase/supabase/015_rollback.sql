-- Rollback 015: إزالة وضع «نساء فقط» والنوع.
-- ملحوظة: إعادة تعريف admin_list_drivers هنا بترجّع نسخة 003 (من غير gender).
drop trigger if exists rides_women_only_guard on public.rides;
drop function if exists public.enforce_women_only_accept();
drop function if exists public.open_ride_extras();
drop function if exists public.request_ride4(text, double precision, double precision, text, double precision, double precision, text, integer, integer, text, text, timestamptz, boolean);
drop function if exists public.set_my_gender(text);
drop function if exists public.my_profile_extras();
drop function if exists public.admin_list_drivers();
create function public.admin_list_drivers()
returns table(id uuid, full_name text, phone text, status driver_status, vehicle text, plate text, ride_type text, online boolean,
  vehicle_year smallint, car_options jsonb, licence_ok boolean, licence_expiry date, clean_avg numeric, clean_n int, clean_flag boolean)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select d.id, p.full_name, p.phone, d.status, d.vehicle_make || ' ' || d.vehicle_model, d.plate, d.ride_type, d.online,
    d.vehicle_year, d.car_options,
    coalesce(dd.licence_expiry > current_date, false), dd.licence_expiry,
    (select round(avg(r.clean_rating)::numeric,1) from rides r where r.driver_id = d.id and r.clean_rating is not null),
    (select count(*)::int from rides r where r.driver_id = d.id and r.clean_rating is not null),
    coalesce((select count(*) >= 3 and avg(r.clean_rating) < 3.5 from rides r where r.driver_id = d.id and r.clean_rating is not null), false)
  from drivers d join profiles p on p.id = d.id left join driver_docs dd on dd.driver_id = d.id order by d.created_at desc;
end $f$;
revoke all on function public.admin_list_drivers() from public, anon;
grant execute on function public.admin_list_drivers() to authenticated;
alter table public.rides drop column if exists women_only;
alter table public.profiles drop column if exists gender;
