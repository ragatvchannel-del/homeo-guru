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
