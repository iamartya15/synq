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
