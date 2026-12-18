-- Applied 2026-12-18 (migration "signup_can_list_studios").
-- Fix: the registration form (signed out) could not list studios, because the studios read rule called my_role(),
-- which signed-out visitors may not execute. Signed-out visitors now have their own rule: live studios only.
drop policy studios_read on public.studios;
create policy studios_read_public on public.studios for select to anon using (status = 'active');
create policy studios_read on public.studios for select to authenticated
  using (status = 'active' or owner_id = auth.uid() or public.my_role() = 'franchise');
drop policy studios_franchise_all on public.studios;
create policy studios_franchise_all on public.studios for all to authenticated
  using (public.my_role() = 'franchise') with check (public.my_role() = 'franchise');
drop policy packs_owner_write on public.packs;
create policy packs_owner_write on public.packs for all to authenticated
  using (public.owns_studio(studio_id)) with check (public.owns_studio(studio_id));
