-- Applied to project ivmsvsycqphamlpnrecq on 2026-12-18 (migration "owner_registration_and_approval").
-- Owners register their studio from the sign-up page; the studio stays "pending" until the franchise approves it.

alter table public.studios
  add column status text not null default 'active' check (status in ('pending','active','rejected')),
  add column address text,
  add column contact_phone text;

alter table public.profiles drop constraint profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('franchise','owner','pending_owner','attendee'));

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare m jsonb := coalesce(new.raw_user_meta_data,'{}'::jsonb); sid uuid; pk uuid; uname text;
begin
  uname := lower(regexp_replace(split_part(new.email,'@',1),'[^a-z0-9._]','','gi')) || '-' || substr(new.id::text,1,4);
  if m->>'signup_as' = 'owner' then
    insert into public.profiles (id, role, name, surname, username, email, phone, id_number, popia_at)
    values (new.id, 'pending_owner', coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz);
    insert into public.studios (name, town, address, contact_phone, spots, closed_days, status, owner_id)
    values (coalesce(nullif(m->>'studio_name',''),'New studio'), coalesce(m->>'studio_town',''), m->>'studio_address',
            m->>'studio_phone', greatest(1, least(40, coalesce((m->>'spots')::int, 10))),
            coalesce((select array_agg(x::int) from jsonb_array_elements_text(m->'closed_days') x), '{0}'),
            'pending', new.id)
    returning id into sid;
    update public.profiles set studio_id = sid where id = new.id;
  elsif m->>'signup_as' = 'franchise' then
    insert into public.profiles (id, role, name, surname, username, email, phone)
    values (new.id, 'attendee', coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email, m->>'phone');
  else
    sid := nullif(m->>'studio_id','')::uuid;
    if sid is null or not exists (select 1 from public.studios where id = sid and status = 'active') then
      raise exception 'Please choose one of the listed studios';
    end if;
    select id into pk from public.packs where id = nullif(m->>'pack_id','')::uuid and studio_id = sid and active;
    insert into public.profiles (id, role, studio_id, name, surname, username, email, phone, id_number,
                                 popia_at, waiver_version, waiver_at, pack_id)
    values (new.id, 'attendee', sid, coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz,
            (m->>'waiver_version')::int, (m->>'waiver_at')::timestamptz, pk);
    insert into public.health_updates (user_id, body, is_original)
    values (new.id, coalesce(nullif(trim(m->>'health'),''),'None'), true);
  end if;
  return new;
end $$;

create or replace function public.guard_studio() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.my_role() = 'franchise' then return new; end if;
  if new.status is distinct from old.status or new.owner_id is distinct from old.owner_id then
    raise exception 'Only the franchise can change this';
  end if;
  return new;
end $$;
create trigger guard_studio before update on public.studios
  for each row execute function public.guard_studio();

create or replace function public.approve_studio(p_studio uuid) returns void
language plpgsql security definer set search_path = public as $$
declare o uuid;
begin
  if public.my_role() <> 'franchise' then raise exception 'Only the franchise can approve studios'; end if;
  update public.studios set status = 'active' where id = p_studio returning owner_id into o;
  if o is null then raise exception 'Studio not found'; end if;
  update public.profiles set role = 'owner', studio_id = p_studio where id = o;
end $$;

create or replace function public.reject_studio(p_studio uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.my_role() <> 'franchise' then raise exception 'Only the franchise can reject studios'; end if;
  update public.studios set status = 'rejected' where id = p_studio;
end $$;

create or replace function public.set_member_pack(p_user uuid, p_pack uuid) returns void
language plpgsql security definer set search_path = public as $$
declare s uuid;
begin
  select studio_id into s from public.profiles where id = p_user and role = 'attendee';
  if s is null or not public.owns_studio(s) then raise exception 'Not your member'; end if;
  if p_pack is not null and not exists (select 1 from public.packs where id = p_pack and studio_id = s) then raise exception 'Pack not offered by your studio'; end if;
  update public.profiles set pack_id = p_pack where id = p_user;
end $$;

drop policy studios_read on public.studios;
create policy studios_read on public.studios for select
  using (status = 'active' or owner_id = auth.uid() or public.my_role() = 'franchise');

revoke execute on function public.approve_studio(uuid), public.reject_studio(uuid), public.set_member_pack(uuid,uuid),
  public.guard_studio(), public.handle_new_user() from public, anon;
revoke execute on function public.guard_studio() from authenticated;
grant execute on function public.approve_studio(uuid), public.reject_studio(uuid), public.set_member_pack(uuid,uuid) to authenticated;
