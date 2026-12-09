-- ============================================================================
-- PART 10 — SynQ 2.1: privacy (public/private + phone), saved contacts,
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
