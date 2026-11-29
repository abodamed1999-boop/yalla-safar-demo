-- 014: إشعارات Push للهاتف (FCM) — تسجيل توكنات الأجهزة.
-- الجدول device_tokens + دوال register/unregister، وقراءة التوكنات محفوظة
-- لدور الخدمة (service_role) فقط عشان تستخدمها Edge Function الإرسال
-- (functions/send-push) — العميل ما يقدرش يقرأ توكنات حد تاني أبدًا.
-- الإضافة دى ما تلمسش أي حاجة من 001–013. Rollback: 014_rollback.sql

-- 1) جدول توكنات الأجهزة (RLS مقفول — الوصول عبر RPCs فقط زى باقى النظام)
create table if not exists public.device_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  token text not null unique,
  platform text not null default 'web' check (platform in ('web','android','ios')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists device_tokens_user_idx on public.device_tokens(user_id);
alter table public.device_tokens enable row level security;
revoke all on public.device_tokens from anon, authenticated;

-- 2) تسجيل/تحديث توكن الجهاز الحالى للمستخدم المسجّل دخوله.
-- التوكن فريد عالميًا: لو كان مسجلًا لحساب تانى (نفس الجهاز اتباع/اتبدّل
-- صاحبه) بيتنقل للحساب الحالى.
create or replace function public.register_device_token(p_token text, p_platform text default 'web')
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_token is null or length(trim(p_token)) < 10 then raise exception 'bad_token'; end if;
  insert into device_tokens(user_id, token, platform, updated_at)
  values (auth.uid(), trim(p_token),
          case when p_platform in ('web','android','ios') then p_platform else 'web' end, now())
  on conflict (token) do update
    set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
  return true;
end $f$;
revoke all on function public.register_device_token(text, text) from public, anon;
grant execute on function public.register_device_token(text, text) to authenticated;

-- 3) إلغاء تسجيل توكن (عند تسجيل الخروج أو إيقاف الإشعارات من الملف الشخصى)
create or replace function public.unregister_device_token(p_token text)
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  delete from device_tokens where token = trim(coalesce(p_token, '')) and user_id = auth.uid();
  return found;
end $f$;
revoke all on function public.unregister_device_token(text) from public, anon;
grant execute on function public.unregister_device_token(text) to authenticated;

-- 4) قراءة توكنات مستخدم — للمرسِل فقط (Edge Function بدور الخدمة).
-- ممنوعة على anon و authenticated نهائيًا.
create or replace function public.push_tokens_for_user(p_user uuid)
returns table(token text, platform text)
language plpgsql stable security definer set search_path to 'public' as $f$
begin
  return query select dt.token, dt.platform from device_tokens dt where dt.user_id = p_user;
end $f$;
revoke all on function public.push_tokens_for_user(uuid) from public, anon, authenticated;
grant execute on function public.push_tokens_for_user(uuid) to service_role;

-- 5) حذف توكن بايظ/منتهى (FCM رجّع إنه غير صالح) — للمرسِل فقط، عشان
-- الجدول ما يتمليش توكنات ميتة.
create or replace function public.push_prune_token(p_token text)
returns boolean language plpgsql security definer set search_path to 'public' as $f$
begin
  delete from device_tokens where token = p_token;
  return found;
end $f$;
revoke all on function public.push_prune_token(text) from public, anon, authenticated;
grant execute on function public.push_prune_token(text) to service_role;
