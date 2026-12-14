-- =====================================================================
-- Homeo Guru — upgrade 2: Super Admin full rights + delete
-- Run once in Supabase: SQL Editor → New query → paste all → Run.
-- Safe to run more than once. Touches only the "homeo" schema.
--  • Super Admin can create Resellers, Admins and Customers directly
--  • Super Admin can give keys to Resellers and Admins, and assign keys to Customers
--  • Delete a user (their unused keys go back up; people below move up one level)
--  • Delete a serial key for good
-- =====================================================================

-- ---------- Give keys down (super admin → reseller / admin, reseller → admin) ----------
create or replace function homeo.transfer_keys(p_to uuid, p_kind text, p_qty int, p_days int default null)
returns int language plpgsql security definer set search_path = homeo as $$
declare r text := homeo.my_role(); t profiles; avail int; moved int;
begin
  select * into t from profiles where id = p_to;
  if t.id is null or t.parent_id is distinct from auth.uid() or not t.active
     or not ((r = 'super_admin' and t.role in ('reseller','admin')) or (r = 'reseller' and t.role = 'admin')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty < 1 then raise exception 'QTY'; end if;
  select count(*) into avail from license_keys
   where holder_id = auth.uid() and status = 'available' and kind = p_kind and (p_days is null or days = p_days);
  if avail < p_qty then raise exception 'NOT_ENOUGH_KEYS:%', avail; end if;
  with picked as (
    select id from license_keys
     where holder_id = auth.uid() and status = 'available' and kind = p_kind and (p_days is null or days = p_days)
     order by id limit p_qty for update skip locked
  ), upd as (
    update license_keys k set holder_id = p_to from picked where k.id = picked.id returning k.id
  ), ev as (
    insert into key_events(key_id, action, from_id, to_id, by_id)
    select id, 'transferred', auth.uid(), p_to, auth.uid() from upd returning 1
  ) select count(*) into moved from ev;
  return moved;
end $$;

-- ---------- Give one key to a customer (super admin or admin, own customers) ----------
create or replace function homeo.assign_key(p_customer uuid, p_kind text, p_days int default null)
returns text language plpgsql security definer set search_path = homeo as $$
declare c profiles; k license_keys;
begin
  if homeo.my_role() not in ('admin','super_admin') then raise exception 'NOT_ALLOWED'; end if;
  select * into c from profiles where id = p_customer;
  if c.id is null or c.role <> 'customer' or c.parent_id is distinct from auth.uid() then
    raise exception 'NOT_ALLOWED';
  end if;
  select * into k from license_keys
   where holder_id = auth.uid() and status = 'available' and kind = p_kind and (p_days is null or days = p_days)
   order by id limit 1 for update skip locked;
  if k.id is null then raise exception 'NOT_ENOUGH_KEYS:0'; end if;
  update license_keys set status = 'assigned', customer_id = p_customer, assigned_at = now() where id = k.id;
  insert into key_events(key_id, action, from_id, to_id, by_id) values (k.id, 'assigned', auth.uid(), p_customer, auth.uid());
  return k.code;
end $$;

-- ---------- Delete a user below you ----------
-- Unused keys they hold go back to their parent, people under them move up to their parent,
-- a customer's own keys are removed. The login itself is then deleted by the edge function.
create or replace function homeo.delete_user(p_user uuid)
returns void language plpgsql security definer set search_path = homeo as $$
declare t profiles;
begin
  select * into t from profiles where id = p_user;
  if t.id is null then raise exception 'NOT_FOUND'; end if;
  if p_user = auth.uid() or t.role = 'super_admin'
     or not (homeo.my_role() = 'super_admin' or homeo.is_ancestor(auth.uid(), p_user)) then
    raise exception 'NOT_ALLOWED';
  end if;
  update license_keys set holder_id = t.parent_id where holder_id = p_user and status = 'available';
  update license_keys set holder_id = t.parent_id where holder_id = p_user and customer_id is not null and customer_id <> p_user;
  delete from license_keys where customer_id = p_user;
  delete from license_keys where holder_id = p_user;   -- anything left over
  update profiles set parent_id = t.parent_id where parent_id = p_user;
  delete from profiles where id = p_user;
end $$;

-- ---------- Super admin: delete a serial key for good ----------
create or replace function homeo.delete_key(p_code text)
returns void language plpgsql security definer set search_path = homeo as $$
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  delete from license_keys where code = upper(trim(p_code));
  if not found then raise exception 'INVALID_KEY'; end if;
end $$;

revoke execute on function homeo.delete_user(uuid), homeo.delete_key(text) from public, anon;
grant execute on function homeo.transfer_keys(uuid,text,int,int), homeo.assign_key(uuid,text,int),
  homeo.delete_user(uuid), homeo.delete_key(text) to authenticated, service_role;
