-- PART 10b — set_disappearing RPC (companion to Part 10, SynQ 2.1).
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
