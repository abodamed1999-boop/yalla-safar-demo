do $$ declare d text; begin
 select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname='my_active_ride';
 d := replace(d, $$json_build_object('name', split_part(p.full_name,' ',1)) into v_rider$$, $$json_build_object('name', p.full_name) into v_rider$$);
 execute d; end $$;
