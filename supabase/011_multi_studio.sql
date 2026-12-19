-- One person, one account, many studios.
-- public.studio_staff links a person to each studio they own or coach at (active or pending approval).
-- profiles.studio_id is the studio the person currently has selected (switch_studio changes it).
-- Access is checked per studio through studio_staff, never through the person's overall role.

create table if not exists public.studio_staff (
  studio_id uuid not null references public.studios(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null check (role in ('owner','coach')),
  status text not null default 'pending' check (status in ('pending','active')),
  created_at timestamptz not null default now(),
  primary key (studio_id, user_id)
);
create index if not exists studio_staff_user on public.studio_staff(user_id);
alter table public.studio_staff enable row level security;

insert into public.studio_staff (studio_id, user_id, role, status)
select studio_id, id,
       case when role in ('coach','pending_coach') then 'coach' else 'owner' end,
       case when role like 'pending%' then 'pending' else 'active' end
from public.profiles
where studio_id is not null and role in ('owner','franchise','coach','pending_owner','pending_coach')
on conflict do nothing;

create or replace function public.owns_studio(s uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.studio_staff where studio_id = s and user_id = auth.uid() and role = 'owner' and status = 'active') $$;

create or replace function public.coaches_at(s uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.studio_staff where studio_id = s and user_id = auth.uid() and role = 'coach' and status = 'active') $$;

create or replace function public.staff_of(s uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.studio_staff where studio_id = s and user_id = auth.uid() and status = 'active') $$;

-- who can see which staff rows: your own, everyone at a studio you own, all for the franchise
create policy staff_read on public.studio_staff for select to authenticated
  using (user_id = auth.uid() or public.owns_studio(studio_id) or public.my_role() = 'franchise');

-- owners see: members of any studio they own, people who booked there, and all staff of their studios
drop policy if exists profiles_owner_members on public.profiles;
create policy profiles_owner_members on public.profiles for select to authenticated using (
  exists (select 1 from public.studio_staff me where me.user_id = auth.uid() and me.role = 'owner' and me.status = 'active' and (
            profiles.studio_id = me.studio_id
            or exists (select 1 from public.bookings b where b.user_id = profiles.id and b.studio_id = me.studio_id)
            or exists (select 1 from public.studio_staff x where x.user_id = profiles.id and x.studio_id = me.studio_id))));

-- keep profiles.role and the selected studio in step with studio_staff
create or replace function private.sync_staff(p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare p public.profiles; nr text; ns uuid;
begin
  select * into p from public.profiles where id = p_user;
  if p is null or p.role = 'attendee' then return; end if;
  if p.role <> 'franchise' then
    nr := case
      when exists (select 1 from public.studio_staff where user_id = p_user and status = 'active' and role = 'owner') then 'owner'
      when exists (select 1 from public.studio_staff where user_id = p_user and status = 'active' and role = 'coach') then 'coach'
      when exists (select 1 from public.studio_staff where user_id = p_user and role = 'coach')
           and not exists (select 1 from public.studio_staff where user_id = p_user and role = 'owner') then 'pending_coach'
      when p.role in ('coach','pending_coach') and not exists (select 1 from public.studio_staff where user_id = p_user) then 'pending_coach'
      else 'pending_owner' end;
  else nr := 'franchise'; end if;
  -- selected studio: keep it if still active there, else first active studio, else a pending one, else none
  select studio_id into ns from public.studio_staff where user_id = p_user and studio_id = p.studio_id and status = 'active';
  if ns is null then select studio_id into ns from public.studio_staff where user_id = p_user and status = 'active' order by created_at limit 1; end if;
  if ns is null then select studio_id into ns from public.studio_staff where user_id = p_user order by created_at limit 1; end if;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set role = nr, studio_id = ns where id = p_user and (role is distinct from nr or studio_id is distinct from ns);
  perform set_config('ja.coowner_change','',true);
end $$;

create or replace function private.studio_registered(p_studio uuid, p_user uuid) returns void
language plpgsql security definer set search_path = private, public as $$
declare st record; u record; f uuid;
begin
  select name, town into st from public.studios where id = p_studio;
  select name, surname into u from public.profiles where id = p_user;
  for f in select id from public.profiles where role = 'franchise' and id <> p_user loop
    perform private.notify(f, 'New studio registered', st.name || ' (' || coalesce(st.town,'') || ') · ' || u.name || ' ' || u.surname);
  end loop;
end $$;

-- the old "studio linked" trigger is replaced by explicit calls
create or replace function private.on_owner_linked() returns trigger
language plpgsql as $$ begin return new; end $$;

-- registration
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

  if m->>'signup_as' in ('coowner','coach') then
    sid := nullif(m->>'studio_id','')::uuid;
    if sid is null or not exists (select 1 from public.studios where id = sid and status = 'active') then
      raise exception 'Please choose one of the listed studios';
    end if;
    insert into public.profiles (id, role, studio_id, name, surname, username, email, phone, id_number, popia_at)
    values (new.id, case when m->>'signup_as' = 'coach' then 'pending_coach' else 'pending_owner' end, sid,
            coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz);
    insert into public.studio_staff (studio_id, user_id, role, status)
    values (sid, new.id, case when m->>'signup_as' = 'coach' then 'coach' else 'owner' end, 'pending');
    insert into public.alerts (studio_id, body)
    values (sid, case when m->>'signup_as' = 'coach' then 'Coach request: ' else 'Co-owner request: ' end
                 || coalesce(m->>'name','') || ' ' || coalesce(m->>'surname','') || '. Approve or decline under Studio settings.');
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
    insert into public.studio_staff (studio_id, user_id, role, status) values (sid, new.id, 'owner', 'active');
    update public.profiles set studio_id = sid where id = new.id;
    perform private.studio_registered(sid, new.id);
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

-- signed-in owners/coaches/franchise: add another studio, or ask to join one
create or replace function public.add_studio(p_name text, p_town text, p_address text, p_phone text, p_spots int) returns uuid
language plpgsql security definer set search_path = public, private as $$
declare me public.profiles; sid uuid;
begin
  select * into me from public.profiles where id = auth.uid();
  if me is null or me.role = 'attendee' then raise exception 'Only studio owners can add a studio'; end if;
  if coalesce(trim(p_name),'') = '' or coalesce(trim(p_town),'') = '' then raise exception 'Please enter the studio name and town'; end if;
  insert into public.studios (name, town, address, contact_phone, spots, status, owner_id)
  values (trim(p_name), trim(p_town), p_address, p_phone, greatest(1, least(150, coalesce(p_spots,10))), 'active', me.id)
  returning id into sid;
  insert into public.studio_staff (studio_id, user_id, role, status) values (sid, me.id, 'owner', 'active');
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set studio_id = sid where id = me.id;
  perform set_config('ja.coowner_change','',true);
  perform private.sync_staff(me.id);
  perform private.studio_registered(sid, me.id);
  return sid;
end $$;

create or replace function public.join_studio(p_studio uuid, p_role text) returns void
language plpgsql security definer set search_path = public, private as $$
declare me public.profiles;
begin
  select * into me from public.profiles where id = auth.uid();
  if me is null or me.role = 'attendee' then raise exception 'Only studio owners and coaches can do this'; end if;
  if p_role not in ('owner','coach') then raise exception 'Choose owner or coach'; end if;
  if not exists (select 1 from public.studios where id = p_studio and status = 'active') then raise exception 'Please choose one of the listed studios'; end if;
  if exists (select 1 from public.studio_staff where studio_id = p_studio and user_id = me.id) then raise exception 'You are already linked to this studio'; end if;
  insert into public.studio_staff (studio_id, user_id, role, status) values (p_studio, me.id, p_role, 'pending');
  insert into public.alerts (studio_id, body)
  values (p_studio, case when p_role = 'coach' then 'Coach request: ' else 'Co-owner request: ' end || me.name || ' ' || me.surname || '. Approve or decline under Studio settings.');
end $$;

create or replace function public.switch_studio(p_studio uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.studio_staff where studio_id = p_studio and user_id = auth.uid() and status = 'active') then raise exception 'Not allowed'; end if;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set studio_id = p_studio where id = auth.uid();
  perform set_config('ja.coowner_change','',true);
end $$;

-- approve / decline / remove, per studio
create or replace function public.approve_staff(p_studio uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare r public.studio_staff; sn text;
begin
  select * into r from public.studio_staff where studio_id = p_studio and user_id = p_user for update;
  if r is null or r.status <> 'pending' or not public.owns_studio(p_studio) then raise exception 'Not allowed'; end if;
  update public.studio_staff set status = 'active' where studio_id = p_studio and user_id = p_user;
  perform private.sync_staff(p_user);
  select name into sn from public.studios where id = p_studio;
  perform private.notify(p_user, 'You''re in', case when r.role = 'coach'
    then 'You are now a coach at ' || sn || '. Open the app to see the class lists.'
    else 'You are now a co-owner of ' || sn || '. Open the app to get started.' end);
end $$;

create or replace function public.remove_staff(p_studio uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare r public.studio_staff; left_ uuid;
begin
  select * into r from public.studio_staff where studio_id = p_studio and user_id = p_user for update;
  if r is null or not public.owns_studio(p_studio) then raise exception 'Not allowed'; end if;
  if r.role = 'owner' and r.status = 'active' then
    select user_id into left_ from public.studio_staff where studio_id = p_studio and role = 'owner' and status = 'active' and user_id <> p_user order by created_at limit 1;
    if left_ is null then raise exception 'A studio needs at least one owner'; end if;
  end if;
  delete from public.studio_staff where studio_id = p_studio and user_id = p_user;
  perform set_config('ja.coowner_change','1',true);
  update public.studios set owner_id = left_ where id = p_studio and owner_id = p_user;
  perform set_config('ja.coowner_change','',true);
  perform private.sync_staff(p_user);
end $$;

drop function if exists public.approve_coowner(uuid);
drop function if exists public.remove_coowner(uuid);
revoke all on function public.add_studio(text,text,text,text,int), public.join_studio(uuid,text), public.switch_studio(uuid),
  public.approve_staff(uuid,uuid), public.remove_staff(uuid,uuid), public.staff_of(uuid) from public, anon;
grant execute on function public.add_studio(text,text,text,text,int), public.join_studio(uuid,text), public.switch_studio(uuid),
  public.approve_staff(uuid,uuid), public.remove_staff(uuid,uuid) to authenticated;

-- notifications go to every active owner of the studio, whichever studio they have selected
create or replace function private.on_alert() returns trigger
language plpgsql security definer set search_path = private, public as $$
declare sn text; o uuid;
begin
  select name into sn from public.studios where id = new.studio_id;
  for o in select user_id from public.studio_staff where studio_id = new.studio_id and role = 'owner' and status = 'active' loop
    perform private.notify(o, sn, new.body);
  end loop;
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
  for r in select st.user_id as owner_id, s.name, x.n, x.classes, x.first
           from (select bk.studio_id, count(*) as n, count(distinct bk.start_min) as classes, min(bk.start_min) as first
                   from public.bookings bk where bk.status = 'booked' and bk.class_date = tm group by bk.studio_id) x
           join public.studios s on s.id = x.studio_id
           join public.studio_staff st on st.studio_id = x.studio_id and st.role = 'owner' and st.status = 'active' loop
    perform private.notify(r.owner_id, 'Tomorrow at ' || r.name,
      r.n || ' booking' || case when r.n = 1 then '' else 's' end || ' across ' || r.classes || ' class' || case when r.classes = 1 then '' else 'es' end ||
      ', first at ' || public.hhmm(r.first) || '.');
  end loop;
end $$;

-- announcements: owners/coaches by any active staff role
create or replace function public.in_audience(a text) returns boolean
language sql stable security definer set search_path = public as $$
  select a = 'all' or exists (select 1 from public.profiles p where p.id = auth.uid() and (
    (a = 'attendee' and p.role = 'attendee')
    or (a = 'owner' and (p.role = 'franchise' or exists (select 1 from public.studio_staff s where s.user_id = p.id and s.role = 'owner' and s.status = 'active')))
    or (a = 'coach' and exists (select 1 from public.studio_staff s where s.user_id = p.id and s.role = 'coach' and s.status = 'active'))))
$$;
create or replace function private.on_announcement() returns trigger
language plpgsql security definer set search_path = private, public as $$
declare u uuid;
begin
  for u in select p.id from public.profiles p where
      new.audience = 'all'
      or (new.audience = 'attendee' and p.role = 'attendee')
      or (new.audience = 'owner' and (p.role = 'franchise' or exists (select 1 from public.studio_staff s where s.user_id = p.id and s.role = 'owner' and s.status = 'active')))
      or (new.audience = 'coach' and exists (select 1 from public.studio_staff s where s.user_id = p.id and s.role = 'coach' and s.status = 'active')) loop
    perform private.notify(u, new.title, left(new.body, 140) || case when length(new.body) > 140 then '…' else '' end || ' Open the app to read and accept.');
  end loop;
  return new;
end $$;
