-- =====================================================================
-- Homeo Guru — upgrade 9: Use a common demo coupon code (1-7 days) in the Serial key / Coupon box
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
--  • Customers can paste either a Serial key (HGURU-...) OR a common demo Coupon code
--  • Works for Super Admin / Reseller / Admin demo coupons (1-7 days)
--  • Each customer/mobile can use a coupon only ONCE
-- =====================================================================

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

  -- 1. Try normal serial key assigned to this customer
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

  -- 2. Otherwise try common demo coupon code (1-7 days)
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
