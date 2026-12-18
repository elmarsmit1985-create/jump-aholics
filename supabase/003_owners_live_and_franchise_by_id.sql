-- Applied to project ivmsvsycqphamlpnrecq on 2026-12-18
-- (migrations "owners_auto_active_and_franchise_by_id" and "protect_franchise_id_number").
-- Studio owners go live immediately when they register; no approval step.
-- The franchise owner registers on the same studio owner form and is recognised by SA ID number + name + surname,
-- stored in private.franchise_admins (not reachable through the app's API). Her ID number is reserved:
-- any other registration that uses it is refused, and it can only be claimed once.
-- To set her up (database admin only):
--   insert into private.franchise_admins (id_number, name, surname) values ('<13-digit ID>', '<Name>', '<Surname>');

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
create table if not exists private.franchise_admins (
  id_number text primary key,
  name text not null,
  surname text not null,
  claimed_by uuid,
  claimed_at timestamptz
);
revoke all on private.franchise_admins from public, anon, authenticated;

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

  if m->>'signup_as' = 'owner' then
    select id_number into fid from private.franchise_admins
     where id_number = nullif(m->>'id_number','') and claimed_by is null
       and lower(trim(name)) = lower(trim(m->>'name')) and lower(trim(surname)) = lower(trim(m->>'surname'))
     for update;
    if fid is not null then
      insert into public.profiles (id, role, name, surname, username, email, phone, id_number, popia_at)
      values (new.id, 'franchise', coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
              m->>'phone', fid, (m->>'popia_at')::timestamptz);
      update private.franchise_admins set claimed_by = new.id, claimed_at = now() where id_number = fid;
      return new;
    end if;

    insert into public.profiles (id, role, name, surname, username, email, phone, id_number, popia_at)
    values (new.id, 'owner', coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email,
            m->>'phone', nullif(m->>'id_number',''), (m->>'popia_at')::timestamptz);
    insert into public.studios (name, town, address, contact_phone, spots, closed_days, status, owner_id)
    values (coalesce(nullif(m->>'studio_name',''),'New studio'), coalesce(m->>'studio_town',''), m->>'studio_address',
            m->>'studio_phone', greatest(1, least(40, coalesce((m->>'spots')::int, 10))),
            coalesce((select array_agg(x::int) from jsonb_array_elements_text(m->'closed_days') x), '{0}'),
            'active', new.id)
    returning id into sid;
    update public.profiles set studio_id = sid where id = new.id;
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

drop function if exists public.approve_studio(uuid);
drop function if exists public.reject_studio(uuid);
