-- Rollback 018: رجوع التسجيل لوضع «بدعوة فقط» — حذف تريجر الإضافة
-- التلقائية للدعوات. (الإيميلات اللى اتضافت تلقائيًا لجدول الدعوات
-- بتفضل فيه — احذفها يدويًا لو عايز قفل كامل.)
drop trigger if exists aaa_open_signup on auth.users;
drop function if exists public._open_signup_autoinvite();
-- لو كنت غيّرت مفتاح invite_only فى app_settings، رجّعه يدويًا:
-- update public.app_settings set value = 'true'::jsonb where key = 'invite_only';
