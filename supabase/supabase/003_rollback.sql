-- restores previous behaviour (data columns/table kept; drop them manually if wanted)
create or replace function public.admin_set_driver_status(p_driver uuid, p_status driver_status)
returns drivers language plpgsql security definer set search_path to 'public' as $f$
declare d drivers;
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  update drivers set status = p_status, online = case when p_status = 'approved' then online else false end where id = p_driver returning * into d;
  if not found then raise exception 'not_found'; end if;
  return d;
end $f$;
drop function if exists public.admin_list_drivers();
create function public.admin_list_drivers()
returns table(id uuid, full_name text, phone text, status driver_status, vehicle text, plate text, ride_type text, online boolean)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select d.id, p.full_name, p.phone, d.status, d.vehicle_make || ' ' || d.vehicle_model, d.plate, d.ride_type, d.online
  from drivers d join profiles p on p.id = d.id order by d.created_at desc;
end $f$;
revoke all on function public.admin_list_drivers from public, anon;
grant execute on function public.admin_list_drivers to authenticated;
do $do$ declare d text; begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace='public'::regnamespace and p.proname='my_active_ride';
  d := replace(d, $$'plate', d.plate, 'year', d.vehicle_year, 'class', d.ride_type, 'options', d.car_options, 'clean_avg', (select round(avg(x.clean_rating)::numeric, 1) from rides x where x.driver_id = d.id and x.clean_rating is not null),$$, $$'plate', d.plate,$$);
  execute d; end $do$;
drop function if exists public.apply_as_driver2, public.admin_driver_docs, public.go_online, public.rate_cleanliness;
