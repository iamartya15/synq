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
