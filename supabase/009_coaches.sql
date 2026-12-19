-- Coaches: linked to one studio, approved by any owner. They see the class lists (live bookings) and take the register.
-- They get no studio notifications, payments, member admin or settings: those stay with the owners.

alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('franchise','owner','pending_owner','coach','pending_coach','attendee'));

create or replace function public.coaches_at(s uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.profiles where id = auth.uid() and studio_id = s and role = 'coach') $$;

-- class list for a coach: only what is needed to run the class (no ID numbers, emails, packs or payments)
create or replace function public.coach_roster(p_from date, p_to date)
returns table(id uuid, user_id uuid, class_date date, start_min int, attended boolean,
              name text, surname text, phone text, visitor boolean, health jsonb)
language sql stable security definer set search_path = public as $$
  select b.id, b.user_id, b.class_date, b.start_min, b.attended, p.name, p.surname, p.phone,
         p.studio_id is distinct from b.studio_id,
         coalesce((select jsonb_agg(jsonb_build_object('at',h.created_at,'text',h.body,'orig',h.is_original) order by h.created_at)
                     from public.health_updates h where h.user_id = b.user_id), '[]'::jsonb)
  from public.bookings b join public.profiles p on p.id = b.user_id
  where b.status = 'booked' and b.class_date between p_from and p_to and (p_to - p_from) <= 31
    and public.coaches_at(b.studio_id)
$$;

create or replace function public.coach_mark(p_booking uuid, p_attended boolean) returns void
language plpgsql security definer set search_path = public as $$
declare b public.bookings;
begin
  select * into b from public.bookings where id = p_booking;
  if b is null or b.status <> 'booked' or not (public.coaches_at(b.studio_id) or public.owns_studio(b.studio_id)) then raise exception 'Not allowed'; end if;
  if (b.class_date + make_interval(mins => b.start_min)) > (now() at time zone 'Africa/Johannesburg') then raise exception 'The class has not started yet'; end if;
  update public.bookings set attended = p_attended where id = p_booking;
end $$;

revoke all on function public.coach_roster(date,date), public.coach_mark(uuid,boolean), public.coaches_at(uuid) from public, anon;
grant execute on function public.coach_roster(date,date), public.coach_mark(uuid,boolean) to authenticated;

-- registration: coach branch (pending until an owner approves)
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

-- approve: pending_owner -> owner, pending_coach -> coach
create or replace function public.approve_coowner(p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare t public.profiles; sn text;
begin
  select * into t from public.profiles where id = p_user for update;
  if t is null or t.role not in ('pending_owner','pending_coach') or not public.owns_studio(t.studio_id) then raise exception 'Not allowed'; end if;
  select name into sn from public.studios where id = t.studio_id;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set role = case when t.role = 'pending_coach' then 'coach' else 'owner' end where id = p_user;
  perform set_config('ja.coowner_change','',true);
  perform private.notify(p_user, 'You''re in', case when t.role = 'pending_coach'
    then 'You are now a coach at ' || sn || '. Open the app to see the class lists.'
    else 'You are now a co-owner of ' || sn || '. Open the app to get started.' end);
end $$;

-- decline / remove owners and coaches
create or replace function public.remove_coowner(p_user uuid) returns void
language plpgsql security definer set search_path = public, private as $$
declare t public.profiles; s public.studios; left_ uuid;
begin
  select * into t from public.profiles where id = p_user for update;
  if t is null or t.role not in ('owner','pending_owner','coach','pending_coach') or not public.owns_studio(t.studio_id) then raise exception 'Not allowed'; end if;
  if t.role = 'owner' then
    select id into left_ from public.profiles where studio_id = t.studio_id and role in ('owner','franchise') and id <> p_user limit 1;
    if left_ is null then raise exception 'A studio needs at least one owner'; end if;
  end if;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set role = case when t.role in ('coach','pending_coach') then 'pending_coach' else 'pending_owner' end, studio_id = null where id = p_user;
  select * into s from public.studios where id = t.studio_id;
  if s.owner_id = p_user then update public.studios set owner_id = left_ where id = s.id; end if;
  perform set_config('ja.coowner_change','',true);
end $$;
