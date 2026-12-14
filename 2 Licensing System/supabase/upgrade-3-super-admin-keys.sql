-- =====================================================================
-- Homeo Guru — upgrade 3: Super Admin makes keys straight into any panel
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
--  • Reseller / Admin: new keys go straight into that panel's stock
--  • Customer (doctor): new keys are assigned straight to that doctor
-- =====================================================================
create or replace function homeo.generate_keys_for(p_for uuid, p_kind text, p_qty int, p_days int default null)
returns setof text language plpgsql security definer set search_path = homeo as $$
declare d int := homeo._kind_days(p_kind, p_days); t profiles; n int := 0; c text; kid bigint;
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  if p_qty not between 1 and 500 then raise exception 'QTY_1_TO_500'; end if;
  select * into t from profiles where id = p_for;
  if t.id is null or t.role = 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  while n < p_qty loop
    c := homeo._new_code();
    if t.role = 'customer' then
      insert into license_keys(code, kind, days, holder_id, customer_id, status, assigned_at)
        values (c, p_kind, d, auth.uid(), p_for, 'assigned', now())
        on conflict (code) do nothing returning id into kid;
    else
      insert into license_keys(code, kind, days, holder_id) values (c, p_kind, d, p_for)
        on conflict (code) do nothing returning id into kid;
    end if;
    if kid is not null then
      insert into key_events(key_id, action, to_id, by_id)
        values (kid, case when t.role = 'customer' then 'assigned' else 'created' end, p_for, auth.uid());
      n := n + 1; return next c; kid := null;
    end if;
  end loop;
end $$;

revoke execute on function homeo.generate_keys_for(uuid,text,int,int) from public, anon;
grant execute on function homeo.generate_keys_for(uuid,text,int,int) to authenticated, service_role;
