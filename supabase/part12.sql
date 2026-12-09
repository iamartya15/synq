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
