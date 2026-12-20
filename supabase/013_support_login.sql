-- Support login: one account role that sees only the help tickets and replies to them.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('franchise','owner','pending_owner','coach','pending_coach','attendee','demo','support'));

alter table public.support_requests add column if not exists status text not null default 'open' check (status in ('open','answered','closed'));
alter table public.support_requests add column if not exists updated_at timestamptz not null default now();

create table if not exists public.support_replies (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.support_requests(id) on delete cascade,
  author_id uuid references public.profiles(id) on delete set null,
  body text not null,
  created_at timestamptz not null default now()
);
alter table public.support_replies enable row level security;

create or replace function public.is_support() returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.profiles where id = auth.uid() and role = 'support') $$;
revoke all on function public.is_support() from public, anon;
grant execute on function public.is_support() to authenticated;

create policy support_staff_read on public.support_requests for select to authenticated using (public.is_support());
create policy replies_read on public.support_replies for select to authenticated using (
  public.is_support() or exists (select 1 from public.support_requests r where r.id = request_id and r.user_id = auth.uid()));

-- reply to a ticket: the reply goes only to that person's own notifications
create or replace function public.reply_support(p_request uuid, p_body text, p_close boolean default false) returns void
language plpgsql security definer set search_path = public, private as $$
declare r public.support_requests;
begin
  if not public.is_support() then raise exception 'Not allowed'; end if;
  select * into r from public.support_requests where id = p_request for update;
  if r is null then raise exception 'Ticket not found'; end if;
  if coalesce(trim(p_body),'') <> '' then
    if length(p_body) > 3000 then raise exception 'Please keep the reply under 3000 characters'; end if;
    insert into public.support_replies (request_id, author_id, body) values (r.id, auth.uid(), trim(p_body));
    if r.user_id is not null then
      perform private.notify(r.user_id, 'Support reply · ' || r.ref, trim(p_body));
    end if;
  end if;
  update public.support_requests set status = case when p_close then 'closed' when coalesce(trim(p_body),'') <> '' then 'answered' else status end,
         updated_at = now() where id = r.id;
end $$;

create or replace function public.set_support_status(p_request uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_support() then raise exception 'Not allowed'; end if;
  if p_status not in ('open','answered','closed') then raise exception 'Unknown status'; end if;
  update public.support_requests set status = p_status, updated_at = now() where id = p_request;
end $$;
revoke all on function public.reply_support(uuid,text,boolean), public.set_support_status(uuid,text) from public, anon;
grant execute on function public.reply_support(uuid,text,boolean), public.set_support_status(uuid,text) to authenticated;

-- a new ticket also pings every support login
create or replace function private.dispatch_support() returns trigger
language plpgsql security definer set search_path = private, public as $$
declare s uuid;
begin
  perform net.http_post(
    url := 'https://ivmsvsycqphamlpnrecq.supabase.co/functions/v1/support-mail',
    body := jsonb_build_object('support_id', new.id),
    headers := jsonb_build_object('Content-Type','application/json','x-notify-secret',(select value from private.settings where key='notify_secret')));
  for s in select id from public.profiles where role = 'support' loop
    perform private.notify(s, 'New ticket ' || new.ref || ' · ' || new.topic, new.name || ': ' || left(new.message, 120));
  end loop;
  return new;
end $$;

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

  if m->>'signup_as' = 'support' then
    -- support login: only with the one-time setup code, which is used up here
    if coalesce(m->>'support_code','') = '' or not exists (
         select 1 from private.settings where key = 'support_setup_code' and value = m->>'support_code')
       or exists (select 1 from private.settings where key = 'support_setup_expires' and value::timestamptz < now()) then
      raise exception 'This support setup link is no longer valid';
    end if;
    insert into public.profiles (id, role, name, surname, username, email, phone)
    values (new.id, 'support', coalesce(m->>'name',''), coalesce(m->>'surname',''), uname, new.email, m->>'phone');
    delete from private.settings where key in ('support_setup_code','support_setup_expires');
    return new;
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

-- one-time setup code for the support login (valid 7 days, used up on sign-up)
-- one-time setup code (read it from private.settings; never commit it)
insert into private.settings (key, value) values ('support_setup_code', encode(extensions.gen_random_bytes(12), 'hex'))
on conflict (key) do update set value = excluded.value;
insert into private.settings (key, value) values ('support_setup_expires', (now() + interval '7 days')::text)
on conflict (key) do update set value = excluded.value;

-- Tickets reach support by email only (no in-app ping for new tickets).
create or replace function private.dispatch_support() returns trigger
language plpgsql security definer set search_path = private, public as $$
begin
  perform net.http_post(
    url := 'https://ivmsvsycqphamlpnrecq.supabase.co/functions/v1/support-mail',
    body := jsonb_build_object('support_id', new.id),
    headers := jsonb_build_object('Content-Type','application/json','x-notify-secret',(select value from private.settings where key='notify_secret')));
  return new;
end $$;
