-- =====================================================================
-- Homeo Guru — upgrade 4: key transfers with amount (sales record)
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
--  • Super Admin → any Reseller, any Admin, any Customer
--  • Reseller → own Admins     • Admin → own Customers
--  • Every transfer can carry the amount paid (₹) and a note; all go into homeo.key_sales
-- =====================================================================

create table if not exists homeo.key_sales (
  id      bigserial primary key,
  by_id   uuid not null,                 -- who sent the keys
  to_id   uuid not null,                 -- who got them
  kind    text not null,
  days    int,
  qty     int not null,
  amount  numeric(12,2),                 -- money received for these keys (optional)
  note    text,
  at      timestamptz not null default now()
);
create index if not exists ks_by on homeo.key_sales(by_id, at desc);
create index if not exists ks_to on homeo.key_sales(to_id, at desc);
alter table homeo.key_sales enable row level security;
drop policy if exists sales_read on homeo.key_sales;
create policy sales_read on homeo.key_sales for select
  using (homeo.my_role() = 'super_admin' or by_id = auth.uid() or to_id = auth.uid());
grant select on homeo.key_sales to authenticated;
grant all on homeo.key_sales to service_role;
grant usage, select on all sequences in schema homeo to service_role;

-- ---------- Give keys from my stock to a Reseller / Admin ----------
drop function if exists homeo.transfer_keys(uuid, text, int, int);
create or replace function homeo.transfer_keys(p_to uuid, p_kind text, p_qty int, p_days int default null,
                                               p_amount numeric default null, p_note text default null)
returns int language plpgsql security definer set search_path = homeo as $$
declare r text := homeo.my_role(); t profiles; avail int; moved int;
begin
  select * into t from profiles where id = p_to;
  if t.id is null or not t.active
     or not ((r = 'super_admin' and t.role in ('reseller','admin'))
          or (r = 'reseller' and t.role = 'admin' and t.parent_id = auth.uid())) then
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
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note)
    values (auth.uid(), p_to, p_kind, p_days, moved, p_amount, nullif(trim(p_note), ''));
  return moved;
end $$;

-- ---------- Give keys from my stock to a Customer (doctor) ----------
drop function if exists homeo.assign_key(uuid, text, int);
create or replace function homeo.assign_key(p_customer uuid, p_kind text, p_days int default null,
                                            p_qty int default 1, p_amount numeric default null, p_note text default null)
returns setof text language plpgsql security definer set search_path = homeo as $$
declare r text := homeo.my_role(); c profiles; k license_keys; n int := 0;
begin
  select * into c from profiles where id = p_customer;
  if c.id is null or c.role <> 'customer'
     or not (r = 'super_admin' or (r = 'admin' and c.parent_id = auth.uid())) then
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

-- ---------- Super Admin: make new keys straight for someone (with amount) ----------
drop function if exists homeo.generate_keys_for(uuid, text, int, int);
create or replace function homeo.generate_keys_for(p_for uuid, p_kind text, p_qty int, p_days int default null,
                                                   p_amount numeric default null, p_note text default null)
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
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note)
    values (auth.uid(), p_for, p_kind, case when p_kind = 'demo' then d end, n, p_amount, nullif(trim(p_note), ''));
end $$;

revoke execute on function homeo.transfer_keys(uuid,text,int,int,numeric,text),
  homeo.assign_key(uuid,text,int,int,numeric,text),
  homeo.generate_keys_for(uuid,text,int,int,numeric,text) from public, anon;
grant execute on function homeo.transfer_keys(uuid,text,int,int,numeric,text),
  homeo.assign_key(uuid,text,int,int,numeric,text),
  homeo.generate_keys_for(uuid,text,int,int,numeric,text) to authenticated, service_role;
