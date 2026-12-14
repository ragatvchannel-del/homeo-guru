-- =====================================================================
-- Homeo Guru — licensing schema (Supabase / Postgres), schema "homeo"
-- Roles: super_admin → reseller → admin → customer
-- Run this whole file once in Supabase: SQL Editor → New query → Run.
-- =====================================================================

-- Everything lives in its own schema "homeo", so it never touches other apps in the same project.
create schema if not exists homeo;
grant usage on schema homeo to anon, authenticated, service_role;

-- ---------- Tables ----------
create table if not exists homeo.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  role        text not null check (role in ('super_admin','reseller','admin','customer')),
  username    text not null unique,
  full_name   text,
  phone       text,
  brand_name  text,          -- customer: hospital / clinic brand shown in the app
  doctor_name text,
  place       text,
  parent_id   uuid references homeo.profiles(id),
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

create table if not exists homeo.license_keys (
  id           bigserial primary key,
  code         text not null unique,
  kind         text not null check (kind in ('demo','month','year')),
  days         int  not null check (days between 1 and 366),
  holder_id    uuid not null references homeo.profiles(id),   -- whose stock it is now
  customer_id  uuid references homeo.profiles(id),            -- set when given to a customer
  status       text not null default 'available'
               check (status in ('available','assigned','active','expired','revoked')),
  created_at   timestamptz not null default now(),
  assigned_at  timestamptz,
  activated_at timestamptz,
  expires_at   timestamptz
);
create index if not exists lk_holder on homeo.license_keys(holder_id, status, kind);
create index if not exists lk_customer on homeo.license_keys(customer_id);

create table if not exists homeo.key_events (
  id      bigserial primary key,
  key_id  bigint references homeo.license_keys(id) on delete cascade,
  action  text not null,          -- created / transferred / reclaimed / assigned / activated / revoked
  from_id uuid, to_id uuid, by_id uuid,
  at      timestamptz not null default now()
);

-- ---------- Helpers ----------
create or replace function homeo.my_role() returns text
language sql stable security definer set search_path = homeo as $$
  select role from profiles where id = auth.uid() and active
$$;

-- true when a is an ancestor (parent, grand-parent …) of b
create or replace function homeo.is_ancestor(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = homeo as $$
  with recursive up(pid) as (
    select parent_id from profiles where id = b
    union all
    select p.parent_id from profiles p join up on p.id = up.pid where up.pid is not null
  )
  select exists (select 1 from up where pid = a)
$$;

create or replace function homeo._new_code() returns text
language sql volatile as $$
  select 'HGURU-' || upper(substr(h,1,4) || '-' || substr(h,5,4) || '-' || substr(h,9,4))
  from (select replace(gen_random_uuid()::text,'-','') as h) x
$$;

create or replace function homeo._kind_days(p_kind text, p_days int) returns int
language plpgsql immutable as $$
begin
  if p_kind = 'year'  then return 365; end if;
  if p_kind = 'month' then return 30;  end if;
  if p_kind = 'demo'  then
    if coalesce(p_days,7) not between 1 and 7 then raise exception 'DEMO_DAYS_1_TO_7'; end if;
    return coalesce(p_days,7);
  end if;
  raise exception 'BAD_KIND';
end $$;

-- ---------- Row level security (read-only from the browser) ----------
alter table homeo.profiles     enable row level security;
alter table homeo.license_keys enable row level security;
alter table homeo.key_events   enable row level security;

drop policy if exists profiles_read on homeo.profiles;
create policy profiles_read on homeo.profiles for select
  using (id = auth.uid() or homeo.my_role() = 'super_admin' or homeo.is_ancestor(auth.uid(), id));

drop policy if exists keys_read on homeo.license_keys;
create policy keys_read on homeo.license_keys for select
  using (homeo.my_role() = 'super_admin' or holder_id = auth.uid() or customer_id = auth.uid()
         or homeo.is_ancestor(auth.uid(), holder_id));

drop policy if exists events_read on homeo.key_events;
create policy events_read on homeo.key_events for select
  using (homeo.my_role() = 'super_admin' or by_id = auth.uid() or to_id = auth.uid() or from_id = auth.uid());
-- No insert / update / delete policies: every change goes through the functions below.
grant select on all tables in schema homeo to authenticated;
grant all on all tables in schema homeo to service_role;
grant usage, select on all sequences in schema homeo to service_role;

-- ---------- Super admin: make master keys ----------
create or replace function homeo.generate_keys(p_kind text, p_qty int, p_days int default null)
returns setof text language plpgsql security definer set search_path = homeo as $$
declare d int := homeo._kind_days(p_kind, p_days); n int := 0; c text; kid bigint;
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  if p_qty not between 1 and 500 then raise exception 'QTY_1_TO_500'; end if;
  while n < p_qty loop
    c := homeo._new_code();
    insert into license_keys(code, kind, days, holder_id) values (c, p_kind, d, auth.uid())
      on conflict (code) do nothing returning id into kid;
    if kid is not null then
      insert into key_events(key_id, action, to_id, by_id) values (kid, 'created', auth.uid(), auth.uid());
      n := n + 1; return next c; kid := null;
    end if;
  end loop;
end $$;

-- ---------- Give keys down one level (super admin → reseller, reseller → admin) ----------
create or replace function homeo.transfer_keys(p_to uuid, p_kind text, p_qty int, p_days int default null)
returns int language plpgsql security definer set search_path = homeo as $$
declare r text := homeo.my_role(); t profiles; avail int; moved int;
begin
  select * into t from profiles where id = p_to;
  if t.id is null or t.parent_id is distinct from auth.uid() or not t.active
     or not ((r = 'super_admin' and t.role = 'reseller') or (r = 'reseller' and t.role = 'admin')) then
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

-- ---------- Take unused keys back from a direct child ----------
create or replace function homeo.reclaim_keys(p_from uuid, p_kind text, p_qty int, p_days int default null)
returns int language plpgsql security definer set search_path = homeo as $$
declare f profiles; moved int;
begin
  select * into f from profiles where id = p_from;
  if f.id is null or f.parent_id is distinct from auth.uid() or f.role not in ('reseller','admin') then
    raise exception 'NOT_ALLOWED';
  end if;
  with picked as (
    select id from license_keys
     where holder_id = p_from and status = 'available' and kind = p_kind and (p_days is null or days = p_days)
     order by id desc limit p_qty for update skip locked
  ), upd as (
    update license_keys k set holder_id = auth.uid() from picked where k.id = picked.id returning k.id
  ), ev as (
    insert into key_events(key_id, action, from_id, to_id, by_id)
    select id, 'reclaimed', p_from, auth.uid(), auth.uid() from upd returning 1
  ) select count(*) into moved from ev;
  return moved;
end $$;

-- ---------- Admin: give one key to a customer ----------
create or replace function homeo.assign_key(p_customer uuid, p_kind text, p_days int default null)
returns text language plpgsql security definer set search_path = homeo as $$
declare c profiles; k license_keys;
begin
  if homeo.my_role() is distinct from 'admin' then raise exception 'NOT_ALLOWED'; end if;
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

-- ---------- Customer: log in with serial key ----------
-- Starts the key on first use. Renewal: a newly assigned key adds its days after the current expiry.
create or replace function homeo.customer_activate(p_code text)
returns json language plpgsql security definer set search_path = homeo as $$
declare
  me profiles;
  k license_keys;
  v_exp timestamptz;
  cp coupons;
  o profiles;
  c text;
  kid bigint;
  v_code text := upper(trim(coalesce(p_code, '')));
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_CUSTOMER'; end if;
  if not me.active then raise exception 'BLOCKED'; end if;

  select * into k from license_keys where code = v_code and customer_id = me.id for update;
  if k.id is not null then
    if k.status = 'revoked' then raise exception 'REVOKED'; end if;
    if k.status = 'assigned' then
      select greatest(now(), coalesce(max(expires_at), now())) into v_exp
        from license_keys where customer_id = me.id and status = 'active';
      update license_keys set status = 'active', activated_at = now(), expires_at = v_exp + make_interval(days => days)
       where id = k.id;
      insert into key_events(key_id, action, to_id, by_id) values (k.id, 'activated', me.id, me.id);
    end if;
    return homeo.customer_status();
  end if;

  select * into cp from coupons where code = v_code for update;
  if cp.id is null or cp.kind <> 'demo' then raise exception 'INVALID_KEY'; end if;
  select * into o from profiles where id = cp.owner_id;
  if not cp.active or o.id is null or not o.active then raise exception 'COUPON_OFF'; end if;
  if current_date < cp.valid_from then raise exception 'COUPON_NOT_STARTED'; end if;
  if cp.valid_to is not null and current_date > cp.valid_to then raise exception 'COUPON_EXPIRED'; end if;
  if cp.max_uses is not null and cp.used >= cp.max_uses then raise exception 'COUPON_USED_UP'; end if;
  if exists (
    select 1 from coupon_uses
     where coupon_id = cp.id
       and (customer_id = me.id or (me.phone is not null and mobile = me.phone))
  ) then
    raise exception 'COUPON_ALREADY_USED';
  end if;

  if o.role = 'super_admin' then
    loop
      c := homeo._new_code();
      insert into license_keys(code, kind, days, holder_id, customer_id, status, assigned_at)
        values (c, 'demo', cp.days, o.id, me.id, 'assigned', now()) on conflict (code) do nothing returning id into kid;
      exit when kid is not null;
    end loop;
  else
    select * into k from license_keys where holder_id = o.id and status = 'available' and kind = 'demo'
      order by (days = cp.days) desc, id limit 1 for update skip locked;
    if k.id is null then raise exception 'NO_DEMO_STOCK'; end if;
    update license_keys set status = 'assigned', customer_id = me.id, assigned_at = now(), days = cp.days
     where id = k.id returning id into kid;
  end if;

  insert into key_events(key_id, action, from_id, to_id, by_id) values (kid, 'assigned', o.id, me.id, o.id);
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note) values (o.id, me.id, 'demo', cp.days, 1, 0, 'Coupon ' || cp.code);
  insert into coupon_uses(coupon_id, customer_id, mobile) values (cp.id, me.id, coalesce(me.phone, me.username));
  update coupons set used = used + 1 where id = cp.id;

  select greatest(now(), coalesce(max(expires_at), now())) into v_exp
    from license_keys where customer_id = me.id and status = 'active';
  update license_keys set status = 'active', activated_at = now(), expires_at = v_exp + make_interval(days => cp.days)
   where id = kid;
  insert into key_events(key_id, action, to_id, by_id) values (kid, 'activated', me.id, me.id);

  return homeo.customer_status();
end $$;

-- Customer: current licence (called when the app opens). Auto-starts the next assigned key when the old one ends.
create or replace function homeo.customer_status()
returns json language plpgsql security definer set search_path = homeo as $$
declare me profiles; v_exp timestamptz; nxt license_keys;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_CUSTOMER'; end if;
  if not me.active then raise exception 'BLOCKED'; end if;
  update license_keys set status = 'expired' where customer_id = me.id and status = 'active' and expires_at < now();
  select max(expires_at) into v_exp from license_keys where customer_id = me.id and status = 'active';
  if v_exp is null then
    select * into nxt from license_keys where customer_id = me.id and status = 'assigned' order by assigned_at limit 1 for update;
    if nxt.id is not null then
      update license_keys set status = 'active', activated_at = now(), expires_at = now() + make_interval(days => days)
       where id = nxt.id returning expires_at into v_exp;
      insert into key_events(key_id, action, to_id, by_id) values (nxt.id, 'activated', me.id, me.id);
    end if;
  end if;
  if v_exp is null then raise exception 'EXPIRED'; end if;
  return json_build_object('username', me.username, 'brand', me.brand_name, 'doctor', me.doctor_name,
                           'place', me.place, 'expires_at', v_exp);
end $$;

-- ---------- Block / unblock anyone below you ----------
create or replace function homeo.set_user_active(p_user uuid, p_active boolean)
returns void language plpgsql security definer set search_path = homeo as $$
begin
  if not (homeo.my_role() = 'super_admin' or homeo.is_ancestor(auth.uid(), p_user)) or p_user = auth.uid() then
    raise exception 'NOT_ALLOWED';
  end if;
  update profiles set active = p_active where id = p_user;
end $$;

-- ---------- Edit a customer's brand details ----------
create or replace function homeo.update_customer(p_id uuid, p_brand text, p_doctor text, p_phone text, p_place text)
returns void language plpgsql security definer set search_path = homeo as $$
begin
  if not (homeo.my_role() = 'super_admin' or homeo.is_ancestor(auth.uid(), p_id)) then raise exception 'NOT_ALLOWED'; end if;
  update profiles set brand_name = p_brand, doctor_name = p_doctor, phone = p_phone, place = p_place
   where id = p_id and role = 'customer';
end $$;

-- ---------- Super admin: cancel a key ----------
create or replace function homeo.revoke_key(p_code text)
returns void language plpgsql security definer set search_path = homeo as $$
declare kid bigint;
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  update license_keys set status = 'revoked' where code = upper(trim(p_code)) returning id into kid;
  if kid is null then raise exception 'INVALID_KEY'; end if;
  insert into key_events(key_id, action, by_id) values (kid, 'revoked', auth.uid());
end $$;

-- Only signed-in users may call the functions; helpers stay internal.
revoke execute on all functions in schema homeo from public;
revoke execute on all functions in schema homeo from anon;
grant execute on function homeo.my_role(), homeo.is_ancestor(uuid,uuid),
  homeo.generate_keys(text,int,int), homeo.transfer_keys(uuid,text,int,int), homeo.reclaim_keys(uuid,text,int,int),
  homeo.assign_key(uuid,text,int), homeo.customer_activate(text), homeo.customer_status(),
  homeo.set_user_active(uuid,boolean), homeo.update_customer(uuid,text,text,text,text), homeo.revoke_key(text)
  to authenticated, service_role;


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

-- =====================================================================
-- Homeo Guru — upgrade 6: coupon codes (demo 1–7 days, or discount % / ₹)
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
--  • Super Admin, Reseller and Admin can make coupons with a from-date and to-date
--  • Demo coupon: a doctor enters the code or scans the QR and gets a demo account at once
--      - Reseller / Admin coupons use their own demo key stock; Super Admin coupons make a new key
--  • Discount coupon: % or ₹ off, applied by the seller when sending keys
-- =====================================================================
create table if not exists homeo.coupons (
  id          bigserial primary key,
  code        text not null unique,
  owner_id    uuid not null references homeo.profiles(id) on delete cascade,
  kind        text not null check (kind in ('demo','discount')),
  days        int check (days between 1 and 7),
  disc_type   text check (disc_type in ('pct','amt')),
  disc_value  numeric(12,2),
  valid_from  date not null default current_date,
  valid_to    date,
  max_uses    int,
  used        int not null default 0,
  title       text,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  constraint coupons_dates_ok check (valid_to is null or valid_to >= valid_from),
  check ((kind = 'demo' and days is not null) or (kind = 'discount' and disc_type is not null and disc_value > 0))
);
create table if not exists homeo.coupon_uses (
  id          bigserial primary key,
  coupon_id   bigint not null references homeo.coupons(id) on delete cascade,
  customer_id uuid,
  mobile      text,
  at          timestamptz not null default now()
);
create index if not exists cu_coupon on homeo.coupon_uses(coupon_id);
alter table homeo.coupons enable row level security;
alter table homeo.coupon_uses enable row level security;
drop policy if exists coupons_read on homeo.coupons;
create policy coupons_read on homeo.coupons for select
  using (homeo.my_role() = 'super_admin' or owner_id = auth.uid());
drop policy if exists coupon_uses_read on homeo.coupon_uses;
create policy coupon_uses_read on homeo.coupon_uses for select
  using (homeo.my_role() = 'super_admin' or exists (select 1 from homeo.coupons c where c.id = coupon_id and c.owner_id = auth.uid()));
grant select on homeo.coupons, homeo.coupon_uses to authenticated;
grant all on homeo.coupons, homeo.coupon_uses to service_role;
grant usage, select on all sequences in schema homeo to service_role;

-- ---------- make a coupon ----------
drop function if exists homeo.create_coupon(text,date,int,text,numeric,date,int,text,text);
create or replace function homeo.create_coupon(p_kind text, p_valid_to date default null, p_days int default null,
  p_disc_type text default null, p_disc_value numeric default null, p_valid_from date default null,
  p_max_uses int default null, p_title text default null, p_code text default null)
returns text language plpgsql security definer set search_path = homeo as $$
declare c text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
begin
  if homeo.my_role() not in ('super_admin','reseller','admin') then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'demo' and coalesce(p_days, 0) not between 1 and 7 then raise exception 'DEMO_DAYS_1_TO_7'; end if;
  if p_kind = 'discount' and (p_disc_type not in ('pct','amt') or coalesce(p_disc_value, 0) <= 0
                              or (p_disc_type = 'pct' and p_disc_value > 100)) then raise exception 'BAD_DISCOUNT'; end if;
  if p_valid_to is not null and p_valid_to < coalesce(p_valid_from, current_date) then raise exception 'BAD_DATES'; end if;
  if c = '' then c := 'HG' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6)); end if;
  if length(c) not between 4 and 20 then raise exception 'BAD_CODE'; end if;
  if exists (select 1 from coupons where code = c) then raise exception 'CODE_TAKEN'; end if;
  insert into coupons(code, owner_id, kind, days, disc_type, disc_value, valid_from, valid_to, max_uses, title)
  values (c, auth.uid(), p_kind, case when p_kind = 'demo' then p_days end,
          case when p_kind = 'discount' then p_disc_type end, case when p_kind = 'discount' then p_disc_value end,
          coalesce(p_valid_from, current_date), p_valid_to, nullif(p_max_uses, 0), nullif(trim(p_title), ''));
  return c;
end $$;

-- ---------- switch a coupon on/off, or delete it (owner or super admin) ----------
create or replace function homeo.set_coupon(p_code text, p_active boolean default null, p_delete boolean default false)
returns void language plpgsql security definer set search_path = homeo as $$
declare k coupons;
begin
  select * into k from coupons where code = upper(trim(p_code));
  if k.id is null then raise exception 'INVALID_COUPON'; end if;
  if not (homeo.my_role() = 'super_admin' or k.owner_id = auth.uid()) then raise exception 'NOT_ALLOWED'; end if;
  if p_delete then delete from coupons where id = k.id; else update coupons set active = p_active where id = k.id; end if;
end $$;

-- ---------- public: what does this code give? (used by the coupon page, no login) ----------
create or replace function homeo.coupon_info(p_code text)
returns json language plpgsql stable security definer set search_path = homeo as $$
declare k coupons; o profiles; st text;
begin
  select * into k from coupons where code = upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  if k.id is null then raise exception 'INVALID_COUPON'; end if;
  select * into o from profiles where id = k.owner_id;
  st := case when not k.active or not o.active then 'off'
             when current_date < k.valid_from then 'not_started'
             when current_date > k.valid_to then 'expired'
             when k.max_uses is not null and k.used >= k.max_uses then 'used_up'
             else 'ok' end;
  return json_build_object('code', k.code, 'kind', k.kind, 'days', k.days, 'disc_type', k.disc_type,
    'disc_value', k.disc_value, 'valid_from', k.valid_from, 'valid_to', k.valid_to, 'title', k.title, 'status', st,
    'seller', coalesce(nullif(o.brand_name, ''), o.full_name, o.username), 'seller_phone', o.phone);
end $$;

-- ---------- server only: give the demo key for a new doctor (called by the edge function) ----------
create or replace function homeo.coupon_redeem(p_code text, p_customer uuid, p_mobile text)
returns text language plpgsql security definer set search_path = homeo as $$
declare k coupons; o profiles; key license_keys; c text; kid bigint;
begin
  select * into k from coupons where code = upper(trim(p_code)) for update;
  if k.id is null or k.kind <> 'demo' then raise exception 'INVALID_COUPON'; end if;
  select * into o from profiles where id = k.owner_id;
  if not k.active or not o.active then raise exception 'COUPON_OFF'; end if;
  if current_date < k.valid_from or current_date > k.valid_to then raise exception 'COUPON_EXPIRED'; end if;
  if k.max_uses is not null and k.used >= k.max_uses then raise exception 'COUPON_USED_UP'; end if;
  if exists (select 1 from coupon_uses where coupon_id = k.id and mobile = p_mobile) then raise exception 'COUPON_ALREADY_USED'; end if;
  if o.role = 'super_admin' then
    loop
      c := homeo._new_code();
      insert into license_keys(code, kind, days, holder_id, customer_id, status, assigned_at)
        values (c, 'demo', k.days, o.id, p_customer, 'assigned', now()) on conflict (code) do nothing returning id into kid;
      exit when kid is not null;
    end loop;
  else
    select * into key from license_keys where holder_id = o.id and status = 'available' and kind = 'demo'
      order by (days = k.days) desc, id limit 1 for update skip locked;
    if key.id is null then raise exception 'NO_DEMO_STOCK'; end if;
    update license_keys set status = 'assigned', customer_id = p_customer, assigned_at = now(), days = k.days
     where id = key.id returning id, code into kid, c;
  end if;
  insert into key_events(key_id, action, from_id, to_id, by_id) values (kid, 'assigned', o.id, p_customer, o.id);
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note) values (o.id, p_customer, 'demo', k.days, 1, 0, 'Coupon ' || k.code);
  insert into coupon_uses(coupon_id, customer_id, mobile) values (k.id, p_customer, p_mobile);
  update coupons set used = used + 1 where id = k.id;
  return c;
end $$;

-- ---------- seller applies a discount coupon while sending keys ----------
create or replace function homeo.coupon_apply(p_code text, p_customer uuid)
returns json language plpgsql security definer set search_path = homeo as $$
declare k coupons; info json;
begin
  if homeo.my_role() not in ('super_admin','reseller','admin') then raise exception 'NOT_ALLOWED'; end if;
  info := homeo.coupon_info(p_code);
  select * into k from coupons where code = info->>'code' for update;
  if k.kind <> 'discount' then raise exception 'NOT_DISCOUNT'; end if;
  if info->>'status' <> 'ok' then raise exception 'COUPON_%', upper(info->>'status'); end if;
  insert into coupon_uses(coupon_id, customer_id) values (k.id, p_customer);
  update coupons set used = used + 1 where id = k.id;
  return info;
end $$;

revoke execute on function homeo.create_coupon(text,date,int,text,numeric,date,int,text,text),
  homeo.set_coupon(text,boolean,boolean), homeo.coupon_info(text), homeo.coupon_redeem(text,uuid,text), homeo.coupon_apply(text,uuid) from public, anon;
grant execute on function homeo.create_coupon(text,date,int,text,numeric,date,int,text,text),
  homeo.set_coupon(text,boolean,boolean), homeo.coupon_apply(text,uuid) to authenticated, service_role;
grant execute on function homeo.coupon_info(text) to anon, authenticated, service_role;
grant execute on function homeo.coupon_redeem(text,uuid,text) to service_role;

-- =====================================================================
-- Homeo Guru — upgrade 7: coupons without dates + plans / Buy now after the demo
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
--  • A coupon can have no end date (works any time; each mobile still only once)
--  • Super Admin sets plan prices (default: 1 month ₹999, 1 year ₹9,999)
--  • Each seller (Super Admin / Reseller / Admin) can save a UPI ID; a doctor's "Buy now" pays their own seller
-- =====================================================================

-- ---------- coupons: end date optional ----------
alter table homeo.coupons alter column valid_to drop not null;
do $$ declare c text; begin
  for c in select conname from pg_constraint
            where conrelid = 'homeo.coupons'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%valid_to >= valid_from%' loop
    execute format('alter table homeo.coupons drop constraint %I', c);
  end loop;
end $$;
alter table homeo.coupons drop constraint if exists coupons_dates_ok;
alter table homeo.coupons add constraint coupons_dates_ok check (valid_to is null or valid_to >= valid_from);

drop function if exists homeo.create_coupon(text,date,int,text,numeric,date,int,text,text);
create or replace function homeo.create_coupon(p_kind text, p_valid_to date default null, p_days int default null,
  p_disc_type text default null, p_disc_value numeric default null, p_valid_from date default null,
  p_max_uses int default null, p_title text default null, p_code text default null)
returns text language plpgsql security definer set search_path = homeo as $$
declare c text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
begin
  if homeo.my_role() not in ('super_admin','reseller','admin') then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'demo' and coalesce(p_days, 0) not between 1 and 7 then raise exception 'DEMO_DAYS_1_TO_7'; end if;
  if p_kind = 'discount' and (p_disc_type not in ('pct','amt') or coalesce(p_disc_value, 0) <= 0
                              or (p_disc_type = 'pct' and p_disc_value > 100)) then raise exception 'BAD_DISCOUNT'; end if;
  if p_valid_to is not null and p_valid_to < coalesce(p_valid_from, current_date) then raise exception 'BAD_DATES'; end if;
  if c = '' then c := 'HG' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6)); end if;
  if length(c) not between 4 and 20 then raise exception 'BAD_CODE'; end if;
  if exists (select 1 from coupons where code = c) then raise exception 'CODE_TAKEN'; end if;
  insert into coupons(code, owner_id, kind, days, disc_type, disc_value, valid_from, valid_to, max_uses, title)
  values (c, auth.uid(), p_kind, case when p_kind = 'demo' then p_days end,
          case when p_kind = 'discount' then p_disc_type end, case when p_kind = 'discount' then p_disc_value end,
          coalesce(p_valid_from, current_date), p_valid_to, nullif(p_max_uses, 0), nullif(trim(p_title), ''));
  return c;
end $$;

-- ---------- plan prices (Super Admin) ----------
create table if not exists homeo.settings (key text primary key, value text);
alter table homeo.settings enable row level security;
grant all on homeo.settings to service_role;
insert into homeo.settings(key, value) values ('price_month', '999'), ('price_year', '9999') on conflict (key) do nothing;

create or replace function homeo.set_prices(p_month numeric, p_year numeric)
returns void language plpgsql security definer set search_path = homeo as $$
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  if coalesce(p_month, 0) <= 0 or coalesce(p_year, 0) <= 0 then raise exception 'BAD_PRICE'; end if;
  insert into settings(key, value) values ('price_month', p_month::text), ('price_year', p_year::text)
    on conflict (key) do update set value = excluded.value;
end $$;

create or replace function homeo.get_prices()
returns json language sql stable security definer set search_path = homeo as $$
  select json_build_object('month', coalesce((select value from settings where key = 'price_month'), '999')::numeric,
                           'year',  coalesce((select value from settings where key = 'price_year'),  '9999')::numeric)
$$;

-- ---------- each seller's payment details ----------
alter table homeo.profiles add column if not exists upi_id text;
create or replace function homeo.set_my_payment(p_upi text, p_phone text default null)
returns void language plpgsql security definer set search_path = homeo as $$
begin
  if homeo.my_role() not in ('super_admin','reseller','admin') then raise exception 'NOT_ALLOWED'; end if;
  if nullif(trim(p_upi), '') is not null and trim(p_upi) !~ '^[A-Za-z0-9.\-_]{2,}@[A-Za-z0-9.\-]{2,}$' then raise exception 'BAD_UPI'; end if;
  update profiles set upi_id = nullif(trim(p_upi), ''), phone = coalesce(nullif(trim(p_phone), ''), phone) where id = auth.uid();
end $$;

-- ---------- doctor: who to pay and how much (works even after the licence ends) ----------
create or replace function homeo.buy_info()
returns json language plpgsql stable security definer set search_path = homeo as $$
declare me profiles; s profiles; sa profiles;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_CUSTOMER'; end if;
  select * into s  from profiles where id = me.parent_id;
  select * into sa from profiles where role = 'super_admin' order by created_at limit 1;
  return json_build_object('username', me.username, 'brand', me.brand_name, 'prices', homeo.get_prices(),
    'seller', coalesce(nullif(s.brand_name, ''), s.full_name, s.username, sa.full_name),
    'seller_phone', coalesce(nullif(s.phone, ''), sa.phone),
    'upi', coalesce(s.upi_id, sa.upi_id),
    'upi_name', case when s.upi_id is not null then coalesce(s.full_name, s.username) else coalesce(sa.full_name, 'Homeo Guru') end);
end $$;

revoke execute on function homeo.set_prices(numeric,numeric), homeo.get_prices(), homeo.set_my_payment(text,text), homeo.buy_info(),
  homeo.create_coupon(text,date,int,text,numeric,date,int,text,text) from public, anon;
grant execute on function homeo.set_prices(numeric,numeric), homeo.set_my_payment(text,text), homeo.buy_info(),
  homeo.create_coupon(text,date,int,text,numeric,date,int,text,text) to authenticated, service_role;
grant execute on function homeo.get_prices() to anon, authenticated, service_role;

-- ---------- Customer feedback (upgrade 8) ----------
create table if not exists homeo.feedback (
  id bigserial primary key,
  customer_id uuid not null references homeo.profiles(id) on delete cascade,
  rating int not null check (rating between 1 and 5),
  suggestion text,
  app_version text,
  license_expires_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists feedback_customer_idx on homeo.feedback(customer_id, created_at desc);
alter table homeo.feedback enable row level security;
grant all on homeo.feedback to service_role;

create or replace function homeo.customer_status()
returns json language plpgsql security definer set search_path = homeo as $$
declare me profiles; v_exp timestamptz; v_act timestamptz; nxt license_keys; v_fb boolean;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_CUSTOMER'; end if;
  if not me.active then raise exception 'BLOCKED'; end if;
  update license_keys set status = 'expired' where customer_id = me.id and status = 'active' and expires_at < now();
  select max(expires_at), min(activated_at) into v_exp, v_act from license_keys where customer_id = me.id and status = 'active';
  if v_exp is null then
    select * into nxt from license_keys where customer_id = me.id and status = 'assigned' order by assigned_at limit 1 for update;
    if nxt.id is not null then
      update license_keys set status = 'active', activated_at = now(), expires_at = now() + make_interval(days => days)
       where id = nxt.id returning expires_at, activated_at into v_exp, v_act;
      insert into key_events(key_id, action, to_id, by_id) values (nxt.id, 'activated', me.id, me.id);
    end if;
  end if;
  if v_exp is null then raise exception 'EXPIRED'; end if;
  select exists(select 1 from feedback where customer_id = me.id and license_expires_at = v_exp) into v_fb;
  return json_build_object('username', me.username, 'brand', me.brand_name, 'doctor', me.doctor_name,
                           'place', me.place, 'expires_at', v_exp, 'activated_at', v_act, 'feedback_given', v_fb);
end $$;

create or replace function homeo.submit_feedback(p_rating int, p_suggestion text default null, p_version text default null)
returns void language plpgsql security definer set search_path = homeo as $$
declare me profiles; v_exp timestamptz;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_CUSTOMER'; end if;
  if not me.active then raise exception 'BLOCKED'; end if;
  if coalesce(p_rating, 0) not between 1 and 5 then raise exception 'BAD_RATING'; end if;
  select max(expires_at) into v_exp from license_keys where customer_id = me.id and status = 'active';
  insert into feedback(customer_id, rating, suggestion, app_version, license_expires_at)
  values (me.id, p_rating, nullif(trim(p_suggestion), ''), nullif(trim(p_version), ''), v_exp);
end $$;

create or replace function homeo.list_feedback()
returns table (
  id bigint,
  rating int,
  suggestion text,
  app_version text,
  created_at timestamptz,
  username text,
  doctor_name text,
  brand_name text,
  place text,
  phone text
) language plpgsql security definer set search_path = homeo as $$
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  return query
  select f.id, f.rating, f.suggestion, f.app_version, f.created_at,
         p.username, p.doctor_name, p.brand_name, p.place, p.phone
    from feedback f
    join profiles p on p.id = f.customer_id
   order by f.created_at desc
   limit 500;
end $$;

revoke execute on function homeo.submit_feedback(int,text,text), homeo.list_feedback() from public, anon;
grant execute on function homeo.submit_feedback(int,text,text), homeo.list_feedback() to authenticated, service_role;

-- ---------- Customer self-signup + 7-day trial coupon (upgrade 10) ----------
alter table homeo.profiles add column if not exists age int;

create or replace function homeo.signup_issue_7day_coupon(
  p_customer uuid,
  p_mobile text,
  p_coupon_code text default null
)
returns text language plpgsql security definer set search_path = homeo as $$
declare
  sa profiles;
  v_code text := upper(regexp_replace(coalesce(p_coupon_code, ''), '[^A-Za-z0-9\-]', '', 'g'));
  kid bigint;
begin
  select * into sa from profiles where role = 'super_admin' order by created_at limit 1;
  if sa.id is null then raise exception 'NO_SUPER_ADMIN'; end if;

  if v_code = '' then
    v_code := 'HG7-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
  end if;

  loop
    insert into license_keys(code, kind, days, holder_id, customer_id, status, assigned_at)
      values (v_code, 'demo', 7, sa.id, p_customer, 'assigned', now())
      on conflict (code) do nothing
      returning id into kid;
    exit when kid is not null;
    v_code := 'HG7-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
  end loop;

  insert into key_events(key_id, action, from_id, to_id, by_id)
    values (kid, 'assigned', sa.id, p_customer, sa.id);
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note)
    values (sa.id, p_customer, 'demo', 7, 1, 0, 'Signup 7-day trial ' || v_code);

  return v_code;
end $$;

revoke execute on function homeo.signup_issue_7day_coupon(uuid, text, text) from public, anon, authenticated;
grant execute on function homeo.signup_issue_7day_coupon(uuid, text, text) to service_role;

-- =====================================================================
-- Homeo Guru — upgrade 11: referral
-- Every doctor gets a referral code. When N new doctors (default 5) join
-- through it, a one-time discount coupon (default 10%) is made for them.
-- Every further N joins makes another coupon.
-- Run after upgrade-10-signup.sql. Safe to run again.
-- =====================================================================

alter table homeo.profiles add column if not exists ref_code    text;
alter table homeo.profiles add column if not exists referred_by uuid references homeo.profiles(id) on delete set null;
alter table homeo.profiles add column if not exists ref_given   int not null default 0;
alter table homeo.profiles add column if not exists ref_reward  text;
create unique index if not exists profiles_ref_code_key on homeo.profiles(ref_code);
create index if not exists profiles_referred_by_idx on homeo.profiles(referred_by);

insert into homeo.settings(key, value) values ('ref_need', '5'), ('ref_pct', '10'), ('ref_days', '7')
  on conflict (key) do nothing;

-- ---------- referral settings (super admin) ----------
create or replace function homeo.get_ref_settings()
returns json language sql stable security definer set search_path = homeo as $$
  select json_build_object(
    'need', coalesce((select value from settings where key = 'ref_need'), '5')::int,
    'pct',  coalesce((select value from settings where key = 'ref_pct'),  '10')::numeric,
    'days', coalesce((select value from settings where key = 'ref_days'), '7')::int)
$$;

create or replace function homeo.set_ref_settings(p_need int, p_pct numeric, p_days int)
returns void language plpgsql security definer set search_path = homeo as $$
begin
  if homeo.my_role() is distinct from 'super_admin' then raise exception 'NOT_ALLOWED'; end if;
  if coalesce(p_need, 0) < 1 or p_need > 100 then raise exception 'BAD_NEED'; end if;
  if coalesce(p_pct, 0) <= 0 or p_pct > 100 then raise exception 'BAD_PCT'; end if;
  if coalesce(p_days, 0) < 1 or p_days > 7 then raise exception 'BAD_DAYS'; end if;
  insert into settings(key, value) values ('ref_need', p_need::text), ('ref_pct', p_pct::text), ('ref_days', p_days::text)
    on conflict (key) do update set value = excluded.value;
end $$;

-- ---------- a doctor's own referral status (makes the code and rewards) ----------
create or replace function homeo.my_referral()
returns json language plpgsql security definer set search_path = homeo as $$
declare me profiles; s json; need int; pct numeric; joined int; earned int; c text; owner uuid; rw coupons;
begin
  select * into me from profiles where id = auth.uid() for update;
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_ALLOWED'; end if;
  if me.ref_code is null then
    loop
      c := 'R' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));
      c := translate(c, '01', 'XY');
      begin
        update profiles set ref_code = c where id = me.id;
        exit;
      exception when unique_violation then null;
      end;
    end loop;
    me.ref_code := c;
  end if;
  s := homeo.get_ref_settings(); need := (s->>'need')::int; pct := (s->>'pct')::numeric;
  select count(*) into joined from profiles where referred_by = me.id;
  earned := joined / need;
  while me.ref_given < earned loop
    owner := coalesce(me.parent_id, (select id from profiles where role = 'super_admin' order by created_at limit 1));
    loop
      c := 'REF' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));
      c := translate(c, '01', 'XY');
      exit when not exists (select 1 from coupons where code = c);
    end loop;
    insert into coupons(code, owner_id, kind, disc_type, disc_value, valid_from, valid_to, max_uses, title)
      values (c, owner, 'discount', 'pct', pct, current_date, null, 1, 'Referral reward — ' || me.username);
    me.ref_given := me.ref_given + 1; me.ref_reward := c;
    update profiles set ref_given = me.ref_given, ref_reward = c where id = me.id;
  end loop;
  select * into rw from coupons where code = me.ref_reward;
  return json_build_object('code', me.ref_code, 'joined', joined, 'need', need, 'pct', pct,
    'next', need - (joined % need), 'reward', me.ref_reward,
    'reward_ok', rw.id is not null and rw.active and rw.used < coalesce(rw.max_uses, 1));
end $$;

-- ---------- public: is this referral code valid? ----------
create or replace function homeo.referral_info(p_code text)
returns json language sql stable security definer set search_path = homeo as $$
  select case when p.id is null then json_build_object('status', 'invalid')
              when not p.active then json_build_object('status', 'off')
              else json_build_object('status', 'ok', 'code', p.ref_code,
                     'name', coalesce(nullif(p.doctor_name, ''), p.username), 'brand', p.brand_name,
                     'days', (homeo.get_ref_settings()->>'days')::int) end
  from (select 1) x left join profiles p on p.ref_code = upper(trim(p_code)) and p.role = 'customer'
$$;

-- ---------- service role: give the new doctor a demo key ----------
create or replace function homeo.referral_redeem(p_code text, p_customer uuid, p_mobile text)
returns text language plpgsql security definer set search_path = homeo as $$
declare r profiles; seller uuid; d int; c text; kid bigint;
begin
  select * into r from profiles where ref_code = upper(trim(p_code)) and role = 'customer';
  if r.id is null then raise exception 'INVALID_REFERRAL'; end if;
  if not r.active then raise exception 'REFERRAL_OFF'; end if;
  if r.id = p_customer then raise exception 'INVALID_REFERRAL'; end if;
  d := (homeo.get_ref_settings()->>'days')::int;
  seller := coalesce(r.parent_id, (select id from profiles where role = 'super_admin' order by created_at limit 1));
  update profiles set referred_by = r.id where id = p_customer;
  loop
    c := homeo._new_code();
    insert into license_keys(code, kind, days, holder_id, customer_id, status, assigned_at)
      values (c, 'demo', d, seller, p_customer, 'assigned', now()) on conflict (code) do nothing returning id into kid;
    exit when kid is not null;
  end loop;
  insert into key_events(key_id, action, from_id, to_id, by_id) values (kid, 'assigned', seller, p_customer, seller);
  insert into key_sales(by_id, to_id, kind, days, qty, amount, note) values (seller, p_customer, 'demo', d, 1, 0, 'Referral ' || r.ref_code || ' (' || r.username || ')');
  return c;
end $$;

revoke execute on function homeo.get_ref_settings(), homeo.set_ref_settings(int,numeric,int), homeo.my_referral(),
  homeo.referral_info(text), homeo.referral_redeem(text,uuid,text) from public, anon;
grant execute on function homeo.get_ref_settings(), homeo.set_ref_settings(int,numeric,int), homeo.my_referral() to authenticated, service_role;
grant execute on function homeo.referral_info(text) to anon, authenticated, service_role;
grant execute on function homeo.referral_redeem(text,uuid,text) to service_role;

notify pgrst, 'reload schema';
