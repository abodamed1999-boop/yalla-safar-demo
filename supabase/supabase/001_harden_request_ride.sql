-- Hardening of request_ride (fare inputs + request rate limit).
-- Rollback: 001_rollback.sql
create or replace function public.request_ride(p_type text, p_pickup_lat double precision, p_pickup_lng double precision, p_pickup_label text, p_dropoff_lat double precision, p_dropoff_lng double precision, p_dropoff_label text, p_distance_m integer, p_duration_s integer)
returns rides language plpgsql security definer set search_path to 'public' as $function$
declare v_fare numeric; v_ride rides; v_air double precision;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if current_role_of() <> 'rider' then raise exception 'riders_only'; end if;
  if abs(p_pickup_lat) > 90 or abs(p_dropoff_lat) > 90 or abs(p_pickup_lng) > 180 or abs(p_dropoff_lng) > 180 then raise exception 'bad_coordinates'; end if;
  -- rate limit: at most 5 requests per rider per 10 minutes
  if (select count(*) from rides where rider_id = auth.uid() and requested_at > now() - interval '10 minutes') >= 5 then raise exception 'too_many_requests'; end if;
  v_air := haversine_m(p_pickup_lat, p_pickup_lng, p_dropoff_lat, p_dropoff_lng);
  if v_air < 100 then raise exception 'trip_too_short'; end if;
  if v_air > 60000 then raise exception 'trip_too_long'; end if;
  -- client supplies route distance and time; keep them inside a realistic road envelope
  if p_distance_m < v_air * 0.95 or p_distance_m > v_air * 2.5 + 1500 then raise exception 'distance_mismatch'; end if;
  if p_duration_s is null or p_duration_s < p_distance_m / 30.0 or p_duration_s > p_distance_m / 2.0 + 600 then raise exception 'distance_mismatch'; end if;
  v_fare := quote_fare(p_type, p_distance_m, p_duration_s);
  if v_fare is null then raise exception 'unknown_ride_type'; end if;
  insert into rides(rider_id, ride_type, pickup_lat, pickup_lng, pickup_label, dropoff_lat, dropoff_lng, dropoff_label, distance_m, duration_s, fare_lyd)
  values (auth.uid(), p_type, p_pickup_lat, p_pickup_lng, left(p_pickup_label,200), p_dropoff_lat, p_dropoff_lng, left(p_dropoff_label,200), p_distance_m, p_duration_s, v_fare) returning * into v_ride;
  perform _log(v_ride.id, null, 'requested');
  return v_ride;
end $function$;
