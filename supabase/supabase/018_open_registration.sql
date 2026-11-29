-- 018: فتح التسجيل للجميع — إلغاء شرط الدعوة.
--
-- اللى اتلقى فى البحث (موثّق فى v7/REPORT.md):
-- * العميل ما فيهوش أى حقل دعوة أصلًا — استمارة التسجيل إيميل + كلمة سر
--   + اسم (+ كود إحالة اختيارى، وده نظام تانى خالص ومقصود يفضل).
-- * القفل على الخادم: api.ts بيربط رسالة "Database error saving new user"
--   بخطأ signup_closed («التسجيل بدعوة فقط») — ودى العلامة الكلاسيكية
--   لتريجر إنشاء الملف (handle_new_user) على auth.users بيرفض أى إيميل
--   مش موجود فى جدول دعوات. تعريف التريجر ده فى المخطط الأصلى ومش
--   موجود فى أى ملف محلى، عشان كده الملف ده دفاعى بالكامل:
--
-- الإستراتيجية (من غير ما نلمس التريجر المجهول ولا نكسّر إنشاء الملف):
-- 1) تريجر BEFORE INSERT جديد على auth.users اسمه aaa_open_signup
--    (بيتنفذ قبل أى تريجر تانى — الترتيب أبجدى) بيضيف إيميل المسجّل
--    تلقائيًا لجدول الدعوات لو الجدول موجود — ففحص الدعوة الأصلى
--    بينجح دايمًا، وإنشاء الملف بيكمل زى ما هو، والدعوات اللى الإدارة
--    بتبعتها بتفضل شغالة وبتتسجل «مسجّلة» عادى.
-- 2) لو فيه مفتاح إعدادات شبه invite فى app_settings بيتحط false.
-- 3) RAISE NOTICE بيطبع التريجرات والدوال اللى على auth.users عشان
--    اللى بيطبّق يشوف آلية القفل بعينه فى نتيجة التشغيل.
-- كل الخطوات محروسة بـ DO blocks و EXCEPTION — الملف بيعدّى نضيف حتى
-- لو الآلية مختلفة، ومستحيل يكسّر تسجيل شغال.
-- Rollback: 018_rollback.sql

-- 0) تقرير تشخيصى: اطبع تريجرات auth.users ودوالها
do $$
declare r record;
begin
  for r in
    select t.tgname as trigger_name, p.proname as function_name
    from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
    join pg_namespace n on n.oid = c.relnamespace
    join pg_proc p on p.oid = t.tgfoid
    where n.nspname = 'auth' and c.relname = 'users' and not t.tgisinternal
  loop
    raise notice 'auth.users trigger: % -> function %', r.trigger_name, r.function_name;
  end loop;
  for r in
    select p.proname as function_name
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and pg_get_functiondef(p.oid) ilike '%invite%'
  loop
    raise notice 'public function mentioning invite: %', r.function_name;
  end loop;
end $$;

-- 1) دالة الإضافة التلقائية للدعوات (داخلية)
create or replace function public._open_signup_autoinvite()
returns trigger language plpgsql security definer set search_path to 'public' as $f$
declare
  v_table text; v_sql text;
begin
  -- دور على جدول دعوات: اسم فيه invite وفيه عمود email نصى
  select c.relname into v_table
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  join pg_attribute a on a.attrelid = c.oid and a.attname = 'email' and not a.attisdropped
  where n.nspname = 'public' and c.relkind = 'r' and c.relname ilike '%invite%'
  order by c.relname limit 1;
  if v_table is not null and new.email is not null then
    v_sql := format('insert into public.%I(email) values ($1) on conflict do nothing', v_table);
    begin
      execute v_sql using new.email;
    exception when others then
      -- أى اختلاف فى شكل الجدول (أعمدة إلزامية تانية) ما يوقّعش التسجيل
      null;
    end;
  end if;
  return new;
end $f$;
revoke all on function public._open_signup_autoinvite() from public, anon, authenticated;

drop trigger if exists aaa_open_signup on auth.users;
create trigger aaa_open_signup
  before insert on auth.users
  for each row execute function public._open_signup_autoinvite();

-- 2) أى مفتاح إعدادات «دعوة فقط» فى app_settings يتحط false
do $$
begin
  if exists (select 1 from information_schema.tables
             where table_schema = 'public' and table_name = 'app_settings') then
    update public.app_settings set value = 'false'::jsonb, updated_at = now()
    where key ilike '%invite%only%' or key ilike '%signup%invite%' or key = 'invite_only';
  end if;
exception when others then
  null; -- app_settings بشكل مختلف — تجاهل
end $$;

-- ملحوظة للمراجعة اليدوية (لو التسجيل فضل مقفول بعد الملف ده):
-- الآلية البديلة الوحيدة المعروفة هى إن handle_new_user نفسه بيقرأ
-- كود دعوة من raw_user_meta_data — فى الحالة دى الحل هو تعديل جسم
-- الدالة يدويًا من SQL Editor وحذف شرط الـ invite بس، والإبقاء على
-- جزء إنشاء الـ profile زى ما هو. نتيجة الـ NOTICE فوق بتوضح اسم
-- الدالة المسؤولة بالظبط.
