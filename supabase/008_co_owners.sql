-- Studios can have any number of owners.
-- Owners of a studio = profiles with studio_id = that studio and role 'owner' (or 'franchise' for Ilse's own studio).
-- A co-owner registers against an existing studio as 'pending_owner'; any current owner approves (-> 'owner') or declines.

create or replace function public.owns_studio(s uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.profiles where id = auth.uid() and studio_id = s and role in ('owner','franchise')) $$;

drop policy if exists studios_owner_update on public.studios;
create policy studios_owner_update on public.studios for update using (public.owns_studio(id)) with check (public.owns_studio(id));

drop policy if exists studios_read on public.studios;
create policy studios_read on public.studios for select to authenticated
  using (status = 'active' or public.owns_studio(id) or public.my_role() = 'franchise');

drop policy if exists profiles_owner_members on public.profiles;
create policy profiles_owner_members on public.profiles for select using (
  public.my_role() = 'owner' and (
    studio_id = public.my_studio()
    or exists (select 1 from public.bookings b where b.user_id = profiles.id and b.studio_id = public.my_studio())
    or (profiles.role in ('owner','franchise') and profiles.studio_id is not null)));

-- registration: new branch for co-owners
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare m jsonb := coalesce(new.raw_user_meta_data,'{}'::jsonb); sid uuid; pk uuid; uname text; fid text;
begin
  uname := lower(regexp_replace(split_part(new.email,'@',1),'[^a-z0-9._]','','gi')) || '-' || substr(new.id::text,1,4);

  if exists (select 1 from private.franchise_admins f where f.id_number = nullif(m->>'id_number','')
             and (f.claimed_by is not null or coalesce(m->>'signup_as','') <> 'owner'
                  or lower(trim(f.name)) <> lower(trim(coalesce(m->>'name','')))
                  or lower(trim(f.surname)) <> lower(trim(coalesce(m->>'surname',''))))) then
    raise exception 'An account with this ID number already exists.';
  end if;

  if m->>'signup_as' = 'coowner' then
    sid := nullif(m->>'studio_id','')::uuid;
    if sid is null or not exists (select 1 from public.studios where id = sid and status = 'active') then
      raise exception 'Please choose one of the listed studios';
    end if;
    insert into public.profiles (id, role, studio_id, name, surname, username, email, phone, id_number, popia_at)
    values (new.id, 'pending_owner', sid, coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz);
    insert into public.alerts (studio_id, body)
    values (sid, 'Co-owner request: ' || coalesce(m->>'name','') || ' ' || coalesce(m->>'surname','') || '. Approve or decline under Studio settings.');
    return new;
  end if;

  if m->>'signup_as' = 'owner' then
    select id_number into fid from private.franchise_admins
     where id_number = nullif(m->>'id_number','') and claimed_by is null
       and lower(trim(name)) = lower(trim(m->>'name')) and lower(trim(surname)) = lower(trim(m->>'surname'))
     for update;
    insert into public.profiles (id, role, name, surname, username, email, phone, id_number, popia_at)
    values (new.id, case when fid is not null then 'franchise' else 'owner' end,
            coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz);
    insert into public.studios (name, town, address, contact_phone, spots, closed_days, status, owner_id)
    values (coalesce(nullif(m->>'studio_name',''),'New studio'), coalesce(m->>'studio_town',''), m->>'studio_address',
            m->>'studio_phone', greatest(1, least(150, coalesce((m->>'spots')::int, 10))),
            coalesce((select array_agg(x::int) from jsonb_array_elements_text(m->'closed_days') x), '{0}'),
            'active', new.id)
    returning id into sid;
    update public.profiles set studio_id = sid where id = new.id;
    if fid is not null then
      update private.franchise_admins set claimed_by = new.id, claimed_at = now() where id_number = fid;
    end if;
    return new;
  end if;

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
  return new;
end $$;

-- role/studio changes made by the co-owner functions below are allowed through the profile guard
create or replace function public.guard_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.my_role() = 'franchise' or current_setting('ja.coowner_change', true) = '1' then return new; end if;
  if new.role is distinct from old.role or new.studio_id is distinct from old.studio_id
     or new.id_number is distinct from old.id_number or new.popia_at is distinct from old.popia_at
     or new.waiver_at is distinct from old.waiver_at or new.member_since is distinct from old.member_since then
    raise exception 'These details can only be changed by the franchise';
  end if;
  return new;
end $$;

create or replace function public.guard_studio() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.my_role() = 'franchise' or current_setting('ja.coowner_change', true) = '1' then return new; end if;
  if new.status is distinct from old.status or new.owner_id is distinct from old.owner_id then
    raise exception 'Only the franchise can change this';
  end if;
  return new;
end $$;

-- approve / decline / remove co-owners (any current owner of the studio)
create or replace function public.approve_coowner(p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare t public.profiles;
begin
  select * into t from public.profiles where id = p_user for update;
  if t is null or t.role <> 'pending_owner' or not public.owns_studio(t.studio_id) then raise exception 'Not allowed'; end if;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set role = 'owner' where id = p_user;
  perform set_config('ja.coowner_change','',true);
  perform private.notify(p_user, 'You''re in', 'You are now a co-owner of ' || (select name from public.studios where id = t.studio_id) || '. Open the app to get started.');
end $$;

create or replace function public.remove_coowner(p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare t public.profiles; s public.studios; left_ uuid;
begin
  select * into t from public.profiles where id = p_user for update;
  if t is null or t.role not in ('owner','pending_owner') or not public.owns_studio(t.studio_id) then raise exception 'Not allowed'; end if;
  if t.role = 'owner' then
    select id into left_ from public.profiles where studio_id = t.studio_id and role in ('owner','franchise') and id <> p_user limit 1;
    if left_ is null then raise exception 'A studio needs at least one owner'; end if;
  end if;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set role = 'pending_owner', studio_id = null where id = p_user;
  select * into s from public.studios where id = t.studio_id;
  if s.owner_id = p_user then update public.studios set owner_id = left_ where id = s.id; end if;
  perform set_config('ja.coowner_change','',true);
end $$;

revoke all on function public.approve_coowner(uuid), public.remove_coowner(uuid) from public, anon;
grant execute on function public.approve_coowner(uuid), public.remove_coowner(uuid) to authenticated;

-- studio messages go to every owner of the studio
create or replace function private.on_alert() returns trigger
language plpgsql security definer set search_path = private, public as $$
declare sn text; o uuid;
begin
  select name into sn from public.studios where id = new.studio_id;
  for o in select id from public.profiles where studio_id = new.studio_id and role in ('owner','franchise') loop
    perform private.notify(o, sn, new.body);
  end loop;
  return new;
end $$;

create or replace function private.on_studio_hours_changed() returns trigger
language plpgsql security definer set search_path = private, public as $$
begin
  if new.timetable is distinct from old.timetable then
    update public.bookings b set status = 'cancelled', cancelled_at = now(), cancelled_by = coalesce(auth.uid(), new.owner_id)
     where b.studio_id = new.id and b.status = 'booked'
       and (b.class_date + make_interval(mins => b.start_min)) > (now() at time zone 'Africa/Johannesburg')
       and not public.class_offered(new, b.class_date, b.start_min);
  end if;
  return new;
end $$;

create or replace function private.send_tomorrow_summaries() returns void
language plpgsql security definer set search_path = private, public as $$
declare r record; tm date := ((now() at time zone 'Africa/Johannesburg')::date + 1);
begin
  for r in select bk.user_id, string_agg(public.hhmm(bk.start_min) || ' at ' || s.name, ', ' order by bk.start_min) as list
           from public.bookings bk join public.studios s on s.id = bk.studio_id
           where bk.status = 'booked' and bk.class_date = tm group by bk.user_id loop
    perform private.notify(r.user_id, 'Tomorrow''s class', 'You''re booked for ' || r.list || '.');
  end loop;
  for r in select o.id as owner_id, x.n, x.classes, x.first
           from (select bk.studio_id, count(*) as n, count(distinct bk.start_min) as classes, min(bk.start_min) as first
                   from public.bookings bk where bk.status = 'booked' and bk.class_date = tm group by bk.studio_id) x
           join public.profiles o on o.studio_id = x.studio_id and o.role in ('owner','franchise') loop
    perform private.notify(r.owner_id, 'Tomorrow at your studio',
      r.n || ' booking' || case when r.n = 1 then '' else 's' end || ' across ' || r.classes || ' class' || case when r.classes = 1 then '' else 'es' end ||
      ', first at ' || public.hhmm(r.first) || '.');
  end loop;
end $$;
