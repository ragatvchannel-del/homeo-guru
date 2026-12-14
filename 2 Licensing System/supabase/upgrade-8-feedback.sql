-- =====================================================================
-- Homeo Guru — upgrade 8: Customer feedback (1-5 stars + update suggestions)
-- Run once in Supabase: SQL Editor → New query → paste all → Run. Safe to run again.
-- =====================================================================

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

-- Update customer_status() to also return activated_at and feedback_given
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

-- Customer submits 1-5 star rating + improvement/update suggestion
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

-- Super Admin lists all customer feedback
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
