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
