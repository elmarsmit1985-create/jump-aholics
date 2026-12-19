-- Demo class: a visitor signs the health declaration, POPIA consent and liability waiver, and may book one class.
-- Unless they become a member within 12 hours, their account is deleted; the signed indemnity is kept in waiver_records.

alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('franchise','owner','pending_owner','coach','pending_coach','attendee','demo'));

create table if not exists public.waiver_records (
  id uuid primary key default gen_random_uuid(),
  user_id uuid,                                   -- cleared when the demo account is removed
  studio_id uuid references public.studios(id) on delete set null,
  kind text not null default 'demo',
  name text not null, surname text not null, id_number text, phone text, email text,
  health text, waiver_version int, waiver_at timestamptz, popia_at timestamptz,
  class_date date, class_time text, attended boolean,
  outcome text not null default 'demo' check (outcome in ('demo','became_member','expired')),
  created_at timestamptz not null default now(),
  closed_at timestamptz
);
alter table public.waiver_records enable row level security;
create policy waivers_franchise on public.waiver_records for select to authenticated using (public.my_role() = 'franchise');
create policy waivers_owner on public.waiver_records for select to authenticated using (public.owns_studio(studio_id));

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

  if m->>'signup_as' = 'demo' then
    sid := nullif(m->>'studio_id','')::uuid;
    if sid is null or not exists (select 1 from public.studios where id = sid and status = 'active') then
      raise exception 'Please choose one of the listed studios';
    end if;
    if m->>'waiver_at' is null or m->>'popia_at' is null then raise exception 'The health declaration, POPIA consent and liability waiver are required'; end if;
    insert into public.profiles (id, role, studio_id, name, surname, username, email, phone, id_number,
                                 popia_at, waiver_version, waiver_at)
    values (new.id, 'demo', sid, coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz,
            (m->>'waiver_version')::int, (m->>'waiver_at')::timestamptz);
    insert into public.health_updates (user_id, body, is_original)
    values (new.id, coalesce(nullif(trim(m->>'health'),''),'None'), true);
    insert into public.waiver_records (user_id, studio_id, kind, name, surname, id_number, phone, email, health, waiver_version, waiver_at, popia_at)
    values (new.id, sid, 'demo', coalesce(m->>'name',''), coalesce(m->>'surname',''), nullif(m->>'id_number',''), m->>'phone', new.email,
            coalesce(nullif(trim(m->>'health'),''),'None'), (m->>'waiver_version')::int, (m->>'waiver_at')::timestamptz, (m->>'popia_at')::timestamptz);
    insert into public.alerts (studio_id, body)
    values (sid, 'Demo class sign-up: ' || coalesce(m->>'name','') || ' ' || coalesce(m->>'surname','') || '. Health declaration and waiver signed.');
    return new;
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

-- booking: demo visitors may book one class at their chosen studio
create or replace function public.book_class(p_studio uuid, p_date date, p_min int) returns uuid
language plpgsql security definer set search_path = public as $$
declare s public.studios; me public.profiles; taken int; new_id uuid;
begin
  select * into me from public.profiles where id = auth.uid();
  if me is null or me.role not in ('attendee','demo') then raise exception 'Only members can book'; end if;
  if me.role = 'demo' then
    if p_studio <> me.studio_id then raise exception 'A demo class is at the studio you signed up for'; end if;
    if exists (select 1 from public.bookings where user_id = me.id and status = 'booked') then raise exception 'You have already booked your demo class'; end if;
    if p_date > (now() at time zone 'Africa/Johannesburg')::date + 7 then raise exception 'Please choose a demo class within the next 7 days'; end if;
  elsif p_studio <> me.studio_id and not exists (
       select 1 from public.studio_links
       where status = 'linked' and ((a = me.studio_id and b = p_studio) or (b = me.studio_id and a = p_studio))) then
    raise exception 'This studio is not linked to your home studio';
  end if;
  select * into s from public.studios where id = p_studio for update;
  if not public.class_offered(s, p_date, p_min) then raise exception 'Class not offered'; end if;
  if (p_date + make_interval(mins => p_min)) <= (now() at time zone 'Africa/Johannesburg') then raise exception 'Class has started'; end if;
  if me.ends_at is not null and p_date > me.ends_at::date then raise exception 'Membership has ended'; end if;
  select count(*) into taken from public.bookings where studio_id = p_studio and class_date = p_date and start_min = p_min and status = 'booked';
  if taken >= s.spots then raise exception 'Class is full'; end if;
  insert into public.bookings (user_id, studio_id, class_date, start_min) values (me.id, p_studio, p_date, p_min) returning id into new_id;
  if me.role = 'demo' then
    update public.waiver_records set class_date = p_date, class_time = public.hhmm(p_min) where user_id = me.id and outcome = 'demo';
  end if;
  return new_id;
end $$;

-- a demo visitor becomes a member (keeps the same login, consents and health declaration)
create or replace function public.become_member(p_pack uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me public.profiles; pk uuid;
begin
  select * into me from public.profiles where id = auth.uid();
  if me is null or me.role <> 'demo' then raise exception 'Not a demo account'; end if;
  select id into pk from public.packs where id = p_pack and studio_id = me.studio_id and active;
  perform set_config('ja.coowner_change','1',true);
  update public.profiles set role = 'attendee', pack_id = pk, member_since = now() where id = me.id;
  perform set_config('ja.coowner_change','',true);
  update public.waiver_records set outcome = 'became_member', closed_at = now() where user_id = me.id and outcome = 'demo';
  insert into public.alerts (studio_id, body) values (me.studio_id, 'Demo visitor joined as a member: ' || me.name || ' ' || me.surname);
end $$;
revoke all on function public.become_member(uuid) from public, anon;
grant execute on function public.become_member(uuid) to authenticated;

-- every hour: remove demo accounts older than 12 hours; keep the signed indemnity with the class details
create or replace function private.expire_demos() returns void
language plpgsql security definer set search_path = private, public as $$
declare d record; b record;
begin
  for d in select p.id from public.profiles p join auth.users u on u.id = p.id
           where p.role = 'demo' and p.created_at < now() - interval '12 hours'
             -- someone who booked a class later than that keeps the account until 12 hours after their class
             and not exists (select 1 from public.bookings bk where bk.user_id = p.id and bk.status = 'booked'
                              and (bk.class_date + make_interval(mins => bk.start_min)) at time zone 'Africa/Johannesburg' > now() - interval '12 hours') loop
    select class_date, start_min, attended into b from public.bookings where user_id = d.id order by created_at desc limit 1;
    update public.waiver_records set outcome = 'expired', closed_at = now(), user_id = null,
           class_date = coalesce(b.class_date, class_date), class_time = coalesce(public.hhmm(b.start_min), class_time), attended = b.attended
     where user_id = d.id and outcome = 'demo';
    delete from auth.users where id = d.id;
  end loop;
end $$;
select cron.schedule('expire-demo-accounts', '7 * * * *', $$select private.expire_demos()$$);
