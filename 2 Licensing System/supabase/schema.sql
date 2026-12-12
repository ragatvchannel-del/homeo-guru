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
declare me profiles; k license_keys; v_exp timestamptz; nxt license_keys;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null or me.role <> 'customer' then raise exception 'NOT_CUSTOMER'; end if;
  if not me.active then raise exception 'BLOCKED'; end if;
  select * into k from license_keys where code = upper(trim(p_code)) and customer_id = me.id for update;
  if k.id is null then raise exception 'INVALID_KEY'; end if;
  if k.status = 'revoked' then raise exception 'REVOKED'; end if;
  if k.status = 'assigned' then
    select greatest(now(), coalesce(max(expires_at), now())) into v_exp
      from license_keys where customer_id = me.id and status = 'active';
    update license_keys set status = 'active', activated_at = now(), expires_at = v_exp + make_interval(days => days)
     where id = k.id;
    insert into key_events(key_id, action, to_id, by_id) values (k.id, 'activated', me.id, me.id);
  end if;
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
