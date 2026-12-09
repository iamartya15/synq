-- ============================================================================
-- SynQ Part 14 — Official rooms, AI room bots, abuse filter with 1-time
-- warning + auto-mute, creator/admin room delete, gender-locked verified
-- rooms (SynQ Male / Female / Other).
--
-- Design notes:
--  * profiles.gender is set ONCE by the user; the guard trigger silently
--    keeps the old value on any later client UPDATE (admin / service_role /
--    postgres may reset it). is_bot, ghost_warning_count and ghost_muted are
--    likewise client-proof.
--  * Ghost message sending moves to the send_ghost_message() RPC (security
--    definer). The direct INSERT policy on ghost_messages is dropped, so the
--    profanity filter, mute and room-access checks cannot be bypassed from a
--    client. Bots insert through the service role (RLS bypass) from
--    /api/room-bot; the admin panel keeps its own gated RPCs.
--  * Bots are real auth.users rows (profiles.id FKs to auth.users) flagged
--    profiles.is_bot = true. They never sign in.
-- ============================================================================

-- ---- 14.1 profile columns ---------------------------------------------------
alter table public.profiles
  add column if not exists gender text
    check (gender is null or gender in ('male', 'female', 'other')),
  add column if not exists is_bot boolean not null default false,
  add column if not exists ghost_warning_count integer not null default 0,
  add column if not exists ghost_muted boolean not null default false;

-- ---- 14.2 room columns ------------------------------------------------------
alter table public.ghost_rooms
  add column if not exists description text not null default '',
  add column if not exists is_official boolean not null default false,
  add column if not exists requires_verified_email boolean not null default false,
  add column if not exists gender_lock text
    check (gender_lock is null or gender_lock in ('male', 'female', 'other'));

-- ---- 14.3 guard trigger: gender lock + bot/moderation fields ----------------
create or replace function public.guard_profile_is_guest()
returns trigger
language plpgsql
as $$
begin
  if current_user not in ('postgres', 'service_role', 'supabase_admin') then
    if new.is_guest is distinct from old.is_guest then
      new.is_guest := old.is_guest;
    end if;
    if new.is_banned is distinct from old.is_banned then
      new.is_banned := old.is_banned;
    end if;
    -- Gender locks once set: a normal client can never change it afterwards.
    if old.gender is not null and new.gender is distinct from old.gender then
      new.gender := old.gender;
    end if;
    if new.is_bot is distinct from old.is_bot then
      new.is_bot := old.is_bot;
    end if;
    if new.ghost_warning_count is distinct from old.ghost_warning_count then
      new.ghost_warning_count := old.ghost_warning_count;
    end if;
    if new.ghost_muted is distinct from old.ghost_muted then
      new.ghost_muted := old.ghost_muted;
    end if;
  end if;
  return new;
end;
$$;

-- ---- 14.4 helpers -------------------------------------------------------------
create or replace function public.i_am_ghost_muted()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and ghost_muted
  );
$$;

-- True when the caller has a non-guest account with a confirmed email
-- (Google sign-ins are confirmed by the provider).
create or replace function public.ghost_caller_verified()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1
      from public.profiles p
      join auth.users u on u.id = p.id
     where p.id = auth.uid()
       and p.is_guest = false
       and u.email_confirmed_at is not null
  );
$$;

-- Room access: verified-email gate + gender lock. Admin bypasses both.
create or replace function public.ghost_room_access_ok(p_room uuid)
returns boolean
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_room public.ghost_rooms%rowtype;
  v_gender text;
begin
  if public.is_admin() then return true; end if;
  select * into v_room from public.ghost_rooms where id = p_room;
  if not found then return false; end if;
  if v_room.requires_verified_email and not public.ghost_caller_verified() then
    return false;
  end if;
  if v_room.gender_lock is not null then
    select gender into v_gender from public.profiles where id = auth.uid();
    if v_gender is distinct from v_room.gender_lock then return false; end if;
  end if;
  return true;
end;
$$;

-- ---- 14.5 moderation log ------------------------------------------------------
create table if not exists public.ghost_moderation_logs (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid references public.profiles (id) on delete cascade,
  room_id     uuid references public.ghost_rooms (id) on delete set null,
  action      text not null check (action in ('warned', 'muted')),
  body_sample text,
  created_at  timestamptz not null default now()
);
alter table public.ghost_moderation_logs enable row level security;
drop policy if exists "admins read moderation logs" on public.ghost_moderation_logs;
create policy "admins read moderation logs"
  on public.ghost_moderation_logs for select
  to authenticated
  using (public.is_admin());
grant select on public.ghost_moderation_logs to authenticated;

create or replace function public.admin_list_moderation_logs()
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(row_to_json(t) order by t.created_at desc)
      from (
        select l.id, l.user_id, p.display_name, p.username, l.room_id,
               r.name as room_name, l.action, l.body_sample, l.created_at
          from public.ghost_moderation_logs l
          left join public.profiles p on p.id = l.user_id
          left join public.ghost_rooms r on r.id = l.room_id
         order by l.created_at desc
         limit 200
      ) t
  ), '[]'::jsonb);
end;
$$;

-- ---- 14.6 profanity check -----------------------------------------------------
-- Common English + Hindi (Roman and Devanagari) abuse. Latin words match on
-- non-alphanumeric boundaries after leetspeak normalisation, so innocent
-- words that merely contain a flagged substring are not caught.
create or replace function public.ghost_text_profane(p_body text)
returns boolean
language plpgsql
immutable
set search_path = public
as $$
declare
  v text;
  w text;
  v_words text[] := array[
    'fuck','fucking','fucker','motherfucker','bitch','bitches','bastard',
    'asshole','dickhead','pussy','whore','slut','nigger','nigga','faggot',
    'cunt','madarchod','bhenchod','behanchod','behnchod','bhosdike','bhosdi',
    'chutiya','chutiye','chutya','gaandu','gandu','randi','haramkhor',
    'lund','choot','jhatu'
  ];
  v_script text[] := array[
    'मादरचोद','बहनचोद','भोसड़ी','भोसडीके','चूतिया','गांडू','रंडी','हरामखोर','लौड़ा','चूत'
  ];
begin
  if p_body is null then return false; end if;
  v := lower(p_body);
  v := translate(v, '013457@$', 'oieastas');
  foreach w in array v_words loop
    if v ~ ('(^|[^a-z0-9])' || w || '([^a-z0-9]|$)') then return true; end if;
  end loop;
  foreach w in array v_script loop
    if position(w in p_body) > 0 then return true; end if;
  end loop;
  return false;
end;
$$;

-- ---- 14.7 send_ghost_message: the only client send path -----------------------
drop policy if exists "room members can send ghost messages as themselves"
  on public.ghost_messages;

create or replace function public.send_ghost_message(
  p_id uuid, p_room_id uuid, p_body text, p_sender_name text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me uuid := auth.uid();
  v_row public.ghost_messages%rowtype;
  v_warnings int;
begin
  if v_me is null then raise exception 'not signed in'; end if;
  if public.i_am_banned() then raise exception 'account banned'; end if;
  if not public.is_ghost_member(p_room_id) then
    raise exception 'not a room member';
  end if;
  if not public.ghost_room_access_ok(p_room_id) then
    raise exception 'room access restricted' using errcode = '42501';
  end if;
  if public.i_am_ghost_muted() then
    return jsonb_build_object('status', 'muted');
  end if;
  -- Attachment markers (img| / file|) skip the text filter.
  if p_body not like 'img|%' and p_body not like 'file|%'
     and public.ghost_text_profane(p_body) then
    update public.profiles
       set ghost_warning_count = ghost_warning_count + 1
     where id = v_me
     returning ghost_warning_count into v_warnings;
    if v_warnings >= 2 then
      update public.profiles set ghost_muted = true where id = v_me;
      insert into public.ghost_moderation_logs (user_id, room_id, action, body_sample)
      values (v_me, p_room_id, 'muted', left(p_body, 140));
      return jsonb_build_object('status', 'muted_now', 'warnings', v_warnings);
    end if;
    insert into public.ghost_moderation_logs (user_id, room_id, action, body_sample)
    values (v_me, p_room_id, 'warned', left(p_body, 140));
    return jsonb_build_object('status', 'warned', 'warnings', v_warnings);
  end if;
  insert into public.ghost_messages (id, room_id, sender_id, sender_name, body)
  values (coalesce(p_id, gen_random_uuid()), p_room_id, v_me,
          left(coalesce(nullif(p_sender_name, ''), 'Ghost'), 32),
          left(p_body, 2000))
  returning * into v_row;
  return jsonb_build_object('status', 'sent', 'message', to_jsonb(v_row));
end;
$$;
grant execute on function public.send_ghost_message(uuid, uuid, text, text)
  to authenticated;

-- ---- 14.8 join_ghost_room: verified + gender gates ----------------------------
create or replace function public.join_ghost_room(
  p_code       text,
  p_password   text,
  p_ghost_name text,
  p_ghost_emoji text
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_room public.ghost_rooms%rowtype;
  v_gender text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if public.i_am_banned() then raise exception 'account banned'; end if;

  select * into v_room
    from public.ghost_rooms
   where code = lower(p_code)
     and (expires_at is null or expires_at > now());

  if not found then raise exception 'room not found'; end if;

  if v_room.is_private then
    if p_password is null
       or v_room.password_hash is null
       or v_room.password_hash <> crypt(p_password, v_room.password_hash) then
      raise exception 'room not found';
    end if;
  end if;

  if not public.is_admin() then
    if v_room.requires_verified_email
       and not public.ghost_caller_verified() then
      raise exception 'Sign in with Google or a verified Email to join this room'
        using errcode = '42501';
    end if;
    if v_room.gender_lock is not null then
      select gender into v_gender from public.profiles where id = auth.uid();
      if v_gender is distinct from v_room.gender_lock then
        raise exception 'Access restricted to verified % accounts',
          case v_room.gender_lock
            when 'male' then 'Male' when 'female' then 'Female' else 'Other'
          end
          using errcode = '42501';
      end if;
    end if;
  end if;

  insert into public.ghost_members (room_id, user_id, ghost_name, ghost_emoji)
  values (v_room.id, auth.uid(), p_ghost_name, coalesce(nullif(p_ghost_emoji, ''), '👻'))
  on conflict (room_id, user_id)
  do update set ghost_name = excluded.ghost_name,
                ghost_emoji = excluded.ghost_emoji;

  return v_room.id;
end;
$$;

-- ---- 14.9 delete_own_ghost_room (creator or admin) ------------------------------
create or replace function public.delete_own_ghost_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.ghost_rooms%rowtype;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select * into v_room from public.ghost_rooms where id = p_room_id;
  if not found then raise exception 'room not found'; end if;
  if v_room.host_id is distinct from auth.uid() and not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  delete from public.ghost_rooms where id = p_room_id;
  if public.is_admin() and v_room.host_id is distinct from auth.uid() then
    perform public.admin_log('delete_ghost_room', 'ghost_room', p_room_id,
      jsonb_build_object('name', v_room.name, 'via', 'in_chat'));
  end if;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.delete_own_ghost_room(uuid) to authenticated;

-- ---- 14.10 official rooms (idempotent seed) -------------------------------------
insert into public.ghost_rooms
  (code, name, emoji, is_private, password_hash, host_id, expires_at,
   description, is_official, requires_verified_email, gender_lock)
values
  ('synq-lounge-01', 'SynQ Lounge', '💬', false, null, null, null,
   'Chill conversations, quick intros & random talks', true, false, null),
  ('tech-chai-02', 'SynQ Tech & Chai', '☕', false, null, null, null,
   'Late night ideas, AI, coding & life', true, false, null),
  ('synq-male-03', 'SynQ Male', '🧑', false, null, null, null,
   'Verified male accounts only', true, true, 'male'),
  ('synq-female-04', 'SynQ Female', '👩', false, null, null, null,
   'Verified female accounts only', true, true, 'female'),
  ('synq-other-05', 'SynQ Other', '🌈', false, null, null, null,
   'Verified accounts only — everyone beyond the binary', true, true, 'other')
on conflict (code) do update
  set name = excluded.name, emoji = excluded.emoji,
      description = excluded.description, is_official = true,
      is_private = false, expires_at = null,
      requires_verified_email = excluded.requires_verified_email,
      gender_lock = excluded.gender_lock;

-- ---- 14.11 bot accounts (idempotent seed) ---------------------------------------
-- Fixed UUIDs so reseeding never duplicates a bot.
insert into auth.users
  (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
   raw_app_meta_data, raw_user_meta_data, created_at, updated_at, is_anonymous)
values
  ('b0700001-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'aarav@bots.synq.local',
   extensions.crypt('bot-no-login-1', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Aarav","username":"aarav_synq"}'::jsonb, now(), now(), false),
  ('b0700002-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'meera@bots.synq.local',
   extensions.crypt('bot-no-login-2', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Meera","username":"meera_synq"}'::jsonb, now(), now(), false),
  ('b0700003-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'kabir@bots.synq.local',
   extensions.crypt('bot-no-login-3', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Kabir","username":"kabir_synq"}'::jsonb, now(), now(), false),
  ('b0700004-0000-4000-8000-000000000004', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'zoya@bots.synq.local',
   extensions.crypt('bot-no-login-4', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Zoya","username":"zoya_synq"}'::jsonb, now(), now(), false),
  ('b0700005-0000-4000-8000-000000000005', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'rohan@bots.synq.local',
   extensions.crypt('bot-no-login-5', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Rohan","username":"rohan_synq"}'::jsonb, now(), now(), false),
  ('b0700006-0000-4000-8000-000000000006', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'dev@bots.synq.local',
   extensions.crypt('bot-no-login-6', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Dev","username":"dev_synq"}'::jsonb, now(), now(), false),
  ('b0700007-0000-4000-8000-000000000007', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'ananya@bots.synq.local',
   extensions.crypt('bot-no-login-7', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Ananya","username":"ananya_synq"}'::jsonb, now(), now(), false),
  ('b0700008-0000-4000-8000-000000000008', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'riya@bots.synq.local',
   extensions.crypt('bot-no-login-8', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Riya","username":"riya_synq"}'::jsonb, now(), now(), false),
  ('b0700009-0000-4000-8000-000000000009', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'alex@bots.synq.local',
   extensions.crypt('bot-no-login-9', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Alex","username":"alex_synq"}'::jsonb, now(), now(), false),
  ('b0700010-0000-4000-8000-000000000010', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'sam@bots.synq.local',
   extensions.crypt('bot-no-login-10', extensions.gen_salt('bf')), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Sam","username":"sam_synq"}'::jsonb, now(), now(), false)
on conflict (id) do nothing;

-- Flag the bot profiles (postgres role: the guard trigger lets this through).
update public.profiles set is_bot = true, is_guest = false,
  gender = case username
    when 'rohan_synq' then 'male' when 'dev_synq' then 'male'
    when 'ananya_synq' then 'female' when 'riya_synq' then 'female'
    when 'alex_synq' then 'other' when 'sam_synq' then 'other'
    else gender end
 where id in (
   'b0700001-0000-4000-8000-000000000001','b0700002-0000-4000-8000-000000000002',
   'b0700003-0000-4000-8000-000000000003','b0700004-0000-4000-8000-000000000004',
   'b0700005-0000-4000-8000-000000000005','b0700006-0000-4000-8000-000000000006',
   'b0700007-0000-4000-8000-000000000007','b0700008-0000-4000-8000-000000000008',
   'b0700009-0000-4000-8000-000000000009','b0700010-0000-4000-8000-000000000010'
 );

-- Bot memberships in their rooms.
insert into public.ghost_members (room_id, user_id, ghost_name, ghost_emoji)
select r.id, b.uid, b.gname, b.emoji
  from (values
    ('synq-lounge-01', 'b0700001-0000-4000-8000-000000000001'::uuid, 'Aarav', '😎'),
    ('synq-lounge-01', 'b0700002-0000-4000-8000-000000000002'::uuid, 'Meera', '🌸'),
    ('tech-chai-02',    'b0700003-0000-4000-8000-000000000003'::uuid, 'Kabir', '🚀'),
    ('tech-chai-02',    'b0700004-0000-4000-8000-000000000004'::uuid, 'Zoya', '🌙'),
    ('synq-male-03',    'b0700005-0000-4000-8000-000000000005'::uuid, 'Rohan', '🏏'),
    ('synq-male-03',    'b0700006-0000-4000-8000-000000000006'::uuid, 'Dev', '🎧'),
    ('synq-female-04',  'b0700007-0000-4000-8000-000000000007'::uuid, 'Ananya', '✨'),
    ('synq-female-04',  'b0700008-0000-4000-8000-000000000008'::uuid, 'Riya', '🎨'),
    ('synq-other-05',   'b0700009-0000-4000-8000-000000000009'::uuid, 'Alex', '🌈'),
    ('synq-other-05',   'b0700010-0000-4000-8000-000000000010'::uuid, 'Sam', '🎲')
  ) as b(code, uid, gname, emoji)
  join public.ghost_rooms r on r.code = b.code
on conflict (room_id, user_id) do nothing;
