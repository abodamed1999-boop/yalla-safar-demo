-- Rollback 014: حذف توكنات الأجهزة ودوالها (بيانات التوكنات حتضيع).
drop function if exists public.push_prune_token(text);
drop function if exists public.push_tokens_for_user(uuid);
drop function if exists public.unregister_device_token(text);
drop function if exists public.register_device_token(text, text);
drop table if exists public.device_tokens;
