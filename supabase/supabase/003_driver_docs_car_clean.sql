-- 003: driver licence (private), car data/options, cleanliness. Additive. Rollback: 003_rollback.sql
-- 1) car + cleanliness columns
alter table public.drivers add column if not exists vehicle_year smallint check (vehicle_year between 1990 and 2100);
alter table public.drivers add column if not exists car_options jsonb not null default '{}'::jsonb;
alter table public.drivers add column if not exists clean_declared_at timestamptz;
alter table public.rides add column if not exists clean_rating smallint check (clean_rating between 1 and 5);

-- 2) sensitive licence data lives in its own table: NOT readable by riders
create table if not exists public.driver_docs (
  driver_id uuid primary key references public.drivers(id) on delete cascade,
  licence_no text not null check (length(licence_no) between 4 and 40),
  licence_expiry date not null,
  licence_photo_path text,
  car_photo_path text,
  consent_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.driver_docs enable row level security;
revoke all on public.driver_docs from anon, authenticated;
grant select on public.driver_docs to authenticated;
drop policy if exists driver_docs_read on public.driver_docs;
create policy driver_docs_read on public.driver_docs for select to authenticated
  using (driver_id = auth.uid() or public.is_admin());

-- 3) private storage bucket, 3 MB images only, folder = driver id
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('driver-docs','driver-docs', false, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public=false, file_size_limit=3145728, allowed_mime_types=array['image/jpeg','image/png','image/webp'];
drop policy if exists driver_docs_insert on storage.objects;
create policy driver_docs_insert on storage.objects for insert to authenticated
  with check (bucket_id='driver-docs' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists driver_docs_select on storage.objects;
create policy driver_docs_select on storage.objects for select to authenticated
  using (bucket_id='driver-docs' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- 4) apply with licence + car data (old apply_as_driver stays for rollback)
create or replace function public.apply_as_driver2(
  p_make text, p_model text, p_color text, p_plate text, p_type text,
  p_year int, p_options jsonb, p_licence_no text, p_licence_expiry date, p_consent boolean,
  p_licence_photo text default null, p_car_photo text default null)
returns drivers language plpgsql security definer set search_path to 'public' as $f$
declare d drivers; opts jsonb;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not coalesce(p_consent,false) then raise exception 'consent_required'; end if;
  if p_licence_no is null or length(trim(p_licence_no)) < 4 then raise exception 'licence_required'; end if;
  if p_licence_expiry is null or p_licence_expiry <= current_date then raise exception 'licence_expired'; end if;
  if p_year is not null and p_year not between 1990 and extract(year from current_date)::int + 1 then raise exception 'bad_year'; end if;
  if p_licence_photo is not null and p_licence_photo not like auth.uid()::text || '/%' then raise exception 'bad_photo_path'; end if;
  if p_car_photo is not null and p_car_photo not like auth.uid()::text || '/%' then raise exception 'bad_photo_path'; end if;
  d := public.apply_as_driver(p_make, p_model, p_color, p_plate, p_type);
  if d.status <> 'pending' then return d; end if;
  opts := jsonb_build_object(
    'ac', coalesce((p_options->>'ac')::boolean,false),
    'seats', least(8, greatest(2, coalesce((p_options->>'seats')::int,4))),
    'luggage', coalesce((p_options->>'luggage')::boolean,false),
    'child_seat', coalesce((p_options->>'child_seat')::boolean,false),
    'smoke_free', coalesce((p_options->>'smoke_free')::boolean,true));
  update drivers set vehicle_year = p_year, car_options = opts where id = auth.uid() returning * into d;
  insert into driver_docs(driver_id, licence_no, licence_expiry, licence_photo_path, car_photo_path, consent_at)
  values (auth.uid(), left(trim(p_licence_no),40), p_licence_expiry, p_licence_photo, p_car_photo, now())
  on conflict (driver_id) do update set licence_no=excluded.licence_no, licence_expiry=excluded.licence_expiry,
    licence_photo_path=coalesce(excluded.licence_photo_path, driver_docs.licence_photo_path),
    car_photo_path=coalesce(excluded.car_photo_path, driver_docs.car_photo_path),
    consent_at=now(), updated_at=now();
  return d;
end $f$;
revoke all on function public.apply_as_driver2 from public, anon;
grant execute on function public.apply_as_driver2 to authenticated;

-- 5) admin sees licence data only through this function (approval screen)
create or replace function public.admin_driver_docs(p_driver uuid)
returns json language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return (select row_to_json(x) from (select licence_no, licence_expiry, licence_photo_path, car_photo_path, consent_at,
          (licence_expiry > current_date) as licence_valid from driver_docs where driver_id = p_driver) x);
end $f$;
revoke all on function public.admin_driver_docs from public, anon;
grant execute on function public.admin_driver_docs to authenticated;

-- 6) approval needs valid licence data
create or replace function public.admin_set_driver_status(p_driver uuid, p_status driver_status)
returns drivers language plpgsql security definer set search_path to 'public' as $f$
declare d drivers;
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  if p_status = 'approved' and not exists (select 1 from driver_docs where driver_id = p_driver and licence_expiry > current_date and length(licence_no) >= 4) then
    raise exception 'licence_missing_or_expired';
  end if;
  update drivers set status = p_status, online = case when p_status = 'approved' then online else false end where id = p_driver returning * into d;
  if not found then raise exception 'not_found'; end if;
  return d;
end $f$;

-- 7) admin list with car + licence validity + cleanliness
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
revoke all on function public.admin_list_drivers from public, anon;
grant execute on function public.admin_list_drivers to authenticated;

-- 8) go online with cleanliness self-declaration
create or replace function public.go_online(p_lat double precision, p_lng double precision, p_clean boolean)
returns drivers language plpgsql security definer set search_path to 'public' as $f$
declare d drivers;
begin
  if not coalesce(p_clean,false) then raise exception 'clean_declaration_required'; end if;
  d := public.set_online(true, p_lat, p_lng);
  update drivers set clean_declared_at = now() where id = auth.uid() returning * into d;
  return d;
end $f$;
revoke all on function public.go_online from public, anon;
grant execute on function public.go_online to authenticated;

-- 9) rider rates cleanliness once, after a completed trip
create or replace function public.rate_cleanliness(p_ride uuid, p_score int)
returns rides language plpgsql security definer set search_path to 'public' as $f$
declare r rides;
begin
  if p_score not between 1 and 5 then raise exception 'bad_rating'; end if;
  update rides set clean_rating = p_score where id = p_ride and rider_id = auth.uid() and status = 'completed' and clean_rating is null returning * into r;
  if not found then raise exception 'invalid_transition'; end if;
  return r;
end $f$;
revoke all on function public.rate_cleanliness from public, anon;
grant execute on function public.rate_cleanliness to authenticated;

-- 10) driver card gets year, class, options, cleanliness average (never licence data)
do $do$ declare d text; begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace='public'::regnamespace and p.proname='my_active_ride';
  if position('car_options' in d) = 0 then
    d := replace(d, $$'plate', d.plate,$$, $$'plate', d.plate, 'year', d.vehicle_year, 'class', d.ride_type, 'options', d.car_options, 'clean_avg', (select round(avg(x.clean_rating)::numeric, 1) from rides x where x.driver_id = d.id and x.clean_rating is not null),$$);
    execute d;
  end if;
end $do$;
