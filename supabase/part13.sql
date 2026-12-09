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
