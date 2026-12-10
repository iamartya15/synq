-- ============================================================================
-- SynQ 2.0 — Supabase schema
-- Run this in the Supabase SQL Editor (or `supabase db push`) on a fresh
-- project. It creates all tables, indexes, RLS policies, auth triggers,
-- RPCs and the Realtime publication entries the app depends on.
--
-- Design rules baked in here:
--   * RLS is ENABLED on every table. There are no public/permissive
--     policies: a row is visible only to users the policies name.
--   * The anon key is safe in the frontend ONLY because RLS is on.
--     The service_role key must never reach client code.
--   * Room passwords are stored as pgcrypto hashes and checked
--     server-side inside an RPC. Plaintext passwords never touch a table.
--   * Guests are Supabase anonymous users (auth.users.is_anonymous).
--     They get the `authenticated` role, so the same policies protect
--     guest and registered data alike.
-- ============================================================================

create extension if not exists pgcrypto;

-- ----------------------------------------------------------------------------
-- Helpers
-- ----------------------------------------------------------------------------

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

-- Membership helpers are SECURITY DEFINER so RLS policies can call them
-- without recursively re-entering the policies of the member tables.
create or replace function public.is_conversation_member(p_conversation uuid)
returns boolean
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  return exists (
    select 1 from public.conversation_members
    where conversation_id = p_conversation
      and user_id = auth.uid()
  );
end;
$$;

create or replace function public.is_ghost_member(p_room uuid)
returns boolean
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  return exists (
    select 1 from public.ghost_members
    where room_id = p_room
      and user_id = auth.uid()
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- profiles — one row per auth.users row (registered AND anonymous guests)
-- ----------------------------------------------------------------------------

create table public.profiles (
  id            uuid primary key references auth.users (id) on delete cascade,
  display_name  text not null default 'SynQ User'
                check (char_length(display_name) between 1 and 40),
  username      text check (username is null or username ~ '^[a-z0-9_.]{3,24}$'),
  avatar_url    text,
  about         text not null default '' check (char_length(about) <= 120),
  is_guest      boolean not null default true,
  last_seen_at  timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

-- Case-insensitive unique username, only where claimed.
create unique index profiles_username_unique
  on public.profiles (lower(username))
  where username is not null;

create index profiles_display_name_search
  on public.profiles (lower(display_name));

create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

alter table public.profiles enable row level security;

-- Directory search (Find People) needs to read other profiles' public
-- fields. All signed-in users (guests included) may read; writes are
-- restricted below. If stricter privacy is ever wanted, replace this
-- with a view exposing only id/display_name/username/avatar_url.
create policy "profiles are readable by signed-in users"
  on public.profiles for select
  to authenticated
  using (true);

create policy "users update their own profile"
  on public.profiles for update
  to authenticated
  using (id = auth.uid())
  with check (id = auth.uid());

-- No INSERT/DELETE policies: rows are created only by the auth trigger
-- (security definer) and removed by the auth.users cascade.

-- ----------------------------------------------------------------------------
-- Auth trigger: create a profile for every new user (guest or registered)
-- ----------------------------------------------------------------------------

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, display_name, is_guest)
  values (
    new.id,
    coalesce(
      nullif(new.raw_user_meta_data ->> 'display_name', ''),
      case when coalesce(new.is_anonymous, false) then 'Guest' else 'SynQ User' end
    ),
    coalesce(new.is_anonymous, false)
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- When a guest converts (adds email/password via updateUser) or finishes
-- email verification, keep profiles.is_guest in sync.
create or replace function public.handle_user_updated()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.profiles
     set is_guest = coalesce(new.is_anonymous, false)
   where id = new.id;
  return new;
end;
$$;

create trigger on_auth_user_updated
  after update of is_anonymous, email_confirmed_at on auth.users
  for each row execute function public.handle_user_updated();

-- ----------------------------------------------------------------------------
-- conversations + members + messages (direct and group chats)
-- ----------------------------------------------------------------------------

create table public.conversations (
  id              uuid primary key default gen_random_uuid(),
  is_group        boolean not null default false,
  title           text check (title is null or char_length(title) <= 60),
  created_by      uuid not null references public.profiles (id) on delete cascade,
  last_message_at timestamptz,
  created_at      timestamptz not null default now()
);

create table public.conversation_members (
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  user_id         uuid not null references public.profiles (id) on delete cascade,
  role            text not null default 'member' check (role in ('owner', 'member')),
  joined_at       timestamptz not null default now(),
  last_read_at    timestamptz not null default now(),
  primary key (conversation_id, user_id)
);

create index conversation_members_by_user
  on public.conversation_members (user_id, conversation_id);

create table public.messages (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  sender_id       uuid not null references public.profiles (id) on delete cascade,
  body            text not null check (char_length(body) between 1 and 4000),
  created_at      timestamptz not null default now(),
  edited_at       timestamptz,
  deleted_at      timestamptz
);

create index messages_by_conversation_time
  on public.messages (conversation_id, created_at desc);

create index messages_by_sender
  on public.messages (sender_id);

-- Keep conversations.last_message_at current without trusting clients.
create or replace function public.touch_conversation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.conversations
     set last_message_at = new.created_at
   where id = new.conversation_id;
  return new;
end;
$$;

create trigger messages_touch_conversation
  after insert on public.messages
  for each row execute function public.touch_conversation();

alter table public.conversations enable row level security;
alter table public.conversation_members enable row level security;
alter table public.messages enable row level security;

-- conversations -------------------------------------------------------------
create policy "members and creator can read a conversation"
  on public.conversations for select
  to authenticated
  using (created_by = auth.uid() or public.is_conversation_member(id));

create policy "signed-in users can create conversations"
  on public.conversations for insert
  to authenticated
  with check (created_by = auth.uid());

create policy "creator can update a conversation"
  on public.conversations for update
  to authenticated
  using (created_by = auth.uid())
  with check (created_by = auth.uid());

create policy "creator can delete a conversation"
  on public.conversations for delete
  to authenticated
  using (created_by = auth.uid());

-- conversation_members ------------------------------------------------------
create policy "members can see the member list"
  on public.conversation_members for select
  to authenticated
  using (user_id = auth.uid() or public.is_conversation_member(conversation_id));

-- Direct self-join (e.g. after create). Adding OTHER users is done by the
-- create_dm RPC (security definer) so a user cannot force anyone into a
-- conversation from the client.
create policy "users can add themselves as member"
  on public.conversation_members for insert
  to authenticated
  with check (user_id = auth.uid());

-- A member updates only their own row (this is how last_read_at advances).
create policy "members update their own membership row"
  on public.conversation_members for update
  to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

create policy "members can leave a conversation"
  on public.conversation_members for delete
  to authenticated
  using (user_id = auth.uid());

-- messages ------------------------------------------------------------------
-- Read state model: a message counts as READ for a peer once that peer's
-- conversation_members.last_read_at >= message.created_at. "Sent" = the
-- row exists. "Delivered" is client-acknowledged and best-effort; the UI
-- must not claim more than this model supports.
create policy "members can read messages"
  on public.messages for select
  to authenticated
  using (public.is_conversation_member(conversation_id));

create policy "members can send messages as themselves"
  on public.messages for insert
  to authenticated
  with check (
    sender_id = auth.uid()
    and public.is_conversation_member(conversation_id)
  );

create policy "senders can edit or soft-delete their messages"
  on public.messages for update
  to authenticated
  using (sender_id = auth.uid())
  with check (sender_id = auth.uid());

create policy "senders can delete their messages"
  on public.messages for delete
  to authenticated
  using (sender_id = auth.uid());

-- Create (or fetch) the 1-to-1 conversation with another user.
-- Security definer: atomically creates the conversation and BOTH member
-- rows, and returns the existing DM instead of duplicating it.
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
  if p_other = v_me then raise exception 'cannot create a conversation with yourself'; end if;
  if not exists (select 1 from public.profiles where id = p_other) then
    raise exception 'user not found';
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

  insert into public.conversation_members (conversation_id, user_id, role)
  values (v_conv, v_me, 'owner'), (v_conv, p_other, 'member');

  return v_conv;
end;
$$;

-- Mark a conversation read up to now (advances the caller's last_read_at).
create or replace function public.mark_conversation_read(p_conversation uuid)
returns void
language sql
security invoker
as $$
  update public.conversation_members
     set last_read_at = now()
   where conversation_id = p_conversation
     and user_id = auth.uid();
$$;

-- ----------------------------------------------------------------------------
-- Ghost Rooms
-- ----------------------------------------------------------------------------

create table public.ghost_rooms (
  id           uuid primary key default gen_random_uuid(),
  code         text not null unique check (code ~ '^[a-z]+-[a-z]+-[0-9]{2}$'),
  name         text not null check (char_length(name) between 1 and 40),
  emoji        text not null default '👻',
  is_private   boolean not null default false,
  password_hash text,  -- pgcrypto crypt() hash; NULL for public rooms
  host_id      uuid references public.profiles (id) on delete set null,
  expires_at   timestamptz,
  created_at   timestamptz not null default now(),
  check ((is_private and password_hash is not null) or (not is_private))
);

create table public.ghost_members (
  room_id     uuid not null references public.ghost_rooms (id) on delete cascade,
  user_id     uuid not null references public.profiles (id) on delete cascade,
  ghost_name  text not null check (char_length(ghost_name) between 1 and 32),
  ghost_emoji text not null default '👻',
  joined_at   timestamptz not null default now(),
  primary key (room_id, user_id)
);

create index ghost_members_by_user
  on public.ghost_members (user_id, room_id);

create table public.ghost_messages (
  id          uuid primary key default gen_random_uuid(),
  room_id     uuid not null references public.ghost_rooms (id) on delete cascade,
  sender_id   uuid not null references public.profiles (id) on delete cascade,
  sender_name text not null,  -- ghost identity snapshot at send time
  body        text not null check (char_length(body) between 1 and 4000),
  created_at  timestamptz not null default now()
);

create index ghost_messages_by_room_time
  on public.ghost_messages (room_id, created_at desc);

alter table public.ghost_rooms enable row level security;
alter table public.ghost_members enable row level security;
alter table public.ghost_messages enable row level security;

-- ghost_rooms ---------------------------------------------------------------
-- Public rooms are discoverable. Private rooms are visible ONLY to their
-- host and members: a non-member cannot even enumerate them. Joining a
-- private room happens through join_ghost_room(), which checks the code
-- and password server-side. password_hash is never selectable by clients
-- in practice because non-members cannot read private room rows at all,
-- and hosts/members have no reason to receive it — strip it in the API
-- layer by selecting explicit columns.
create policy "public rooms are listable, private rooms are members-only"
  on public.ghost_rooms for select
  to authenticated
  using (
    not is_private
    or host_id = auth.uid()
    or public.is_ghost_member(id)
  );

create policy "hosts can update their room"
  on public.ghost_rooms for update
  to authenticated
  using (host_id = auth.uid())
  with check (host_id = auth.uid());

create policy "hosts can delete their room"
  on public.ghost_rooms for delete
  to authenticated
  using (host_id = auth.uid());

-- No direct INSERT policy: rooms are created by create_ghost_room(),
-- which hashes the password server-side.

-- ghost_members -------------------------------------------------------------
create policy "room members can see the member list"
  on public.ghost_members for select
  to authenticated
  using (user_id = auth.uid() or public.is_ghost_member(room_id));

-- No direct INSERT/UPDATE/DELETE policies: membership changes go through
-- create_ghost_room() / join_ghost_room() / leave_ghost_room() so the
-- password check cannot be bypassed from the client. A member may update
-- their own ghost identity:
create policy "members can update their own ghost identity"
  on public.ghost_members for update
  to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- ghost_messages ------------------------------------------------------------
create policy "room members can read ghost messages"
  on public.ghost_messages for select
  to authenticated
  using (public.is_ghost_member(room_id));

create policy "room members can send ghost messages as themselves"
  on public.ghost_messages for insert
  to authenticated
  with check (
    sender_id = auth.uid()
    and public.is_ghost_member(room_id)
  );

create policy "senders can delete their ghost messages"
  on public.ghost_messages for delete
  to authenticated
  using (sender_id = auth.uid());

-- Ghost room RPCs -------------------------------------------------------------

-- Create a room; hashes the password with pgcrypto. Returns the room id
-- and its join code. The creator joins immediately as host.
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
set search_path = public
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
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

-- Join by code (+ password for private rooms). Returns the room id on
-- success; raises a generic error otherwise so the client can show the
-- app's standard "Room code not found or has expired" message without
-- leaking whether the code or the password was wrong.
create or replace function public.join_ghost_room(
  p_code       text,
  p_password   text,
  p_ghost_name text,
  p_ghost_emoji text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.ghost_rooms%rowtype;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;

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

create or replace function public.leave_ghost_room(p_room uuid)
returns void
language sql
security invoker
as $$
  delete from public.ghost_members
   where room_id = p_room
     and user_id = auth.uid();
$$;

-- ----------------------------------------------------------------------------
-- Realtime
-- Postgres-change events honour RLS: clients receive only rows their
-- policies allow them to read. Presence (online state) uses Realtime
-- Presence channels and needs no table; profiles.last_seen_at covers
-- "last seen" and can be updated (throttled) by the client on the
-- profiles update policy above.
-- ----------------------------------------------------------------------------

do $$
begin
  begin
    alter publication supabase_realtime add table public.messages;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table public.ghost_messages;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table public.conversation_members;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table public.conversations;
  exception when duplicate_object then null;
  end;
end;
$$;

-- Full row images on updates/deletes for messages, so clients can render
-- edits and soft-deletes from the change payload alone.
alter table public.messages replica identity full;
alter table public.ghost_messages replica identity full;

-- ----------------------------------------------------------------------------
-- Optional: avatar storage bucket
-- Public read (avatars are public by nature), writes restricted to the
-- owner's own folder: avatars/<auth.uid()>/...
-- ----------------------------------------------------------------------------

insert into storage.buckets (id, name, public)
values ('avatars', 'avatars', true)
on conflict (id) do nothing;

create policy "avatars are publicly readable"
  on storage.objects for select
  to public
  using (bucket_id = 'avatars');

create policy "users upload avatars into their own folder"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy "users update and delete their own avatars"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy "users delete their own avatars"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ============================================================================
-- End of schema.
-- After running: in the Supabase dashboard enable Auth → Anonymous
-- sign-ins, configure email confirmations and Site/Redirect URLs
-- (production Vercel domain + http://localhost for development).
-- ============================================================================

-- ============================================================================
-- PART 4 — REQUIRED FIX (found during live testing, 9 Dec 2026)
-- Run this after Parts 1–3. Two defects in the live database otherwise
-- block the whole app:
--   1. Tables created through the SQL Editor carry RLS policies but NO
--      table privileges for the API roles, so every direct table read or
--      write fails with 42501 "permission denied for table ...".
--      (SECURITY DEFINER RPCs such as create_dm already work.)
--   2. pgcrypto lives in the `extensions` schema on Supabase, but
--      create_ghost_room / join_ghost_room pin search_path to `public`,
--      so crypt()/gen_salt() fail with 42883 "function gen_salt(unknown)
--      does not exist". Both functions are recreated below with
--      search_path = public, extensions.
-- Everything here is idempotent; safe to re-run.
-- ============================================================================

create extension if not exists pgcrypto with schema extensions;

grant usage on schema public to anon, authenticated;

grant select, insert, update, delete on table
  public.profiles,
  public.conversations,
  public.conversation_members,
  public.messages,
  public.ghost_rooms,
  public.ghost_members,
  public.ghost_messages
to authenticated;

-- Recreated with search_path = public, extensions (body unchanged).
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

-- ============================================================================
-- End of Part 4.
-- ============================================================================

-- ============================================================================
-- Part 5 — add ghost_members to the Realtime publication.
--
-- Proven defect (9 Dec 2026, WebSocket frame capture + API probes):
-- Parts 1–3 added messages, ghost_messages, conversation_members and
-- conversations to supabase_realtime but NOT ghost_members. Realtime
-- therefore rejects any postgres_changes binding on ghost_members with
-- the channel-level system error "Unable to subscribe to changes with
-- given parameters … table: ghost_members", which also disrupted the
-- sibling bindings sharing the app's realtime channel.
--
-- STATUS: APPLIED 9 Dec 2026 (run in the Supabase SQL Editor, confirmed
-- "Success"). The app's `synq-rooms` realtime channel now subscribes
-- cleanly and room lists live-refresh on membership changes.
-- Idempotent.
-- ============================================================================

do $$
begin
  begin
    alter publication supabase_realtime add table public.ghost_members;
  exception when duplicate_object then null;
  end;
end;
$$;

-- ============================================================================
-- End of Part 5.
-- ============================================================================

-- ============================================================================
-- Part 6 — public storage bucket "chat-media" for image attachments.
--
-- STATUS: APPLIED 9 Dec 2026 (run in the Supabase SQL Editor, confirmed
-- "Success"). Mirrors the Part 3 "avatars" bucket pattern:
--   * bucket "chat-media", public read (message images are shared with
--     the conversation peer, who needs the URL to work without a
--     storage session of their own);
--   * authenticated users may INSERT only into their own folder:
--     chat-media/<auth.uid()>/... — the app uploads there and sends the
--     public URL inside the message body ("img|<url>|<caption>");
--   * authenticated users may DELETE only their own media.
-- The app degrades gracefully if the bucket is missing: the upload
-- fails with a toast ("Image upload is not available right now") and
-- text messaging is unaffected.
-- ============================================================================

insert into storage.buckets (id, name, public)
values ('chat-media', 'chat-media', true)
on conflict (id) do nothing;

create policy "chat media is publicly readable"
  on storage.objects for select
  to public
  using (bucket_id = 'chat-media');

create policy "users upload chat media into their own folder"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'chat-media'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy "users delete their own chat media"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'chat-media'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ============================================================================
-- End of Part 6. All parts (1-6) are applied to the live project.
-- ============================================================================

-- ============================================================================
-- Part 7 — add ghost_rooms to the Realtime publication.
--
-- Proven gap (9 Dec 2026, live two-session test after Part 5): Part 5
-- made ghost_members subscribable, but a signed-in user still cannot
-- receive another user's ghost_members INSERT event — the table's RLS
-- select policy only exposes rows where user_id = auth.uid() or the
-- caller is already a member of that room. So "a new public room
-- appeared" never reaches non-members through ghost_members.
-- ghost_rooms rows for PUBLIC rooms are readable by every signed-in
-- user (policy: not is_private, or host, or member), so ghost_rooms
-- events are the correct discovery signal; private-room events still
-- only reach the host and members, exactly as RLS intends.
-- The app already binds ghost_rooms on its isolated `synq-rooms`
-- channel and polls the room lists every 12s while the Ghost view is
-- open, so this part is an enhancement, not a hard dependency.
--
-- STATUS: APPLIED 9 Dec 2026 (run in the Supabase SQL Editor, confirmed
-- "Success"; verified live the same day — a new public room created in
-- one session appeared in another session's room list without refresh).
-- Idempotent.
-- ============================================================================

do $$
begin
  begin
    alter publication supabase_realtime add table public.ghost_rooms;
  exception when duplicate_object then null;
  end;
end;
$$;

-- ============================================================================
-- End of Part 7.
-- ============================================================================

-- ============================================================================
-- Part 8 — Security hardening + Google OAuth profile support + storage
-- limits + QA-room cleanup (deep-audit fixes, 9 Dec 2026).
--
-- STATUS: APPLIED 9 Dec 2026 via the Supabase SQL Editor ("Success"). Run this part in the Supabase SQL Editor
-- after Parts 1–7. Everything except the final one-time DELETE is
-- idempotent and safe to re-run.
--
-- Contents:
--   8.1  Drop the insecure direct-INSERT policy on conversation_members.
--        DM membership rows are created ONLY by the create_dm RPC
--        (SECURITY DEFINER) — with the policy gone, an authenticated
--        client can no longer insert itself into an arbitrary
--        conversation_id. The app never inserts into conversation_members
--        directly (verified in index.html), so nothing in the client
--        changes and create_dm keeps working unchanged.
--   8.2  Guard profiles.is_guest against direct client tampering with a
--        BEFORE UPDATE trigger. The flag may only change from a
--        privileged database context: postgres (SQL Editor / migrations),
--        service_role, or supabase_admin. The auth sync trigger
--        (handle_user_updated, SECURITY DEFINER owned by postgres) runs
--        as postgres, so legitimate guest→registered syncs still pass;
--        PostgREST requests run as `authenticated`, so a client that
--        tries to flip its own is_guest silently keeps the old value.
--        NOTE: the guard function is deliberately NOT security definer —
--        it must see the caller's real current_user.
--   8.3  handle_new_user() upgraded for OAuth (Google) sign-ins:
--        display_name from full_name → name → display_name metadata,
--        avatar_url from avatar_url → picture, a guaranteed-unique
--        username derived from the email prefix / name (sanitised to the
--        profiles username format, collisions resolved with a random
--        suffix, unique-violation races retried), is_guest = false for
--        every non-anonymous user. Guests keep the previous behaviour
--        (name "Guest", no username, is_guest = true).
--   8.4  Storage hardening: server-side file_size_limit and image-only
--        allowed_mime_types on the chat-media (5 MB) and avatars (2 MB)
--        buckets, and the buckets' own-folder policies re-stated
--        idempotently (drop if exists + create) so this file fully
--        describes the live policy set.
--   8.5  Realtime publication: ghost_members AND ghost_rooms both in
--        supabase_realtime (re-states Parts 5 and 7 in one block).
--   8.6  ONE-TIME cleanup of QA/test ghost rooms left over from
--        verification runs (cascades to ghost_members/ghost_messages).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 8.1  conversation_members: no direct client INSERTs
-- ----------------------------------------------------------------------------

drop policy if exists "users can add themselves as member"
  on public.conversation_members;

-- ----------------------------------------------------------------------------
-- 8.2  profiles.is_guest tamper guard
-- ----------------------------------------------------------------------------

create or replace function public.guard_profile_is_guest()
returns trigger
language plpgsql
as $$
begin
  if new.is_guest is distinct from old.is_guest
     and current_user not in ('postgres', 'service_role', 'supabase_admin') then
    new.is_guest := old.is_guest;
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_guard_is_guest on public.profiles;
create trigger profiles_guard_is_guest
  before update on public.profiles
  for each row execute function public.guard_profile_is_guest();

-- ----------------------------------------------------------------------------
-- 8.3  handle_new_user(): OAuth-aware profile creation
-- ----------------------------------------------------------------------------

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_is_guest boolean := coalesce(new.is_anonymous, false);
  v_name     text;
  v_avatar   text;
  v_base     text;
  v_username text;
  v_try      text;
  v_n        int;
begin
  v_name := coalesce(
    nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''),
    nullif(trim(new.raw_user_meta_data ->> 'name'), ''),
    nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''),
    case when v_is_guest then 'Guest' else 'SynQ User' end
  );
  v_avatar := coalesce(
    nullif(new.raw_user_meta_data ->> 'avatar_url', ''),
    nullif(new.raw_user_meta_data ->> 'picture', '')
  );

  -- Username: only for registered (non-anonymous) sign-ups, and only when
  -- the sign-up metadata did not already supply one. Derived from the
  -- email prefix (OAuth users always have one), else from the name.
  v_username := nullif(trim(new.raw_user_meta_data ->> 'username'), '');
  if v_username is not null and v_username !~ '^[a-z0-9_.]{3,24}$' then
    v_username := null;  -- ignore a malformed supplied username, generate one below
  end if;
  if v_username is null and not v_is_guest then
    v_base := lower(coalesce(
      nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
      regexp_replace(v_name, '[^a-zA-Z0-9_. ]', '', 'g'),
      'synquser'
    ));
    v_base := regexp_replace(v_base, '[^a-z0-9_.]', '', 'g');
    v_base := trim(both '.' from v_base);
    if char_length(v_base) < 3 then v_base := 'synquser'; end if;
    v_base := left(v_base, 20);

    v_try := v_base;
    v_n := 0;
    while exists (select 1 from public.profiles p where lower(p.username) = v_try) loop
      v_n := v_n + 1;
      if v_n > 10 then
        v_try := left(v_base, 20) || substr(md5(new.id::text || random()::text), 1, 4);
      else
        v_try := left(v_base, 20) || (floor(random() * 9000) + 1000)::int::text;
      end if;
    end loop;
    v_username := v_try;
  end if;

  begin
    insert into public.profiles (id, display_name, username, avatar_url, is_guest)
    values (new.id, left(v_name, 40), v_username, v_avatar, v_is_guest)
    on conflict (id) do nothing;
  exception when unique_violation then
    -- Lost a username race against a concurrent sign-up: retry once with
    -- a random suffix, and if that also collides, create the profile
    -- without a username rather than failing the sign-up.
    begin
      insert into public.profiles (id, display_name, username, avatar_url, is_guest)
      values (new.id, left(v_name, 40),
              left(coalesce(v_base, 'synquser'), 20) || substr(md5(random()::text), 1, 4),
              v_avatar, v_is_guest)
      on conflict (id) do nothing;
    exception when unique_violation then
      insert into public.profiles (id, display_name, username, avatar_url, is_guest)
      values (new.id, left(v_name, 40), null, v_avatar, v_is_guest)
      on conflict (id) do nothing;
    end;
  end;
  return new;
end;
$$;

-- (The on_auth_user_created trigger itself is unchanged from Part 1 and
--  already points at this function.)

-- ----------------------------------------------------------------------------
-- 8.4  Storage: size/MIME limits + own-folder policies re-stated
-- ----------------------------------------------------------------------------

update storage.buckets
   set file_size_limit = 5242880,  -- 5 MB
       allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp', 'image/gif']
 where id = 'chat-media';

update storage.buckets
   set file_size_limit = 2097152,  -- 2 MB
       allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp', 'image/gif']
 where id = 'avatars';

-- chat-media policies (identical to Part 6, re-stated idempotently)
drop policy if exists "chat media is publicly readable" on storage.objects;
create policy "chat media is publicly readable"
  on storage.objects for select
  to public
  using (bucket_id = 'chat-media');

drop policy if exists "users upload chat media into their own folder" on storage.objects;
create policy "users upload chat media into their own folder"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'chat-media'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "users delete their own chat media" on storage.objects;
create policy "users delete their own chat media"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'chat-media'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- avatars policies (identical to Part 3, re-stated idempotently)
drop policy if exists "avatars are publicly readable" on storage.objects;
create policy "avatars are publicly readable"
  on storage.objects for select
  to public
  using (bucket_id = 'avatars');

drop policy if exists "users upload avatars into their own folder" on storage.objects;
create policy "users upload avatars into their own folder"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "users update and delete their own avatars" on storage.objects;
create policy "users update and delete their own avatars"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "users delete their own avatars" on storage.objects;
create policy "users delete their own avatars"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ----------------------------------------------------------------------------
-- 8.5  Realtime publication: ghost_members + ghost_rooms (Parts 5 + 7)
-- ----------------------------------------------------------------------------

do $$
begin
  begin
    alter publication supabase_realtime add table public.ghost_members;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table public.ghost_rooms;
  exception when duplicate_object then null;
  end;
end;
$$;

-- ----------------------------------------------------------------------------
-- 8.6  ONE-TIME cleanup: QA / verification ghost rooms.
-- Deletes the test rooms created by the automated verification runs so
-- real users see a clean room list. Cascades remove their members and
-- messages. Safe to leave in the file: re-running it simply matches
-- nothing once the rooms are gone.
-- ----------------------------------------------------------------------------

delete from public.ghost_rooms
 where name ilike 'QA %'              -- QA Room Alpha, QA Private Room, QA Live List Room, …
    or name ilike 'Live QA%'          -- Live QA Room 5265 (production smoke test)
    or name ilike 'Verification Room%'
    or code in ('rapid-comet-16');    -- code of the "Live QA Room 5265" test room

-- ============================================================================
-- End of Part 8. After running it, the live database matches this file
-- end to end (Parts 1–8). Remaining owner-only dashboard work: Google
-- OAuth credentials (see GOOGLE_OAUTH_SETUP.md) and optional custom SMTP
-- (see SMTP_SETUP.md).
-- ============================================================================

-- ============================================================================
-- PART 9 — File sharing up to 25 MB in chat-media (APPLIED 9 Dec 2026)
-- Widens the chat-media bucket from images-only/5 MB to safe file types at
-- 25 MB. Executable / scriptable types stay blocked (no html, svg, exe, js),
-- which keeps stored files from ever becoming an XSS vector. The bucket's
-- own-folder RLS policies from Part 6/8 are unchanged.
-- ============================================================================

update storage.buckets
   set file_size_limit = 26214400,
       allowed_mime_types = array[
         'image/png','image/jpeg','image/webp','image/gif',
         'application/pdf',
         'application/msword',
         'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
         'text/plain',
         'application/zip','application/x-zip-compressed',
         'audio/mpeg','audio/wav','audio/x-wav','audio/ogg',
         'video/mp4','video/webm',
         'application/octet-stream'
       ]
 where id = 'chat-media';

-- ============================================================================
-- End of Part 9.
-- ============================================================================

-- ============================================================================
-- PART 10 — APPLIED 9 Dec 2026 — SynQ 2.1: privacy (public/private + phone), saved contacts,
-- blocking & reports, per-chat settings (mute/pin/theme/disappearing/clear/
-- hide), reply/quote, and the private ai-uploads bucket.
-- (The 2.1 brief called this "Part 9"; Part 9 here is the applied chat-media
-- 25 MB update, so this ships as Part 10.) Idempotent: safe to re-run.
-- ============================================================================

-- ---- profiles: privacy mode, phone, thought/status bubble ------------------
alter table public.profiles
  add column if not exists is_public boolean not null default true;
alter table public.profiles
  add column if not exists phone text;
alter table public.profiles
  add column if not exists thought_status text;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_phone_unique') then
    alter table public.profiles add constraint profiles_phone_unique unique (phone);
  end if;
end $$;

-- ---- conversations: disappearing-messages timer (seconds, 0 = off) ---------
alter table public.conversations
  add column if not exists disappearing_seconds integer not null default 0;

-- ---- conversation_members: per-user chat settings --------------------------
alter table public.conversation_members
  add column if not exists muted boolean not null default false;
alter table public.conversation_members
  add column if not exists pinned boolean not null default false;
alter table public.conversation_members
  add column if not exists cleared_at timestamptz;
alter table public.conversation_members
  add column if not exists hidden_at timestamptz;
alter table public.conversation_members
  add column if not exists chat_theme text;

-- ---- messages: reply / quote ----------------------------------------------
alter table public.messages
  add column if not exists reply_to_id uuid references public.messages(id) on delete set null;
alter table public.messages
  add column if not exists reply_preview text;

-- ---- saved contacts ---------------------------------------------------------
create table if not exists public.user_contacts (
  owner_id uuid not null references public.profiles(id) on delete cascade,
  contact_user_id uuid not null references public.profiles(id) on delete cascade,
  saved_name text,
  created_at timestamptz not null default now(),
  primary key (owner_id, contact_user_id)
);
alter table public.user_contacts enable row level security;
drop policy if exists "own contacts only" on public.user_contacts;
create policy "own contacts only"
  on public.user_contacts for all
  to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

-- ---- blocked users ----------------------------------------------------------
create table if not exists public.blocked_users (
  blocker_id uuid not null references public.profiles(id) on delete cascade,
  blocked_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id)
);
alter table public.blocked_users enable row level security;
drop policy if exists "own block list only" on public.blocked_users;
create policy "own block list only"
  on public.blocked_users for all
  to authenticated
  using (blocker_id = auth.uid())
  with check (blocker_id = auth.uid());

-- ---- user reports -----------------------------------------------------------
create table if not exists public.user_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references public.profiles(id) on delete cascade,
  reported_user_id uuid not null references public.profiles(id) on delete cascade,
  conversation_id uuid references public.conversations(id) on delete set null,
  reason text not null,
  created_at timestamptz not null default now()
);
alter table public.user_reports enable row level security;
drop policy if exists "own reports insert and read" on public.user_reports;
create policy "own reports insert and read"
  on public.user_reports for all
  to authenticated
  using (reporter_id = auth.uid())
  with check (reporter_id = auth.uid());

grant select, insert, update, delete on public.user_contacts, public.blocked_users to authenticated;
grant select, insert on public.user_reports to authenticated;

-- ---- privacy-aware people search -------------------------------------------
-- Rules:
--  * name / @username search returns ONLY is_public = true users.
--  * exact phone search (7+ digits, last-10-digits compared) finds public
--    AND private users — that is the one way a private account is reachable.
--  * users who blocked the caller never appear; the caller never appears.
--  * only safe display fields are returned (never anyone's raw phone).
create or replace function public.find_user(p_query text)
returns table (
  id uuid, display_name text, username text, avatar_url text, about text,
  is_public boolean, thought_status text, last_seen_at timestamptz,
  matched_by text
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me uuid := auth.uid();
  v_q text := trim(coalesce(p_query, ''));
  v_digits text := regexp_replace(v_q, '\D', '', 'g');
begin
  if v_me is null then raise exception 'not signed in'; end if;
  if length(v_digits) >= 7 then
    return query
      select p.id, p.display_name, p.username, p.avatar_url, p.about,
             p.is_public, p.thought_status, p.last_seen_at, 'phone'::text
        from public.profiles p
       where p.id <> v_me
         and p.phone is not null
         and right(regexp_replace(p.phone, '\D', '', 'g'), 10) = right(v_digits, 10)
         and not exists (select 1 from public.blocked_users b
                          where b.blocker_id = p.id and b.blocked_id = v_me)
       limit 5;
  elsif length(v_q) >= 2 then
    return query
      select p.id, p.display_name, p.username, p.avatar_url, p.about,
             p.is_public, p.thought_status, p.last_seen_at, 'public'::text
        from public.profiles p
       where p.id <> v_me
         and p.is_public = true
         and (p.display_name ilike '%' || v_q || '%'
              or p.username ilike '%' || ltrim(v_q, '@') || '%')
         and not exists (select 1 from public.blocked_users b
                          where b.blocker_id = p.id and b.blocked_id = v_me)
       order by p.last_seen_at desc nulls last
       limit 30;
  end if;
end;
$$;

-- ---- create_dm: refuse when either side blocked the other -------------------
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
  if p_other = v_me then raise exception 'cannot create a conversation with yourself'; end if;
  if not exists (select 1 from public.profiles where id = p_other) then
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

-- ---- message INSERT: a blocked user cannot DM the blocker -------------------
drop policy if exists "members can send messages as themselves" on public.messages;
create policy "members can send messages as themselves"
  on public.messages for insert
  to authenticated
  with check (
    sender_id = auth.uid()
    and public.is_conversation_member(conversation_id)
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

-- ---- private ai-uploads bucket (SynQ AI attachments, 20 MB) -----------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('ai-uploads', 'ai-uploads', false, 20971520, null)
on conflict (id) do update
  set public = false, file_size_limit = 20971520;

drop policy if exists "ai uploads own insert" on storage.objects;
create policy "ai uploads own insert"
  on storage.objects for insert to authenticated
  with check (bucket_id = 'ai-uploads' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "ai uploads own read" on storage.objects;
create policy "ai uploads own read"
  on storage.objects for select to authenticated
  using (bucket_id = 'ai-uploads' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "ai uploads own delete" on storage.objects;
create policy "ai uploads own delete"
  on storage.objects for delete to authenticated
  using (bucket_id = 'ai-uploads' and (storage.foldername(name))[1] = auth.uid()::text);

-- ============================================================================
-- End of Part 10.
-- ============================================================================

-- PART 10b — APPLIED 9 Dec 2026 — set_disappearing RPC (companion to Part 10, SynQ 2.1).
-- conversations UPDATE is creator-only by policy, so the per-chat
-- disappearing timer is set through this member-checked definer RPC.
create or replace function public.set_disappearing(p_conversation uuid, p_seconds integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if not public.is_conversation_member(p_conversation) then
    raise exception 'not a member';
  end if;
  if p_seconds not in (0, 86400, 604800) then raise exception 'bad timer'; end if;
  update public.conversations
     set disappearing_seconds = p_seconds
   where id = p_conversation;
end;
$$;
-- PART 10c — blocked_users visibility fix (SynQ 2.1).
-- The messages INSERT policy checks blocked_users as the *sender*; under the
-- original "blocker-only" SELECT policy the sender could not see the row
-- where they are the blocked party, so the check saw nothing. This extra
-- SELECT policy lets a user also see rows where THEY are blocked (they still
-- cannot insert/update/delete anyone else's rows).
create policy "blocked party can see the block"
  on public.blocked_users for select
  to authenticated
  using (blocked_id = auth.uid());

-- ============================================================================
-- Part 11 — APPLIED 10 Dec 2026 — SynQ Admin Panel (see supabase/part11.sql).
-- Run in the Supabase SQL Editor, confirmed "Success. No rows returned".
-- Full text kept in supabase/part11.sql (single source for this part).
-- ============================================================================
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

-- ============================================================================
-- Part 12 — APPLIED 10 Dec 2026 — Full Server & Moderation Control (see supabase/part12.sql).
-- Run in the Supabase SQL Editor, confirmed "Success. No rows returned".
-- Full text kept in supabase/part12.sql (single source for this part).
-- ============================================================================
-- ============================================================================
-- Part 12 — SynQ Admin Panel: FULL Server & Moderation Control.
--
-- Builds on Part 11. Every RPC below is SECURITY DEFINER and begins with the
-- same gate: IF NOT public.is_admin() THEN RAISE EXCEPTION 'Forbidden'
-- USING ERRCODE = '42501'. The admin account itself can never be deleted or
-- banned through these RPCs. Destructive and message-inspection actions are
-- written to public.admin_audit_logs. No service_role key is used anywhere.
-- Idempotent: safe to re-run.
-- ============================================================================

-- ---- 12.1 storage policies: the admin can read/delete server files ----------
-- Additive (permissive) policies on storage.objects; normal users are
-- unaffected because public.is_admin() is false for them. These let
-- admin.html create signed preview/download URLs and remove files with the
-- plain anon-key client, gated server-side by the verified admin identity.
drop policy if exists "admins can read all storage objects" on storage.objects;
create policy "admins can read all storage objects"
  on storage.objects for select
  to authenticated
  using (public.is_admin());

drop policy if exists "admins can delete storage objects" on storage.objects;
create policy "admins can delete storage objects"
  on storage.objects for delete
  to authenticated
  using (public.is_admin());

-- Internal helper: delete every own-folder storage object of one user from
-- the three app buckets (their folders are named by user id).
create or replace function public.admin_purge_user_files(p_user uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  delete from storage.objects
   where bucket_id in ('avatars', 'chat-media', 'ai-uploads')
     and ((storage.foldername(name))[1] = p_user::text or owner = p_user);
end;
$$;

-- ---- 12.2 admin_delete_user ---------------------------------------------------
create or replace function public.admin_delete_user(target_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_name text;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  if target_user_id = auth.uid() then
    raise exception 'You cannot delete the admin account' using errcode = '42501';
  end if;
  select email into v_email from auth.users where id = target_user_id;
  if lower(coalesce(v_email, '')) = 'amartyakushwaha30@gmail.com' then
    raise exception 'You cannot delete the admin account' using errcode = '42501';
  end if;
  select display_name into v_name from public.profiles where id = target_user_id;
  if v_name is null and v_email is null then
    raise exception 'user not found';
  end if;
  perform public.admin_purge_user_files(target_user_id);
  -- Cascades: auth.users -> profiles -> conversations/members/messages/
  -- contacts/blocks/reports/ghost memberships all clean up via FK cascades.
  delete from auth.users where id = target_user_id;
  perform public.admin_log(
    'delete_user', 'user', target_user_id,
    jsonb_build_object('email', v_email, 'display_name', v_name)
  );
  return jsonb_build_object('ok', true, 'user_id', target_user_id);
end;
$$;

-- ---- 12.3 admin_bulk_delete_guests ---------------------------------------------
-- One-click cleanup of guest accounts. older_than_hours = 0 deletes ALL guest
-- accounts; otherwise only guests created more than that many hours ago.
-- Registered users are never touched. The admin is a registered user, so the
-- admin account can never be hit by this.
create or replace function public.admin_bulk_delete_guests(
  older_than_hours int default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ids uuid[];
  v_count int := 0;
  v_id uuid;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(array_agg(id), '{}') into v_ids
    from public.profiles
   where is_guest
     and (older_than_hours <= 0
          or created_at < now() - make_interval(hours => older_than_hours));
  foreach v_id in array v_ids loop
    perform public.admin_purge_user_files(v_id);
  end loop;
  delete from auth.users where id = any (v_ids);
  get diagnostics v_count = row_count;
  perform public.admin_log(
    'bulk_delete_guests', 'user', null,
    jsonb_build_object('deleted', v_count, 'older_than_hours', older_than_hours)
  );
  return jsonb_build_object('ok', true, 'deleted', v_count);
end;
$$;

-- ---- 12.4 admin_list_conversations ----------------------------------------------
create or replace function public.admin_list_conversations(
  search_q text default ''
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
  select coalesce(jsonb_agg(row_to_json(t) order by t.last_message_at desc nulls last), '[]'::jsonb)
    into v_result
    from (
      select c.id,
             c.is_group,
             c.created_at,
             (select jsonb_agg(jsonb_build_object(
                        'id', p.id, 'display_name', p.display_name,
                        'username', p.username, 'email', u.email, 'is_guest', p.is_guest)
                      order by p.display_name)
                from public.conversation_members cm
                join public.profiles p on p.id = cm.user_id
                left join auth.users u on u.id = p.id
               where cm.conversation_id = c.id) as participants,
             (select count(*) from public.messages m where m.conversation_id = c.id) as message_count,
             (select max(m.created_at) from public.messages m where m.conversation_id = c.id) as last_message_at,
             (select left(m.body, 90) from public.messages m
               where m.conversation_id = c.id order by m.created_at desc limit 1) as last_message_preview
        from public.conversations c
       where v_q = '' or exists (
               select 1
                 from public.conversation_members cm2
                 join public.profiles p2 on p2.id = cm2.user_id
                 left join auth.users u2 on u2.id = p2.id
                where cm2.conversation_id = c.id
                  and (lower(p2.display_name) like '%' || v_q || '%'
                       or lower(coalesce(p2.username, '')) like '%' || v_q || '%'
                       or lower(coalesce(u2.email, '')) like '%' || v_q || '%'))
       order by last_message_at desc nulls last
       limit 200
    ) t;
  return v_result;
end;
$$;

-- ---- 12.5 admin_get_conversation_messages -----------------------------------------
create or replace function public.admin_get_conversation_messages(
  conv_id uuid,
  limit_n int default 100
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  perform public.admin_log('inspect_conversation', 'conversation', conv_id, '{}'::jsonb);
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at asc), '[]'::jsonb)
    into v_result
    from (
      select m.id, m.sender_id,
             p.display_name as sender_name, p.username as sender_username,
             m.body, m.created_at
        from public.messages m
        join public.profiles p on p.id = m.sender_id
       where m.conversation_id = conv_id
       order by m.created_at asc
       limit least(greatest(coalesce(limit_n, 100), 1), 500)
    ) t;
  return v_result;
end;
$$;

-- ---- 12.6 admin_delete_message ------------------------------------------------------
create or replace function public.admin_delete_message(msg_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_conv uuid;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  delete from public.messages where id = msg_id returning conversation_id into v_conv;
  if v_conv is null then raise exception 'message not found'; end if;
  perform public.admin_log(
    'delete_message', 'message', msg_id,
    jsonb_build_object('conversation_id', v_conv)
  );
  return jsonb_build_object('ok', true, 'message_id', msg_id);
end;
$$;

-- ---- 12.7 admin_delete_conversation ----------------------------------------------------
create or replace function public.admin_delete_conversation(conv_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_msgs int := 0;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  if not exists (select 1 from public.conversations where id = conv_id) then
    raise exception 'conversation not found';
  end if;
  select count(*) into v_msgs from public.messages where conversation_id = conv_id;
  delete from public.messages where conversation_id = conv_id;
  delete from public.conversation_members where conversation_id = conv_id;
  delete from public.conversations where id = conv_id;
  perform public.admin_log(
    'delete_conversation', 'conversation', conv_id,
    jsonb_build_object('messages_deleted', v_msgs)
  );
  return jsonb_build_object('ok', true, 'conversation_id', conv_id, 'messages_deleted', v_msgs);
end;
$$;

-- ---- 12.8 admin_get_ghost_room_messages ---------------------------------------------------
create or replace function public.admin_get_ghost_room_messages(room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room_id uuid := room_id;
  v_result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  perform public.admin_log('inspect_ghost_room', 'ghost_room', v_room_id, '{}'::jsonb);
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at asc), '[]'::jsonb)
    into v_result
    from (
      select m.id, m.sender_id,
             gm.ghost_name,
             p.display_name as sender_name, p.username as sender_username,
             m.body, m.created_at
        from public.ghost_messages m
        join public.profiles p on p.id = m.sender_id
        left join public.ghost_members gm
          on gm.room_id = m.room_id and gm.user_id = m.sender_id
       where m.room_id = v_room_id
       order by m.created_at asc
       limit 500
    ) t;
  return v_result;
end;
$$;

-- ---- 12.9 admin_delete_ghost_message ---------------------------------------------------------
create or replace function public.admin_delete_ghost_message(msg_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room uuid;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  delete from public.ghost_messages where id = msg_id returning room_id into v_room;
  if v_room is null then raise exception 'message not found'; end if;
  perform public.admin_log(
    'delete_ghost_message', 'ghost_message', msg_id,
    jsonb_build_object('room_id', v_room)
  );
  return jsonb_build_object('ok', true, 'message_id', msg_id);
end;
$$;

-- ---- 12.10 admin_list_storage_files --------------------------------------------------------------
create or replace function public.admin_list_storage_files(
  bucket_filter text default 'all'
)
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_files jsonb;
  v_totals jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb)
    into v_files
    from (
      select o.id, o.bucket_id, o.name, o.owner,
             coalesce((o.metadata ->> 'size')::bigint, 0) as size_bytes,
             o.metadata ->> 'mimetype' as mime_type,
             o.created_at
        from storage.objects o
       where o.bucket_id in ('chat-media', 'avatars', 'ai-uploads')
         and (bucket_filter = 'all' or o.bucket_id = bucket_filter)
       order by o.created_at desc
       limit 500
    ) t;
  select coalesce(jsonb_agg(row_to_json(x) order by x.bucket_id), '[]'::jsonb)
    into v_totals
    from (
      select o.bucket_id,
             count(*) as file_count,
             coalesce(sum(coalesce((o.metadata ->> 'size')::bigint, 0)), 0) as total_bytes
        from storage.objects o
       where o.bucket_id in ('chat-media', 'avatars', 'ai-uploads')
       group by o.bucket_id
    ) x;
  return jsonb_build_object('files', v_files, 'totals', v_totals);
end;
$$;

-- ---- 12.11 admin_delete_storage_file ------------------------------------------------------------------
create or replace function public.admin_delete_storage_file(
  bucket text,
  object_name text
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
  delete from storage.objects where bucket_id = bucket and name = object_name;
  if not found then raise exception 'file not found'; end if;
  perform public.admin_log(
    'delete_storage_file', 'storage_file', null,
    jsonb_build_object('bucket', bucket, 'name', object_name)
  );
  return jsonb_build_object('ok', true, 'bucket', bucket, 'name', object_name);
end;
$$;

-- ============================================================================
-- End of Part 12.
-- ============================================================================

-- Part 12b — APPLIED 10 Dec 2026 — storage-deletion fix (see supabase/part12b.sql).
-- Supabase blocks direct DELETE on storage.objects from SQL (storage.protect_delete),
-- so file removal goes through the Storage API from admin.html; the RPCs return
-- the file lists / guest ids the client needs and keep the audit log complete.
-- ============================================================================
-- Part 12b — SynQ Admin Panel: storage-deletion fix.
-- Supabase blocks direct DELETE on storage.objects from SQL
-- (storage.protect_delete: "Direct deletion from storage tables is not
-- allowed. Use the Storage API instead."). So file removal now happens
-- through the Storage API from admin.html — authorized by the Part 12 admin
-- DELETE policy on storage.objects — and the RPCs below return the file
-- lists / ids the client needs and keep the audit log complete.
-- Idempotent: safe to re-run.
-- ============================================================================

-- The old purge helper deleted storage rows from SQL: drop it.
drop function if exists public.admin_purge_user_files(uuid);

-- ---------------------------------------------------------------------------
-- admin_delete_user v2: no storage SQL. Returns the user's file list so the
-- client can remove those objects through the Storage API.
-- ---------------------------------------------------------------------------
create or replace function public.admin_delete_user(target_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_name text;
  v_files jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  if target_user_id = auth.uid() then
    raise exception 'You cannot delete the admin account' using errcode = '42501';
  end if;
  select email into v_email from auth.users where id = target_user_id;
  if lower(coalesce(v_email, '')) = 'amartyakushwaha30@gmail.com' then
    raise exception 'You cannot delete the admin account' using errcode = '42501';
  end if;
  select display_name into v_name from public.profiles where id = target_user_id;
  if v_name is null and v_email is null then
    raise exception 'user not found';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('bucket_id', bucket_id, 'name', name)), '[]'::jsonb)
    into v_files
    from storage.objects
   where bucket_id in ('avatars', 'chat-media', 'ai-uploads')
     and ((storage.foldername(name))[1] = target_user_id::text or owner = target_user_id);
  delete from auth.users where id = target_user_id;
  perform public.admin_log(
    'delete_user', 'user', target_user_id,
    jsonb_build_object('email', v_email, 'display_name', v_name)
  );
  return jsonb_build_object('ok', true, 'user_id', target_user_id, 'files', v_files);
end;
$$;

-- ---------------------------------------------------------------------------
-- admin_bulk_delete_guests v2: no storage SQL. Returns the deleted guest ids
-- so the client can remove their objects through the Storage API.
-- ---------------------------------------------------------------------------
create or replace function public.admin_bulk_delete_guests(
  older_than_hours int default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ids uuid[];
  v_count int := 0;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  select coalesce(array_agg(id), '{}') into v_ids
    from public.profiles
   where is_guest
     and (older_than_hours <= 0
          or created_at < now() - make_interval(hours => older_than_hours));
  delete from auth.users where id = any (v_ids);
  get diagnostics v_count = row_count;
  perform public.admin_log(
    'bulk_delete_guests', 'user', null,
    jsonb_build_object('deleted', v_count, 'older_than_hours', older_than_hours)
  );
  return jsonb_build_object(
    'ok', true, 'deleted', v_count,
    'guest_ids', (select coalesce(jsonb_agg(x), '[]'::jsonb) from unnest(v_ids) as x)
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- admin_delete_storage_file v2: audit-log entry only. The client removes the
-- object through the Storage API first, then calls this RPC to record it.
-- ---------------------------------------------------------------------------
create or replace function public.admin_delete_storage_file(
  bucket text,
  object_name text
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
  perform public.admin_log(
    'delete_storage_file', 'storage_file', null,
    jsonb_build_object('bucket', bucket, 'name', object_name)
  );
  return jsonb_build_object('ok', true, 'bucket', bucket, 'name', object_name);
end;
$$;

-- Part 13 — APPLIED 10 Dec 2026 — 6-hour Trash Bin for server files (see supabase/part13.sql).
-- Private admin-trash bucket + admin_file_trash table + trash/restore/purge RPCs;
-- expiry purge wired into admin_get_stats / admin_list_storage_files / admin_list_trash_files,
-- pg_cron schedule attempted every 15 min, admin.html sweeps objects via the Storage API.
-- ============================================================================
-- Part 13 — SynQ Admin Panel: 6-hour Trash Bin for server files + purge.
-- Deleting a file in Server Files now MOVES it (client-side, through the
-- Storage API) into the private `admin-trash` bucket and records it here.
-- The admin can preview, restore or purge it for 6 hours; after that it is
-- permanently purged. Every RPC is SECURITY DEFINER and admin-gated with
-- the 42501 'Forbidden' rule. No service_role key is used anywhere.
-- Idempotent: safe to re-run.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Private trash bucket (never public; only the admin can touch it)
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('admin-trash', 'admin-trash', false)
on conflict (id) do nothing;

-- ---------------------------------------------------------------------------
-- Trash records
-- ---------------------------------------------------------------------------
create table if not exists public.admin_file_trash (
  id              uuid primary key default gen_random_uuid(),
  original_bucket text not null,
  original_path   text not null,
  trash_path      text not null,
  file_name       text not null,
  mime_type       text,
  size_bytes      bigint not null default 0,
  owner_id        uuid,
  deleted_by      text,
  deleted_at      timestamptz not null default now(),
  expires_at      timestamptz not null default (now() + interval '6 hours')
);

alter table public.admin_file_trash enable row level security;

drop policy if exists "trash admin all" on public.admin_file_trash;
create policy "trash admin all" on public.admin_file_trash
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

grant select, insert, update, delete on public.admin_file_trash to authenticated;

-- Storage policies for the trash bucket: admin only, every operation.
drop policy if exists "admin-trash admin select" on storage.objects;
create policy "admin-trash admin select" on storage.objects
  for select to authenticated
  using (bucket_id = 'admin-trash' and public.is_admin());
drop policy if exists "admin-trash admin insert" on storage.objects;
create policy "admin-trash admin insert" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'admin-trash' and public.is_admin());
drop policy if exists "admin-trash admin update" on storage.objects;
create policy "admin-trash admin update" on storage.objects
  for update to authenticated
  using (bucket_id = 'admin-trash' and public.is_admin());
drop policy if exists "admin-trash admin delete" on storage.objects;
create policy "admin-trash admin delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'admin-trash' and public.is_admin());

-- ---------------------------------------------------------------------------
-- admin_purge_expired_trash: permanently drops expired trash ROWS and
-- returns their trash paths so the caller (admin.html) can remove the
-- objects through the Storage API (SQL cannot delete storage.objects —
-- storage.protect_delete). Also callable from pg_cron / SQL editor:
-- server-side contexts (postgres session, no user JWT) are allowed;
-- any signed-in non-admin is rejected with 42501.
-- ---------------------------------------------------------------------------
create or replace function public.admin_purge_expired_trash()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_paths jsonb;
  v_count int := 0;
begin
  if not public.is_admin() and session_user not in ('postgres', 'supabase_admin') then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  with gone as (
    delete from public.admin_file_trash
     where expires_at <= now()
     returning trash_path
  )
  select coalesce(jsonb_agg(jsonb_build_object('bucket_id', 'admin-trash', 'name', trash_path)), '[]'::jsonb), count(*)
    into v_paths, v_count
    from gone;
  if v_count > 0 and public.is_admin() then
    perform public.admin_log(
      'purge_expired_trash', 'storage_trash', null,
      jsonb_build_object('purged', v_count)
    );
  end if;
  return jsonb_build_object('ok', true, 'purged', v_count, 'files', coalesce(v_paths, '[]'::jsonb));
end;
$$;

-- ---------------------------------------------------------------------------
-- admin_trash_file: record a file that admin.html has just copied into the
-- admin-trash bucket. Audit-logged.
-- ---------------------------------------------------------------------------
create or replace function public.admin_trash_file(
  p_bucket text,
  p_path text,
  p_trash_path text,
  p_file_name text,
  p_mime text,
  p_size bigint,
  p_owner uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  insert into public.admin_file_trash
    (original_bucket, original_path, trash_path, file_name, mime_type, size_bytes, owner_id, deleted_by)
  values
    (p_bucket, p_path, p_trash_path, p_file_name, p_mime, coalesce(p_size, 0), p_owner,
     lower(coalesce(auth.jwt() ->> 'email', '')))
  returning id into v_id;
  perform public.admin_log(
    'trash_file', 'storage_file', null,
    jsonb_build_object('bucket', p_bucket, 'name', p_path, 'trash_path', p_trash_path, 'trash_id', v_id)
  );
  return jsonb_build_object('ok', true, 'trash_id', v_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- admin_list_trash_files: everything currently in the recovery bin.
-- Runs the expiry purge first, as specified.
-- ---------------------------------------------------------------------------
create or replace function public.admin_list_trash_files()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_out jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  perform public.admin_purge_expired_trash();
  select coalesce(jsonb_agg(row_to_json(x) order by x.deleted_at desc), '[]'::jsonb)
    into v_out
    from (
      select id, original_bucket, original_path, trash_path, file_name,
             mime_type, size_bytes, owner_id, deleted_by, deleted_at, expires_at
        from public.admin_file_trash
    ) x;
  return v_out;
end;
$$;

-- ---------------------------------------------------------------------------
-- admin_restore_file: drop the trash record after admin.html has moved the
-- object back to its original bucket/path. Audit-logged.
-- ---------------------------------------------------------------------------
create or replace function public.admin_restore_file(p_trash_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.admin_file_trash%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  delete from public.admin_file_trash where id = p_trash_id returning * into v_row;
  if v_row.id is null then
    raise exception 'trash entry not found';
  end if;
  perform public.admin_log(
    'restore_file', 'storage_file', null,
    jsonb_build_object('bucket', v_row.original_bucket, 'name', v_row.original_path, 'trash_id', p_trash_id)
  );
  return jsonb_build_object('ok', true, 'bucket', v_row.original_bucket, 'name', v_row.original_path);
end;
$$;

-- ---------------------------------------------------------------------------
-- admin_purge_trash_file: drop the trash record after admin.html has
-- removed the object from the trash bucket (Delete Forever). Audit-logged.
-- ---------------------------------------------------------------------------
create or replace function public.admin_purge_trash_file(p_trash_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.admin_file_trash%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  delete from public.admin_file_trash where id = p_trash_id returning * into v_row;
  if v_row.id is null then
    raise exception 'trash entry not found';
  end if;
  perform public.admin_log(
    'purge_trash_file', 'storage_file', null,
    jsonb_build_object('bucket', v_row.original_bucket, 'name', v_row.original_path, 'trash_path', v_row.trash_path)
  );
  return jsonb_build_object('ok', true);
end;
$$;

-- ---------------------------------------------------------------------------
-- Wire the expiry purge into the existing read RPCs (brief requirement):
-- admin_get_stats and admin_list_storage_files purge expired trash first.
-- Both are recreated WITHOUT the stable marker because they now call a
-- data-modifying function.
-- ---------------------------------------------------------------------------
create or replace function public.admin_get_stats()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  perform public.admin_purge_expired_trash();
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

create or replace function public.admin_list_storage_files(
  bucket_filter text default 'all'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_files jsonb;
  v_totals jsonb;
begin
  if not public.is_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  perform public.admin_purge_expired_trash();
  select coalesce(jsonb_agg(row_to_json(f) order by f.created_at desc), '[]'::jsonb)
    into v_files
    from (
      select id, bucket_id, name, owner,
             (metadata ->> 'size')::bigint as size_bytes,
             metadata ->> 'mimetype' as mime_type,
             created_at
        from storage.objects
       where bucket_id in ('chat-media', 'avatars', 'ai-uploads')
         and (bucket_filter = 'all' or bucket_filter is null or bucket_id = bucket_filter)
       order by created_at desc
       limit 500
    ) f;
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb)
    into v_totals
    from (
      select bucket_id, count(*) as file_count,
             coalesce(sum((metadata ->> 'size')::bigint), 0) as total_bytes
        from storage.objects
       where bucket_id in ('chat-media', 'avatars', 'ai-uploads')
       group by bucket_id
    ) t;
  return jsonb_build_object('files', v_files, 'totals', v_totals);
end;
$$;

-- ---------------------------------------------------------------------------
-- Automatic purge schedule: pg_cron every 15 minutes when available.
-- Failure to schedule (extension not enabled) is non-fatal: admin.html also
-- purges on every panel load, and the list/stats RPCs purge on every call.
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    create extension if not exists pg_cron;
  exception when others then
    raise notice 'pg_cron extension not enabled here; client-side purge stays active';
  end;
  begin
    if exists (select 1 from pg_extension where extname = 'pg_cron') then
      perform cron.schedule(
        'synq-purge-expired-trash',
        '*/15 * * * *',
        'select public.admin_purge_expired_trash();'
      );
    end if;
  exception when others then
    raise notice 'pg_cron schedule skipped: %', sqlerrm;
  end;
end;
$$;

-- ============================================================================
-- PART 14 — Official rooms, AI bots, abuse filter, gender-locked rooms
-- (live-apply status recorded in the header of supabase/part14.sql run)
-- ============================================================================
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

-- ============================================================================
-- PART 14b — post_bot_replies RPC (bot replies without service-role key)
-- ============================================================================
-- ============================================================================
-- PART 14b — Bot replies WITHOUT the service-role key.
-- The Vercel room-bot route now only *generates* reply text (NVIDIA) after
-- verifying the caller's JWT and reading with the caller's own permissions.
-- Posting the replies happens through this SECURITY DEFINER RPC, called by
-- the human sender's own client, so no service_role key is needed anywhere
-- outside Supabase itself.
-- ============================================================================

create or replace function public.post_bot_replies(
  p_room_id uuid,
  p_trigger_message_id uuid,
  p_replies jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_room public.ghost_rooms;
  v_trigger public.ghost_messages;
  v_item jsonb;
  v_bot_id uuid;
  v_body text;
  v_bot_name text;
  v_count int := 0;
begin
  if auth.uid() is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if public.i_am_banned() then
    raise exception 'banned users cannot trigger bot replies' using errcode = '42501';
  end if;

  select * into v_room from public.ghost_rooms where id = p_room_id;
  if v_room.id is null or not coalesce(v_room.is_official, false) then
    return jsonb_build_object('ok', false, 'reason', 'not_official');
  end if;

  select * into v_trigger from public.ghost_messages
   where id = p_trigger_message_id and room_id = p_room_id;
  if v_trigger.id is null then
    return jsonb_build_object('ok', false, 'reason', 'trigger_not_found');
  end if;
  /* Only the human who sent the trigger message may post its bot replies. */
  if v_trigger.sender_id <> auth.uid() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  if exists (select 1 from public.profiles where id = v_trigger.sender_id and is_bot) then
    return jsonb_build_object('ok', false, 'reason', 'trigger_is_bot');
  end if;

  /* Idempotency / anti-loop: if any bot already replied after the trigger,
     do nothing. */
  if exists (
    select 1 from public.ghost_messages gm
    join public.profiles bp on bp.id = gm.sender_id and bp.is_bot
    where gm.room_id = p_room_id and gm.created_at > v_trigger.created_at
  ) then
    return jsonb_build_object('ok', false, 'reason', 'already_replied');
  end if;

  if p_replies is null or jsonb_typeof(p_replies) <> 'array'
     or jsonb_array_length(p_replies) < 1 or jsonb_array_length(p_replies) > 2 then
    return jsonb_build_object('ok', false, 'reason', 'bad_replies');
  end if;

  for v_item in select * from jsonb_array_elements(p_replies) loop
    v_bot_id := (v_item ->> 'bot_id')::uuid;
    v_body := left(coalesce(v_item ->> 'body', ''), 280);
    if v_bot_id is null or length(trim(v_body)) = 0 then continue; end if;
    /* The named bot must be a real bot AND a member of this room. */
    select gm.ghost_name into v_bot_name
      from public.ghost_members gm
      join public.profiles bp on bp.id = gm.user_id and bp.is_bot
     where gm.room_id = p_room_id and gm.user_id = v_bot_id;
    if v_bot_name is null then continue; end if;
    insert into public.ghost_messages (room_id, sender_id, sender_name, body)
    values (p_room_id, v_bot_id, v_bot_name, v_body);
    v_count := v_count + 1;
  end loop;

  return jsonb_build_object('ok', true, 'inserted', v_count);
end;
$$;

revoke all on function public.post_bot_replies(uuid, uuid, jsonb) from public;
grant execute on function public.post_bot_replies(uuid, uuid, jsonb) to authenticated;

-- ============================================================================
-- PART 13b — Trash Restore fix (admin storage INSERT/UPDATE policies)
-- ============================================================================
-- ============================================================================
-- PART 13b — Trash Restore fix.
-- Restoring a file re-uploads it into the ORIGINAL bucket under the original
-- owner's folder path, using the admin's session. The bucket policies only
-- let users write inside their own folder, so Restore failed with an RLS
-- violation. Part 12 gave admins storage SELECT + DELETE; this adds the
-- matching INSERT + UPDATE policies, gated by the same public.is_admin().
-- ============================================================================

drop policy if exists "admins can insert storage objects" on storage.objects;
create policy "admins can insert storage objects"
  on storage.objects for insert to authenticated
  with check (public.is_admin());

drop policy if exists "admins can update storage objects" on storage.objects;
create policy "admins can update storage objects"
  on storage.objects for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());
