-- 012 rollback: removes the status-notification trigger, chat and
-- support-ticket functions and tables added by 012.
-- WARNING: chat history and support tickets in the dropped tables are LOST.
-- The notifications table itself belongs to 010 and is NOT dropped here.

-- trigger + its function
drop trigger if exists rides_status_notify on public.rides;
drop function if exists public._ride_status_notify();

-- functions (exact signatures)
drop function if exists public.admin_ticket_reply(uuid, text, boolean);
drop function if exists public.admin_tickets();
drop function if exists public.ticket_reply(uuid, text);
drop function if exists public.ticket_replies_list(uuid);
drop function if exists public.my_tickets();
drop function if exists public.ticket_create(text, text);
drop function if exists public.chat_send(uuid, text);
drop function if exists public.chat_list(uuid);

-- tables
drop table if exists public.ticket_replies;
drop table if exists public.support_tickets;
drop table if exists public.ride_messages;
