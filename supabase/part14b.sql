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
