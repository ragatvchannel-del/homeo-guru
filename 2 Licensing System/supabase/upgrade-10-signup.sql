-- =====================================================================
-- Homeo Guru — upgrade 10: Customer self-signup + 7-day one-time trial coupon
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
-- =====================================================================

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

  -- Ensure uniqueness of the generated 7-day key/coupon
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
