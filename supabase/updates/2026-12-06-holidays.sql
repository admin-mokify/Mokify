-- Holidays ("Šventės"): admins make a holiday in sventes.html, and while it
-- runs the site gets:
--   * an accessory on the menu logo (e.g. a Christmas hat),
--   * optionally a countdown (e.g. "Nemokamas laikotarpis baigiasi po…"),
--     which visitors can hide for 12 hours,
--   * optionally pops ("popai"): after a page is opened, a small holiday icon
--     sometimes appears at the side of the screen; clicking it gives 1 point.
--     The chance (default 10%) and a daily limit per student (default 5) are
--     set per holiday. The roll happens here in the database, so it can't be
--     forced from the browser. Students can switch pops off in Nustatymai
--     (profiles.pops_enabled, on by default).
--
-- A holiday runs from starts_on to ends_on (Lithuanian dates, both included)
-- while it is switched on. If several run at once, the one that started last
-- wins.
--
-- Run once in the Supabase SQL Editor (running it again is harmless).

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table if not exists public.holidays (
  id                 uuid primary key default gen_random_uuid(),
  name               text not null check (char_length(name) between 1 and 60),
  starts_on          date not null,
  ends_on            date not null,
  enabled            boolean not null default true,
  accessory          text check (accessory in ('santa_hat', 'antlers', 'snow', 'party_hat', 'witch_hat',
                                               'bunny_ears', 'hearts', 'flag_lt', 'grad_cap', 'sunglasses')),
  countdown_text     text check (char_length(countdown_text) between 1 and 120),
  countdown_ends_at  timestamptz,
  pop_icon           text check (pop_icon in ('santa_hat', 'gift', 'snowflake', 'tree', 'ornament', 'pumpkin',
                                              'ghost', 'egg', 'heart', 'flag_lt', 'star', 'candy')),
  pop_chance         smallint not null default 10 check (pop_chance between 1 and 100),
  pop_daily_limit    smallint not null default 5 check (pop_daily_limit between 1 and 50),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  check (ends_on >= starts_on),
  check ((countdown_text is null) = (countdown_ends_at is null))
);

alter table public.holidays enable row level security;
revoke all on public.holidays from anon, authenticated;

-- Every pop shown to a student, and whether they clicked it.
create table if not exists public.pops (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles (id) on delete cascade,
  holiday_id  uuid references public.holidays (id) on delete set null,
  icon        text not null,
  created_at  timestamptz not null default now(),
  claimed_at  timestamptz
);

create index if not exists pops_user_time on public.pops (user_id, created_at desc);

alter table public.pops enable row level security;
revoke all on public.pops from anon, authenticated;

-- Pops on or off, per student. On by default.
alter table public.profiles add column if not exists pops_enabled boolean not null default true;

-- A clicked pop is 1 point, with reason 'pop'.
alter table public.points drop constraint if exists points_reason_check;
alter table public.points add constraint points_reason_check
  check (reason in ('lesson_teacher', 'lesson_student', 'admin', 'pop'));

alter table public.admin_log drop constraint if exists admin_log_action_check;
alter table public.admin_log add constraint admin_log_action_check check (
  action in ('update_user', 'delete_user', 'update_school', 'extend_school', 'delete_school', 'delete_codes',
             'adjust_points', 'save_title', 'delete_title', 'give_title', 'remove_title',
             'save_holiday', 'delete_holiday')
);

-- ---------------------------------------------------------------------------
-- Helpers (not callable through the website's key)
-- ---------------------------------------------------------------------------

-- The holiday running today, if any.
create or replace function public.holiday_current()
returns public.holidays
language sql
stable
security definer
set search_path = ''
as $$
  select h.* from public.holidays h
   where h.enabled and public.today_lt() between h.starts_on and h.ends_on
   order by h.starts_on desc, h.updated_at desc
   limit 1;
$$;

revoke all on function public.holiday_current() from public, anon, authenticated;

-- How many pops the student clicked today (Lithuanian day).
create or replace function public.pops_today(p_user uuid)
returns int
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::int from public.pops p
   where p.user_id = p_user and p.claimed_at is not null
     and (p.claimed_at at time zone 'Europe/Vilnius')::date = public.today_lt();
$$;

revoke all on function public.pops_today(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- For every page (also visitors who aren't logged in)
-- ---------------------------------------------------------------------------

-- { ok, holiday: null | { id, name, accessory, countdown: null | { text, ends_at }, pops } }
-- The pops' chance and limit are not shown.
create or replace function public.holiday_now()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  h public.holidays := public.holiday_current();
begin
  if h.id is null then
    return jsonb_build_object('ok', true, 'holiday', null);
  end if;
  return jsonb_build_object('ok', true, 'holiday', jsonb_build_object(
    'id', h.id,
    'name', h.name,
    'accessory', h.accessory,
    'countdown', case when h.countdown_ends_at > now()
                      then jsonb_build_object('text', h.countdown_text, 'ends_at', h.countdown_ends_at) end,
    'pops', h.pop_icon is not null
  ));
end;
$$;

revoke all on function public.holiday_now() from public, anon, authenticated;
grant execute on function public.holiday_now() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Pops (logged-in students)
-- ---------------------------------------------------------------------------

-- Called once when a page opens. Rolls the holiday's chance; on success
-- { ok, pop: { id, icon } }, otherwise { ok, pop: null }. Nothing when pops
-- are off for the student, the holiday has none, or today's limit is used up.
-- An unclicked pop from the last 30 minutes is shown again instead of a new
-- one, so at most one waits at a time.
create or replace function public.pop_roll()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me  uuid := auth.uid();
  h     public.holidays := public.holiday_current();
  v_pop public.pops;
begin
  if v_me is null then
    return jsonb_build_object('ok', false, 'error', 'signed_out');
  end if;
  if h.id is null or h.pop_icon is null
     or not coalesce((select p.pops_enabled from public.profiles p where p.id = v_me), false)
     or public.pops_today(v_me) >= h.pop_daily_limit
     or random() * 100 >= h.pop_chance then
    return jsonb_build_object('ok', true, 'pop', null);
  end if;

  select * into v_pop from public.pops p
   where p.user_id = v_me and p.claimed_at is null and p.holiday_id = h.id
     and p.created_at > now() - interval '30 minutes'
   order by p.created_at desc limit 1;
  if v_pop.id is null then
    insert into public.pops (user_id, holiday_id, icon) values (v_me, h.id, h.pop_icon)
    returning * into v_pop;
  end if;
  return jsonb_build_object('ok', true, 'pop', jsonb_build_object('id', v_pop.id, 'icon', h.pop_icon));
end;
$$;

revoke all on function public.pop_roll() from public, anon, authenticated;
grant execute on function public.pop_roll() to authenticated;

-- The student clicked a pop: 1 point. { ok, total } or { ok: false, error }
-- with 'gone' (not theirs, already clicked, older than 30 minutes or the
-- holiday is over) or 'limit' (today's limit reached).
create or replace function public.pop_claim(p_pop uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me   uuid := auth.uid();
  h      public.holidays := public.holiday_current();
  v_id   uuid;
begin
  if v_me is null then
    return jsonb_build_object('ok', false, 'error', 'signed_out');
  end if;
  -- One claim at a time per student, so the daily limit can't be raced.
  perform 1 from public.profiles p where p.id = v_me for update;
  if h.id is null or h.pop_icon is null then
    return jsonb_build_object('ok', false, 'error', 'gone');
  end if;
  if public.pops_today(v_me) >= h.pop_daily_limit then
    return jsonb_build_object('ok', false, 'error', 'limit');
  end if;

  update public.pops p set claimed_at = now()
   where p.id = p_pop and p.user_id = v_me and p.claimed_at is null and p.holiday_id = h.id
     and p.created_at > now() - interval '30 minutes'
  returning p.id into v_id;
  if v_id is null then
    return jsonb_build_object('ok', false, 'error', 'gone');
  end if;

  insert into public.points (user_id, reason, amount) values (v_me, 'pop', 1);
  return jsonb_build_object('ok', true,
    'total', (select coalesce(sum(x.amount), 0) from public.points x where x.user_id = v_me));
end;
$$;

revoke all on function public.pop_claim(uuid) from public, anon, authenticated;
grant execute on function public.pop_claim(uuid) to authenticated;

-- The "Popai" switch in Nustatymai. { ok, enabled }
create or replace function public.my_pops_enabled()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case when auth.uid() is null then jsonb_build_object('ok', false, 'error', 'forbidden')
         else coalesce((select jsonb_build_object('ok', true, 'enabled', p.pops_enabled)
                          from public.profiles p where p.id = auth.uid()),
                       jsonb_build_object('ok', false, 'error', 'not_found')) end;
$$;

revoke all on function public.my_pops_enabled() from public, anon, authenticated;
grant execute on function public.my_pops_enabled() to authenticated;

create or replace function public.set_pops_enabled(p_enabled boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;
  update public.profiles set pops_enabled = coalesce(p_enabled, true) where id = auth.uid();
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  return jsonb_build_object('ok', true, 'enabled', coalesce(p_enabled, true));
end;
$$;

revoke all on function public.set_pops_enabled(boolean) from public, anon, authenticated;
grant execute on function public.set_pops_enabled(boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- The holidays tool (admins)
-- ---------------------------------------------------------------------------

-- { ok, today, current, holidays: [ ...every field..., popped, clicked ] }
create or replace function public.admin_holidays()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not exists (select 1 from public.admins where user_id = auth.uid()) then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;
  return jsonb_build_object(
    'ok', true,
    'today', public.today_lt(),
    'current', (public.holiday_current()).id,
    'holidays', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'id', h.id, 'name', h.name, 'starts_on', h.starts_on, 'ends_on', h.ends_on,
               'enabled', h.enabled, 'accessory', h.accessory,
               'countdown_text', h.countdown_text, 'countdown_ends_at', h.countdown_ends_at,
               'pop_icon', h.pop_icon, 'pop_chance', h.pop_chance, 'pop_daily_limit', h.pop_daily_limit,
               'popped', (select count(*) from public.pops p where p.holiday_id = h.id),
               'clicked', (select count(*) from public.pops p where p.holiday_id = h.id and p.claimed_at is not null)
             ) order by h.starts_on desc, h.created_at desc), '[]'::jsonb)
        from public.holidays h
    )
  );
end;
$$;

revoke all on function public.admin_holidays() from public, anon, authenticated;
grant execute on function public.admin_holidays() to authenticated;

-- Creates (no "id") or changes a holiday. p is
-- { id?, name, starts_on, ends_on, enabled, accessory, countdown_text,
--   countdown_ends_at, pop_icon, pop_chance, pop_daily_limit }.
-- { ok, id } or { ok: false, error: 'bad_name' | 'bad_dates' | 'bad_countdown'
-- | 'bad_pops' | 'bad_choice' | 'not_found' }
create or replace function public.admin_holiday_save(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me        uuid := auth.uid();
  v_id        uuid;
  v_name      text := btrim(regexp_replace(coalesce(p->>'name', ''), '\s+', ' ', 'g'));
  v_starts    date;
  v_ends      date;
  v_text      text := nullif(btrim(regexp_replace(coalesce(p->>'countdown_text', ''), '\s+', ' ', 'g')), '');
  v_until     timestamptz;
  v_accessory text := nullif(p->>'accessory', '');
  v_icon      text := nullif(p->>'pop_icon', '');
  v_chance    int;
  v_limit     int;
begin
  if v_me is null or not exists (select 1 from public.admins where user_id = v_me) then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;
  if char_length(v_name) not between 1 and 60 then
    return jsonb_build_object('ok', false, 'error', 'bad_name');
  end if;
  begin
    v_starts := (p->>'starts_on')::date;
    v_ends   := (p->>'ends_on')::date;
    v_until  := nullif(p->>'countdown_ends_at', '')::timestamptz;
    v_chance := coalesce((p->>'pop_chance')::int, 10);
    v_limit  := coalesce((p->>'pop_daily_limit')::int, 5);
    v_id     := nullif(p->>'id', '')::uuid;
  exception when others then
    return jsonb_build_object('ok', false, 'error', 'bad_request');
  end;
  if v_starts is null or v_ends is null or v_ends < v_starts or v_ends > v_starts + 366 then
    return jsonb_build_object('ok', false, 'error', 'bad_dates');
  end if;
  if (v_text is null) <> (v_until is null) or char_length(v_text) > 120 then
    return jsonb_build_object('ok', false, 'error', 'bad_countdown');
  end if;
  if v_chance not between 1 and 100 or v_limit not between 1 and 50 then
    return jsonb_build_object('ok', false, 'error', 'bad_pops');
  end if;
  if v_accessory is not null and v_accessory not in ('santa_hat', 'antlers', 'snow', 'party_hat', 'witch_hat',
                                                     'bunny_ears', 'hearts', 'flag_lt', 'grad_cap', 'sunglasses')
     or v_icon is not null and v_icon not in ('santa_hat', 'gift', 'snowflake', 'tree', 'ornament', 'pumpkin',
                                              'ghost', 'egg', 'heart', 'flag_lt', 'star', 'candy') then
    return jsonb_build_object('ok', false, 'error', 'bad_choice');
  end if;

  if v_id is null then
    insert into public.holidays (name, starts_on, ends_on, enabled, accessory, countdown_text, countdown_ends_at,
                                 pop_icon, pop_chance, pop_daily_limit)
    values (v_name, v_starts, v_ends, coalesce((p->>'enabled')::boolean, true), v_accessory, v_text, v_until,
            v_icon, v_chance, v_limit)
    returning id into v_id;
  else
    update public.holidays h
       set name = v_name, starts_on = v_starts, ends_on = v_ends,
           enabled = coalesce((p->>'enabled')::boolean, true), accessory = v_accessory,
           countdown_text = v_text, countdown_ends_at = v_until,
           pop_icon = v_icon, pop_chance = v_chance, pop_daily_limit = v_limit, updated_at = now()
     where h.id = v_id;
    if not found then
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
  end if;

  insert into public.admin_log (admin_id, action, target_id, target_username, details)
  values (v_me, 'save_holiday', v_id, v_name, p - 'id');
  return jsonb_build_object('ok', true, 'id', v_id);
end;
$$;

revoke all on function public.admin_holiday_save(jsonb) from public, anon, authenticated;
grant execute on function public.admin_holiday_save(jsonb) to authenticated;

-- Deletes a holiday. Points already given for its pops stay. { ok }
create or replace function public.admin_holiday_delete(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me    uuid := auth.uid();
  v_name  text;
begin
  if v_me is null or not exists (select 1 from public.admins where user_id = v_me) then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;
  delete from public.holidays h where h.id = p_id returning h.name into v_name;
  if v_name is null then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  insert into public.admin_log (admin_id, action, target_id, target_username)
  values (v_me, 'delete_holiday', p_id, v_name);
  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.admin_holiday_delete(uuid) from public, anon, authenticated;
grant execute on function public.admin_holiday_delete(uuid) to authenticated;
