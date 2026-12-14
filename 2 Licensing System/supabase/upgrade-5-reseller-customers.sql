-- =====================================================================
-- Homeo Guru — upgrade 5: Reseller can also have Customers (doctors)
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
-- Rights after this upgrade:
--   Super Admin : everything — create Reseller / Admin / Customer, make keys, send keys to anyone, monitor
--   Reseller    : create Admins and Customers; push own keys to own Admins and to Customers under them
--   Admin       : create Customers; push own keys to own Customers
-- =====================================================================
create or replace function homeo.assign_key(p_customer uuid, p_kind text, p_days int default null,
                                            p_qty int default 1, p_amount numeric default null, p_note text default null)
returns setof text language plpgsql security definer set search_path = homeo as $$
declare r text := homeo.my_role(); c profiles; k license_keys; n int := 0;
begin
  select * into c from profiles where id = p_customer;
  if c.id is null or c.role <> 'customer'
     or not (r = 'super_admin' or (r in ('reseller','admin') and homeo.is_ancestor(auth.uid(), p_customer))) then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty < 1 or p_qty > 50 then raise exception 'QTY'; end if;
  if (select count(*) from license_keys where holder_id = auth.uid() and status = 'available'
        and kind = p_kind and (p_days is null or days = p_days)) < p_qty then
    raise exception 'NOT_ENOUGH_KEYS:%', (select count(*) from license_keys where holder_id = auth.uid()
        and status = 'available' and kind = p_kind and (p_days is null or days = p_days));
  end if;
  while n < p_qty loop
    select * into k from license_keys
     where holder_id = auth.uid() and status = 'available' and kind = p_kind and (p_days is null or days = p_days)
     order by id limit 1 for update skip locked;
    exit when k.id is null;
    update license_keys set status = 'assigned', customer_id = p_customer, assigned_at = now() where id = k.id;
    insert into key_events(key_id, action, from_id, to_id, by_id) values (k.id, 'assigned', auth.uid(), p_customer, auth.uid());
    n := n + 1; return next k.code;
  end loop;
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note)
    values (auth.uid(), p_customer, p_kind, p_days, n, p_amount, nullif(trim(p_note), ''));
end $$;
revoke execute on function homeo.assign_key(uuid,text,int,int,numeric,text) from public, anon;
grant execute on function homeo.assign_key(uuid,text,int,int,numeric,text) to authenticated, service_role;
