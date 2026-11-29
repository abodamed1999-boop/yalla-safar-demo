-- 012: per-ride chat, ride-status notifications trigger, support tickets.
-- Additive only. Rollback: 012_rollback.sql
--
-- DEPENDENCY: this migration requires 010 to be applied first — the
-- notifications table and the _notify() helper are created by 010 and are
-- NOT recreated here.
--
-- rides.status values used below ('accepted','arrived','in_progress',
-- 'completed','cancelled') are the existing ones from 001-003; no new
-- status values are introduced.

-- 1) ride chat messages (RPC-only: RLS on, no direct grants)
create table if not exists public.ride_messages (
  id uuid primary key default gen_random_uuid(),
  ride_id uuid not null references public.rides(id) on delete cascade,
  sender_id uuid not null references public.profiles(id),
  body text not null check (char_length(body) between 1 and 500),
  created_at timestamptz not null default now()
);
alter table public.ride_messages enable row level security;
revoke all on public.ride_messages from anon, authenticated;

create or replace function public.chat_list(p_ride uuid)
returns table(id uuid, sender_id uuid, mine boolean, body text, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_ride rides;
begin
  select * into v_ride from rides where id = p_ride;
  if not found or (auth.uid() is distinct from v_ride.rider_id and auth.uid() is distinct from v_ride.driver_id) then
    raise exception 'not_found';
  end if;
  return query select m.id, m.sender_id, (m.sender_id = auth.uid()) as mine, m.body, m.created_at
    from ride_messages m where m.ride_id = p_ride
    order by m.created_at asc limit 100;
end $f$;
revoke all on function public.chat_list(uuid) from public, anon;
grant execute on function public.chat_list(uuid) to authenticated;

create or replace function public.chat_send(p_ride uuid, p_body text)
returns ride_messages language plpgsql security definer set search_path to 'public' as $f$
declare v_ride rides; v_msg ride_messages; v_body text; v_other uuid;
begin
  select * into v_ride from rides where id = p_ride;
  if not found or (auth.uid() is distinct from v_ride.rider_id and auth.uid() is distinct from v_ride.driver_id) then
    raise exception 'not_found';
  end if;
  if v_ride.status not in ('accepted','arrived','in_progress') then raise exception 'invalid_transition'; end if;
  v_body := trim(coalesce(p_body, ''));
  if length(v_body) = 0 or length(v_body) > 500 then raise exception 'bad_message'; end if;
  insert into ride_messages(ride_id, sender_id, body)
  values (p_ride, auth.uid(), v_body) returning * into v_msg;
  v_other := case when auth.uid() = v_ride.rider_id then v_ride.driver_id else v_ride.rider_id end;
  perform _notify(v_other, 'chat', 'رسالة جديدة في رحلتك', left(v_body, 80), p_ride);
  return v_msg;
end $f$;
revoke all on function public.chat_send(uuid, text) from public, anon;
grant execute on function public.chat_send(uuid, text) to authenticated;

-- 2) notify the rider (and, on cancellation, the driver) whenever a
-- ride's status changes. Uses _notify() + notifications from 010.
create or replace function public._ride_status_notify()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  if new.status is distinct from old.status then
    case new.status::text
      when 'accepted' then
        perform _notify(new.rider_id, 'ride', 'قبل السائق رحلتك', null, new.id);
      when 'arrived' then
        perform _notify(new.rider_id, 'ride', 'السائق وصل', null, new.id);
      when 'in_progress' then
        perform _notify(new.rider_id, 'ride', 'بدأت رحلتك', null, new.id);
      when 'completed' then
        perform _notify(new.rider_id, 'ride', 'اكتملت رحلتك', null, new.id);
      when 'cancelled' then
        perform _notify(new.rider_id, 'ride', 'اتلغت رحلتك', null, new.id);
        if new.driver_id is not null then
          perform _notify(new.driver_id, 'ride', 'اتلغت الرحلة', null, new.id);
        end if;
      else
        null;
    end case;
  end if;
  return new;
end $f$;
revoke all on function public._ride_status_notify() from public, anon, authenticated;

drop trigger if exists rides_status_notify on public.rides;
create trigger rides_status_notify
  after update of status on public.rides
  for each row execute function public._ride_status_notify();

-- 3) support tickets (RPC-only: RLS on, no direct grants)
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  subject text not null,
  body text not null,
  status text not null default 'open' check (status in ('open','answered','closed')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.support_tickets enable row level security;
revoke all on public.support_tickets from anon, authenticated;

create table if not exists public.ticket_replies (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references public.support_tickets(id) on delete cascade,
  sender_id uuid not null references public.profiles(id),
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now()
);
alter table public.ticket_replies enable row level security;
revoke all on public.ticket_replies from anon, authenticated;

create or replace function public.ticket_create(p_subject text, p_body text)
returns support_tickets language plpgsql security definer set search_path to 'public' as $f$
declare v_t support_tickets;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if length(trim(coalesce(p_subject, ''))) = 0 or length(trim(coalesce(p_body, ''))) = 0 then raise exception 'bad_ticket'; end if;
  insert into support_tickets(user_id, subject, body)
  values (auth.uid(), left(trim(p_subject), 200), left(trim(p_body), 2000))
  returning * into v_t;
  return v_t;
end $f$;
revoke all on function public.ticket_create(text, text) from public, anon;
grant execute on function public.ticket_create(text, text) to authenticated;

create or replace function public.my_tickets()
returns table(id uuid, subject text, body text, status text, created_at timestamptz, updated_at timestamptz, replies int)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return query select t.id, t.subject, t.body, t.status, t.created_at, t.updated_at,
      (select count(*)::int from ticket_replies tr where tr.ticket_id = t.id)
    from support_tickets t where t.user_id = auth.uid()
    order by t.created_at desc;
end $f$;
revoke all on function public.my_tickets() from public, anon;
grant execute on function public.my_tickets() to authenticated;

create or replace function public.ticket_replies_list(p_ticket uuid)
returns table(id uuid, sender_id uuid, mine boolean, body text, created_at timestamptz)
language plpgsql stable security definer set search_path to 'public' as $f$
declare v_t support_tickets;
begin
  select * into v_t from support_tickets where id = p_ticket;
  if not found or (v_t.user_id <> auth.uid() and not is_admin()) then raise exception 'not_found'; end if;
  return query select tr.id, tr.sender_id, (tr.sender_id = auth.uid()) as mine, tr.body, tr.created_at
    from ticket_replies tr where tr.ticket_id = p_ticket
    order by tr.created_at asc;
end $f$;
revoke all on function public.ticket_replies_list(uuid) from public, anon;
grant execute on function public.ticket_replies_list(uuid) to authenticated;

create or replace function public.ticket_reply(p_ticket uuid, p_body text)
returns ticket_replies language plpgsql security definer set search_path to 'public' as $f$
declare v_t support_tickets; v_r ticket_replies; v_body text;
begin
  select * into v_t from support_tickets where id = p_ticket and user_id = auth.uid();
  if not found then raise exception 'not_found'; end if;
  if v_t.status = 'closed' then raise exception 'invalid_transition'; end if;
  v_body := trim(coalesce(p_body, ''));
  if length(v_body) = 0 or length(v_body) > 1000 then raise exception 'bad_ticket'; end if;
  insert into ticket_replies(ticket_id, sender_id, body)
  values (p_ticket, auth.uid(), v_body) returning * into v_r;
  update support_tickets set status = 'open', updated_at = now() where id = p_ticket;
  return v_r;
end $f$;
revoke all on function public.ticket_reply(uuid, text) from public, anon;
grant execute on function public.ticket_reply(uuid, text) to authenticated;

create or replace function public.admin_tickets()
returns table(id uuid, user_id uuid, full_name text, subject text, status text, created_at timestamptz, updated_at timestamptz, replies int)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  return query select t.id, t.user_id, p.full_name, t.subject, t.status, t.created_at, t.updated_at,
      (select count(*)::int from ticket_replies tr where tr.ticket_id = t.id)
    from support_tickets t join profiles p on p.id = t.user_id
    order by (t.status = 'open') desc, t.created_at desc limit 50;
end $f$;
revoke all on function public.admin_tickets() from public, anon;
grant execute on function public.admin_tickets() to authenticated;

create or replace function public.admin_ticket_reply(p_ticket uuid, p_body text, p_close boolean default false)
returns ticket_replies language plpgsql security definer set search_path to 'public' as $f$
declare v_t support_tickets; v_r ticket_replies; v_body text;
begin
  if not is_admin() then raise exception 'admin_only'; end if;
  select * into v_t from support_tickets where id = p_ticket;
  if not found then raise exception 'not_found'; end if;
  v_body := trim(coalesce(p_body, ''));
  if length(v_body) = 0 or length(v_body) > 1000 then raise exception 'bad_ticket'; end if;
  insert into ticket_replies(ticket_id, sender_id, body)
  values (p_ticket, auth.uid(), v_body) returning * into v_r;
  update support_tickets
    set status = case when coalesce(p_close, false) then 'closed' else 'answered' end,
        updated_at = now()
    where id = p_ticket;
  perform _notify(v_t.user_id, 'support', 'رد على تذكرتك', v_t.subject, null);
  return v_r;
end $f$;
revoke all on function public.admin_ticket_reply(uuid, text, boolean) from public, anon;
grant execute on function public.admin_ticket_reply(uuid, text, boolean) to authenticated;
