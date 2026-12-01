-- =====================================================================
-- Nader Studio: Promo codes + bookings (Supabase / Postgres)
-- Run this whole file once in: Supabase Dashboard > SQL Editor > New query > Run
-- Safe to re-run: it only creates what is missing and re-creates the functions.
-- =====================================================================

-- ---------- Tables ----------

create table if not exists public.admins (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.promo_codes (
  id           uuid primary key default gen_random_uuid(),
  code         text not null check (code ~ '^[A-Za-z0-9_-]{3,30}$'),
  percent      numeric(5,2) not null check (percent > 0 and percent <= 100),
  -- hard ceiling: a discount can never be more than 1000 EGP, whatever the package costs
  max_discount numeric(10,2) not null default 1000 check (max_discount > 0 and max_discount <= 1000),
  active       boolean not null default true,
  starts_at    timestamptz,
  ends_at      timestamptz,
  max_uses     integer check (max_uses is null or max_uses > 0),   -- NULL = unlimited
  used_count   integer not null default 0 check (used_count >= 0),
  note         text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  constraint promo_dates_ok check (ends_at is null or starts_at is null or ends_at > starts_at)
);

create unique index if not exists promo_codes_code_uidx on public.promo_codes (upper(btrim(code)));

create table if not exists public.bookings (
  id            uuid primary key default gen_random_uuid(),
  created_at    timestamptz not null default now(),
  status        text not null default 'new' check (status in ('new','confirmed','cancelled')),
  groom         text,
  bride         text,
  phone         text,
  governorate   text,
  venue         text,
  event_date    date,
  shoot_type    text,
  package_name  text,
  package_price numeric(10,2) not null check (package_price >= 0),
  addons        text,
  addons_total  numeric(10,2) not null default 0 check (addons_total >= 0),
  transport     numeric(10,2) not null default 0 check (transport >= 0),
  promo_id      uuid references public.promo_codes(id) on delete set null,
  promo_code    text,
  discount      numeric(10,2) not null default 0 check (discount >= 0 and discount <= 1000),
  total         numeric(10,2) not null check (total >= 0),
  deposit       numeric(10,2),
  notes         text,
  lang          text
);

create index if not exists bookings_created_idx on public.bookings (created_at desc);
create index if not exists bookings_phone_idx   on public.bookings (phone, created_at desc);

-- keep updated_at honest, whatever the client sends
create or replace function public._touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists promo_codes_touch on public.promo_codes;
create trigger promo_codes_touch before update on public.promo_codes
  for each row execute function public._touch_updated_at();

-- ---------- Who is an admin ----------

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid())
$$;

-- ---------- Row Level Security ----------
-- Nobody (not even a logged-in visitor) can read or write these tables directly,
-- except admins. Customers only talk to the two functions further down.

alter table public.admins      enable row level security;
alter table public.promo_codes enable row level security;
alter table public.bookings    enable row level security;

drop policy if exists admins_self_read     on public.admins;
drop policy if exists promo_admin_all      on public.promo_codes;
drop policy if exists bookings_admin_read  on public.bookings;

create policy admins_self_read on public.admins
  for select to authenticated using (user_id = auth.uid());

create policy promo_admin_all on public.promo_codes
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy bookings_admin_read on public.bookings
  for select to authenticated using (public.is_admin());

-- ---------- Table privileges (second lock, on top of RLS) ----------

revoke all on table public.admins, public.promo_codes, public.bookings from anon, authenticated;

grant select on public.admins   to authenticated;
grant select on public.bookings to authenticated;
grant select, delete on public.promo_codes to authenticated;
grant insert (code, percent, max_discount, active, starts_at, ends_at, max_uses, note)
  on public.promo_codes to authenticated;
-- used_count is NOT here: an admin cannot edit the usage counter by hand
grant update (code, percent, max_discount, active, starts_at, ends_at, max_uses, note)
  on public.promo_codes to authenticated;

revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- ---------- Blocked dates (days you are not available) ----------

create table if not exists public.blocked_dates (
  day        date primary key,
  reason     text,
  created_at timestamptz not null default now()
);

alter table public.blocked_dates enable row level security;
drop policy if exists blocked_admin_read on public.blocked_dates;
create policy blocked_admin_read on public.blocked_dates
  for select to authenticated using (public.is_admin());

revoke all on table public.blocked_dates from anon, authenticated;
grant select on public.blocked_dates to authenticated;   -- writes only through set_blocked() below

-- ---------- Server-side logic ----------

-- Why a code can or cannot be used right now: ok / invalid / inactive / not_started / expired / exhausted
create or replace function public._promo_reason(p_code text) returns text
language plpgsql stable security definer set search_path = public as $$
declare r public.promo_codes;
begin
  select * into r from public.promo_codes
   where upper(btrim(code)) = upper(btrim(coalesce(p_code, '')));
  if not found then return 'invalid'; end if;
  if not r.active then return 'inactive'; end if;
  if r.starts_at is not null and now() < r.starts_at then return 'not_started'; end if;
  if r.ends_at   is not null and now() > r.ends_at   then return 'expired'; end if;
  if r.max_uses  is not null and r.used_count >= r.max_uses then return 'exhausted'; end if;
  return 'ok';
end $$;

revoke all on function public._promo_reason(text) from public, anon, authenticated;

-- 1) "Apply" button: checks the code and returns the discount. Does NOT use up the code.
create or replace function public.validate_promo(p_code text, p_package_price numeric)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r public.promo_codes; v_reason text; v_disc numeric;
begin
  if p_package_price is null or p_package_price < 0 or p_package_price > 1000000 then
    return jsonb_build_object('valid', false, 'reason', 'invalid');
  end if;
  v_reason := public._promo_reason(p_code);
  if v_reason <> 'ok' then
    return jsonb_build_object('valid', false, 'reason', v_reason);
  end if;
  select * into r from public.promo_codes where upper(btrim(code)) = upper(btrim(p_code));
  -- percent of the package price, never above the code's cap, never above 1000 EGP, whole pounds
  v_disc := floor(least(p_package_price * r.percent / 100.0, r.max_discount, 1000));
  return jsonb_build_object('valid', true, 'code', r.code, 'percent', r.percent,
                            'discount', v_disc, 'final_package_price', p_package_price - v_disc);
end $$;

-- 2) Saves the booking. The promo code is used up here, in the same transaction:
--    if anything fails, the booking is not saved and the code is not used.
create or replace function public.create_booking(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_pkg   numeric := (p->>'package_price')::numeric;
  v_add   numeric := coalesce(nullif(p->>'addons_total','')::numeric, 0);
  v_trn   numeric := coalesce(nullif(p->>'transport','')::numeric, 0);
  v_dep   numeric := nullif(p->>'deposit','')::numeric;
  v_date  date    := nullif(p->>'event_date','')::date;
  v_code  text    := upper(btrim(coalesce(p->>'promo_code','')));
  v_phone text    := left(btrim(coalesce(p->>'phone','')), 30);
  v_promo public.promo_codes;
  v_disc  numeric := 0;
  v_total numeric;
  v_id    uuid;
begin
  if length(btrim(coalesce(p->>'hp',''))) > 0 then raise exception 'invalid_fields'; end if;  -- bot trap
  if v_pkg is null or v_pkg < 0 or v_pkg > 1000000
     or v_add < 0 or v_add > 1000000 or v_trn < 0 or v_trn > 100000 then
    raise exception 'invalid_amounts';
  end if;
  if length(btrim(coalesce(p->>'groom',''))) = 0 or length(btrim(coalesce(p->>'bride',''))) = 0
     or length(v_phone) < 7 then
    raise exception 'invalid_fields';
  end if;
  if v_date is not null and v_date < current_date - 1 then raise exception 'invalid_date'; end if;
  if v_date is not null and exists (select 1 from public.blocked_dates where day = v_date) then
    raise exception 'date_blocked';
  end if;
  if (select count(*) from public.bookings
       where phone = v_phone and created_at > now() - interval '10 minutes') >= 5 then
    raise exception 'too_many_requests';
  end if;

  if v_code <> '' then
    -- ONE atomic statement: it checks every rule and counts the use together.
    -- Two customers racing for the last use: the second one finds 0 rows and is refused.
    update public.promo_codes
       set used_count = used_count + 1
     where upper(btrim(code)) = v_code
       and active
       and (starts_at is null or starts_at <= now())
       and (ends_at   is null or ends_at   >= now())
       and (max_uses  is null or used_count < max_uses)
    returning * into v_promo;
    if not found then
      raise exception 'promo:%', public._promo_reason(v_code);
    end if;
    v_disc := floor(least(v_pkg * v_promo.percent / 100.0, v_promo.max_discount, 1000));
  end if;

  v_total := v_pkg - v_disc + v_add + v_trn;

  insert into public.bookings
    (groom, bride, phone, governorate, venue, event_date, shoot_type, package_name,
     package_price, addons, addons_total, transport, promo_id, promo_code, discount,
     total, deposit, notes, lang)
  values
    (left(btrim(coalesce(p->>'groom','')),120), left(btrim(coalesce(p->>'bride','')),120), v_phone,
     left(coalesce(p->>'governorate',''),60), left(coalesce(p->>'venue',''),200), v_date,
     left(coalesce(p->>'shoot_type',''),40), left(coalesce(p->>'package_name',''),200),
     v_pkg, left(coalesce(p->>'addons',''),500), v_add, v_trn, v_promo.id, v_promo.code, v_disc,
     v_total, case when v_dep is null then null else least(greatest(v_dep,0), v_total) end,
     left(coalesce(p->>'notes',''),1000), left(coalesce(p->>'lang',''),5))
  returning id into v_id;

  return jsonb_build_object('ok', true, 'id', v_id, 'discount', v_disc, 'total', v_total,
                            'promo_code', v_promo.code);
end $$;

-- 3) Admin only: confirm / cancel a booking. Cancelling gives the promo use back.
create or replace function public.set_booking_status(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare b public.bookings;
begin
  if not public.is_admin() then raise exception 'not_allowed'; end if;
  if p_status not in ('new','confirmed','cancelled') then raise exception 'invalid_status'; end if;
  select * into b from public.bookings where id = p_id for update;
  if not found then raise exception 'not_found'; end if;
  if b.status = 'cancelled' then raise exception 'already_cancelled'; end if;
  update public.bookings set status = p_status where id = p_id;
  if p_status = 'cancelled' and b.promo_id is not null then
    update public.promo_codes set used_count = greatest(used_count - 1, 0) where id = b.promo_id;
  end if;
end $$;


-- 4) Public: the list of blocked days from yesterday on (just dates, no reasons). Used by the booking calendar.
create or replace function public.get_blocked_dates() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(to_char(day, 'YYYY-MM-DD') order by day), '[]'::jsonb)
  from public.blocked_dates where day >= current_date - 1
$$;

-- 5) Admin only: block (p_blocked = true) or open (false) every day from p_from to p_to
create or replace function public.set_blocked(p_from date, p_to date, p_blocked boolean, p_reason text default null)
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not public.is_admin() then raise exception 'not_allowed'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then
    raise exception 'invalid_range';
  end if;
  if p_blocked then
    insert into public.blocked_dates (day, reason)
    select p_from + g, nullif(left(btrim(coalesce(p_reason, '')), 120), '')
    from generate_series(0, p_to - p_from) as g
    on conflict (day) do update set reason = excluded.reason;
  else
    delete from public.blocked_dates where day between p_from and p_to;
  end if;
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function public.validate_promo(text, numeric)    from public, anon, authenticated;
revoke all on function public.create_booking(jsonb)            from public, anon, authenticated;
revoke all on function public.set_booking_status(uuid, text)   from public, anon;
grant execute on function public.validate_promo(text, numeric)  to anon, authenticated;
grant execute on function public.create_booking(jsonb)          to anon, authenticated;
grant execute on function public.set_booking_status(uuid, text) to authenticated;
revoke all on function public.get_blocked_dates()                          from public, anon, authenticated;
revoke all on function public.set_blocked(date, date, boolean, text)       from public, anon, authenticated;
grant execute on function public.get_blocked_dates()                       to anon, authenticated;
grant execute on function public.set_blocked(date, date, boolean, text)    to authenticated;
