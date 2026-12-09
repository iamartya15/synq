-- ============================================================================
-- Part 11 — SynQ Admin Panel: server-side admin security + admin RPCs.
--
-- The ONLY admin is the verified owner account amartyakushwaha30@gmail.com.
-- Every admin RPC re-checks public.is_admin() server-side and raises
-- SQLSTATE 42501 ('Forbidden') for anyone else, so the admin page is only a
-- viewer: no client-side check is ever trusted, and no service_role key is
-- used anywhere. Banned accounts (profiles.is_banned) are blocked at the
-- database level from sending messages, opening DMs and creating/joining
-- Ghost Rooms.
-- Idempotent: safe to re-run.
-- ============================================================================

-- ---- 11.1 new columns -------------------------------------------------------
alter table public.profiles
  add column if not exists is_banned boolean not null default false;

alter table public.user_reports
  add column if not exists status text not null default 'open';
alter table public.user_reports
  add column if not exists resolved_at timestamptz;

do $$
begin
  alter table public.user_reports
    add constraint user_reports_status_check
    check (status in ('open', 'resolved', 'dismissed'));
exception when duplicate_object then null;
end $$;

-- ---- 11.2 is_admin(): the single source of admin truth ----------------------
create or replace function public.is_admin()
returns boolean
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_uid uuid := auth.uid();
  v_confirmed timestamptz;
begin
  if v_uid is null then return false; end if;
  if lower(coalesce(auth.jwt() ->> 'email', '')) <> 'amartyakushwaha30@gmail.com' then
    return false;
  end if;
  select email_confirmed_at into v_confirmed from auth.users where id = v_uid;
  return v_confirmed is not null;
end;
$$;

-- ---- 11.3 i_am_banned(): caller ban check for policies/RPCs -----------------
create or replace function public.i_am_banned()
returns boolean
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  return exists (
    select 1 from public.profiles where id = auth.uid() and is_banned
  );
end;
$$;

-- ---- 11.4 guard trigger: clients can never flip is_banned themselves --------
-- Extends the existing Part 8 guard (same trigger, same function name) so a
-- direct client UPDATE silently keeps the old is_banned value, exactly like
-- is_guest. Privileged callers (postgres / service_role / supabase_admin,
-- which includes the SECURITY DEFINER admin RPCs) may change it.
create or replace function public.guard_profile_is_guest()
returns trigger
language plpgsql
as $$
begin
  if new.is_guest is distinct from old.is_guest
     and current_user not in ('postgres', 'service_role', 'supabase_admin') then
    new.is_guest := old.is_guest;
  end if;
  if new.is_banned is distinct from old.is_banned
     and current_user not in ('postgres', 'service_role', 'supabase_admin') then
    new.is_banned := old.is_banned;
  end if;
  return new;
end;
$$;
-- (trigger profiles_guard_is_guest already exists from Part 8 and now picks
--  up the extended function body automatically.)

-- ---- 11.5 ban enforcement: messages INSERT ----------------------------------
-- Part 10 policy (blocked-sender check) recreated verbatim + ban check.
drop policy if exists "members can send messages as themselves" on public.messages;
create policy "members can send messages as themselves"
  on public.messages for insert
  to authenticated
  with check (
    sender_id = auth.uid()
    and public.is_conversation_member(conversation_id)
    and not public.i_am_banned()
    and not exists (
      select 1
        from public.blocked_users b
        join public.conversation_members cm
          on cm.conversation_id = messages.conversation_id
         and cm.user_id = b.blocker_id
        join public.conversations c
          on c.id = messages.conversation_id and c.is_group = false
       where b.blocked_id = auth.uid()
         and cm.user_id <> auth.uid()
    )
  );

-- ---- 11.6 ban enforcement: ghost_messages INSERT ----------------------------
drop policy if exists "room members can send ghost messages as themselves" on public.ghost_messages;
create policy "room members can send ghost messages as themselves"
  on public.ghost_messages for insert
  to authenticated
  with check (
    sender_id = auth.uid()
    and public.is_ghost_member(room_id)
    and not public.i_am_banned()
  );

-- ---- 11.7 ban enforcement: create_dm (Part 10 body + ban checks) ------------
create or replace function public.create_dm(p_other uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me uuid := auth.uid();
  v_conv uuid;
begin
  if v_me is null then raise exception 'not signed in'; end if;
  if public.i_am_banned() then raise exception 'account banned'; end if;
  if p_other = v_me then raise exception 'cannot create a conversation with yourself'; end if;
  if not exists (select 1 from public.profiles where id = p_other) then
    raise exception 'user not found';
  end if;
  if exists (select 1 from public.profiles where id = p_other and is_banned) then
    raise exception 'user not found';
  end if;
  if exists (select 1 from public.blocked_users
              where (blocker_id = v_me and blocked_id = p_other)
                 or (blocker_id = p_other and blocked_id = v_me)) then
    raise exception 'blocked';
  end if;

  select cm.conversation_id into v_conv
    from public.conversation_members cm
    join public.conversations c on c.id = cm.conversation_id
   where c.is_group = false
     and cm.user_id = v_me
     and exists (
       select 1 from public.conversation_members cm2
        where cm2.conversation_id = cm.conversation_id
          and cm2.user_id = p_other
     )
   limit 1;

  if v_conv is not null then return v_conv; end if;

  insert into public.conversations (is_group, created_by)
  values (false, v_me)
  returning id into v_conv;

  insert into public.conversation_members (conversation_id, user_id)
  values (v_conv, v_me), (v_conv, p_other);

  return v_conv;
end;
$$;

-- ---- 11.8 ban enforcement: Ghost Room create/join (Part 4 bodies + check) ---
create or replace function public.create_ghost_room(
  p_code        text,
  p_name        text,
  p_emoji       text,
  p_is_private  boolean,
  p_password    text,
  p_ghost_name  text,
  p_ghost_emoji text
)
returns table (room_id uuid, code text)
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if public.i_am_banned() then raise exception 'account banned'; end if;
  if p_is_private and (p_password is null or char_length(p_password) < 4) then
    raise exception 'private rooms need a password of at least 4 characters';
  end if;

  insert into public.ghost_rooms (code, name, emoji, is_private, password_hash, host_id)
  values (
    lower(p_code),
    p_name,
    coalesce(nullif(p_emoji, ''), '👻'),
    p_is_private,
    case when p_is_private then crypt(p_password, gen_salt('bf')) else null end,
    auth.uid()
  )
  returning id into v_id;

  insert into public.ghost_members (room_id, user_id, ghost_name, ghost_emoji)
  values (v_id, auth.uid(), p_ghost_name, coalesce(nullif(p_ghost_emoji, ''), '👻'));

  return query select v_id, lower(p_code);
end;
$$;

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

  insert into public.ghost_members (room_id, user_id, ghost_name, ghost_emoji)
  values (v_room.id, auth.uid(), p_ghost_name, coalesce(nullif(p_ghost_emoji, ''), '👻'))
  on conflict (room_id, user_id)
  do update set ghost_name = excluded.ghost_name,
                ghost_emoji = excluded.ghost_emoji;

  return v_room.id;
end;
$$;

-- ---- 11.9 admin audit log ----------------------------------------------------
create table if not exists public.admin_audit_logs (
  id          uuid primary key default gen_random_uuid(),
  admin_email text not null,
  action      text not null,
  target_type text,
  target_id   uuid,
  details     jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);
alter table public.admin_audit_logs enable row level security;
drop policy if exists "admins read audit logs" on public.admin_audit_logs;
create policy "admins read audit logs"
  on public.admin_audit_logs for select
  to authenticated
  using (public.is_admin());
drop policy if exists "admins write audit logs" on public.admin_audit_logs;
create policy "admins write audit logs"
  on public.admin_audit_logs for insert
  to authenticated
  with check (public.is_admin());
grant select, insert on public.admin_audit_logs to authenticated;

-- Internal helper: append one audit row for the calling admin.
create or replace function public.admin_log(
  p_action text, p_target_type text, p_target_id uuid, p_details jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Only reachable for the verified admin; a direct call by anyone else is
  -- silently ignored so the log cannot be spammed with forged entries.
  if not public.is_admin() then return; end if;
  insert into public.admin_audit_logs (admin_email, action, target_type, target_id, details)
  values (lower(coalesce(auth.jwt() ->> 'email', '')), p_action, p_target_type,
          p_target_id, coalesce(p_details, '{}'::jsonb));
end;
$$;

-- ---- 11.10 admin RPCs (each one gates on is_admin() FIRST) -------------------

-- 1) Platform stats ------------------------------------------------------------
create or replace function public.admin_get_stats()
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
  return jsonb_build_object(
    'total_users',      (select count(*) from public.profiles),
    'registered_users', (select count(*) from public.profiles where not is_guest),
    'guest_users',      (select count(*) from public.profiles where is_guest),
    'banned_users',     (select count(*) from public.profiles where is_banned),
    'active_users_24h', (select count(*) from public.profiles
                          where last_seen_at > now() - interval '24 hours'),
    'total_dms',        (select count(*) from public.conversations where not is_group),
    'total_messages',   (select count(*) from public.messages),
    'total_ghost_rooms',(select count(*) from public.ghost_rooms),
    'open_reports',     (select count(*) from public.user_reports where status = 'open')
  );
end;
$$;

-- 2) User list with search + filter --------------------------------------------
create or replace function public.admin_list_users(
  search_q text default '',
  filter_type text default 'all'
)
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_q text := lower(coalesce(search_q, ''));
  v_result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb)
    into v_result
    from (
      select p.id,
             p.display_name,
             p.username,
             u.email as email,
             p.is_guest,
             p.is_public,
             p.is_banned,
             p.last_seen_at as last_seen,
             p.created_at
        from public.profiles p
        left join auth.users u on u.id = p.id
       where (filter_type = 'all'
              or (filter_type = 'registered' and not p.is_guest)
              or (filter_type = 'guest' and p.is_guest)
              or (filter_type = 'banned' and p.is_banned))
         and (v_q = ''
              or lower(p.display_name) like '%' || v_q || '%'
              or lower(coalesce(p.username, '')) like '%' || v_q || '%'
              or lower(coalesce(u.email, '')) like '%' || v_q || '%')
       order by p.created_at desc
       limit 200
    ) t;
  return v_result;
end;
$$;

-- 3) Ban / unban a user ----------------------------------------------------------
create or replace function public.admin_set_user_ban(
  target_user_id uuid,
  ban boolean,
  reason text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_target_email text;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  if target_user_id = auth.uid() then
    raise exception 'You cannot ban the admin account' using errcode = '42501';
  end if;
  select email into v_target_email from auth.users where id = target_user_id;
  if lower(coalesce(v_target_email, '')) = 'amartyakushwaha30@gmail.com' then
    raise exception 'You cannot ban the admin account' using errcode = '42501';
  end if;
  update public.profiles set is_banned = ban where id = target_user_id;
  if not found then raise exception 'user not found'; end if;
  perform public.admin_log(
    case when ban then 'ban_user' else 'unban_user' end,
    'user', target_user_id,
    jsonb_build_object('reason', coalesce(reason, ''), 'email', v_target_email)
  );
  return jsonb_build_object('ok', true, 'user_id', target_user_id, 'is_banned', ban);
end;
$$;

-- 4) Reports list ----------------------------------------------------------------
create or replace function public.admin_list_reports(
  status_filter text default 'open'
)
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb)
    into v_result
    from (
      select r.id,
             r.reporter_id,
             rp.display_name as reporter_name,
             rp.username as reporter_username,
             r.reported_user_id,
             tp.display_name as reported_name,
             tp.username as reported_username,
             tp.is_banned as reported_is_banned,
             r.conversation_id,
             r.reason,
             r.status,
             r.created_at,
             r.resolved_at
        from public.user_reports r
        join public.profiles rp on rp.id = r.reporter_id
        join public.profiles tp on tp.id = r.reported_user_id
       where status_filter = 'all' or r.status = status_filter
       order by r.created_at desc
       limit 200
    ) t;
  return v_result;
end;
$$;

-- 5) Resolve / dismiss a report ---------------------------------------------------
create or replace function public.admin_resolve_report(
  report_id uuid,
  new_status text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  if new_status not in ('resolved', 'dismissed') then
    raise exception 'invalid status';
  end if;
  update public.user_reports
     set status = new_status, resolved_at = now()
   where id = report_id;
  if not found then raise exception 'report not found'; end if;
  perform public.admin_log(
    'report_' || new_status, 'report', report_id, '{}'::jsonb
  );
  return jsonb_build_object('ok', true, 'report_id', report_id, 'status', new_status);
end;
$$;

-- 6) Ghost Room list ----------------------------------------------------------------
create or replace function public.admin_list_ghost_rooms()
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb)
    into v_result
    from (
      select g.id,
             g.name,
             g.code,
             g.emoji,
             g.is_private,
             (not g.is_private) as is_public,
             g.host_id,
             (select count(*) from public.ghost_members m where m.room_id = g.id) as member_count,
             (select count(*) from public.ghost_messages mm where mm.room_id = g.id) as message_count,
             g.expires_at,
             g.created_at
        from public.ghost_rooms g
       order by g.created_at desc
       limit 200
    ) t;
  return v_result;
end;
$$;

-- 7) Delete a Ghost Room --------------------------------------------------------------
create or replace function public.admin_delete_ghost_room(room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room_id uuid := room_id;
  v_name text;
  v_code text;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select name, code into v_name, v_code from public.ghost_rooms where id = v_room_id;
  if not found then raise exception 'room not found'; end if;
  delete from public.ghost_messages where ghost_messages.room_id = v_room_id;
  delete from public.ghost_members where ghost_members.room_id = v_room_id;
  delete from public.ghost_rooms where id = v_room_id;
  perform public.admin_log(
    'delete_ghost_room', 'ghost_room', v_room_id,
    jsonb_build_object('name', v_name, 'code', v_code)
  );
  return jsonb_build_object('ok', true, 'room_id', v_room_id);
end;
$$;

-- 8) Audit log list ---------------------------------------------------------------------
create or replace function public.admin_list_audit_logs()
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb)
    into v_result
    from (
      select id, admin_email, action, target_type, target_id, details, created_at
        from public.admin_audit_logs
       order by created_at desc
       limit 100
    ) t;
  return v_result;
end;
$$;

-- ============================================================================
-- End of Part 11.
-- ============================================================================
