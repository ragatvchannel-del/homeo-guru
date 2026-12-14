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

-- refresh the API so the app can see the new functions straight away
notify pgrst, 'reload schema';
