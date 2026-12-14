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
