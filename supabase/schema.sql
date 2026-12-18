-- Jump-Aholics booking app: Supabase schema
-- Apply to the dedicated jump-aholics project (not ledgerflow).
-- Roles: franchise (Ilse), owner (one studio), attendee (member of one home studio).

create extension if not exists pgcrypto;

-- ---------- tables ----------
create table public.studios (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  town text not null,
  owner_id uuid,                                   -- set once the owner signs up
  spots int not null default 10 check (spots between 1 and 40),
  closed_days int[] not null default '{0}',        -- 0 = Sunday
  slots_off int[] not null default '{}',           -- hours 5..18 switched off
  payfast_merchant_id text,                        -- public id only; key/passphrase live in studio_payfast
  created_at timestamptz not null default now()
);

create table public.packs (
  id uuid primary key default gen_random_uuid(),
  studio_id uuid not null references public.studios(id) on delete cascade,
  name text not null,
  period text not null check (period in ('week','month')),
  classes int not null check (classes > 0),        -- 99 = unlimited
  price numeric(10,2) not null check (price >= 0),
  active boolean not null default true
);

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'attendee' check (role in ('franchise','owner','attendee')),
  studio_id uuid references public.studios(id),
  name text not null,
  surname text not null,
  username text unique not null,
  email text not null,
  phone text,
  id_number text unique,                           -- SA ID, attendees only
  popia_at timestamptz,
  waiver_version int,
  waiver_at timestamptz,
  pack_id uuid references public.packs(id),
  member_since timestamptz default now(),
  notice_at timestamptz,
  ends_at timestamptz,
  pay_pref text check (pay_pref in ('cash','eft')),
  debit_order boolean not null default false,
  created_at timestamptz not null default now()
);

alter table public.studios
  add constraint studios_owner_fk foreign key (owner_id) references public.profiles(id) on delete set null;

-- PayFast secrets: only the studio's own owner can read or write them.
create table public.studio_payfast (
  studio_id uuid primary key references public.studios(id) on delete cascade,
  merchant_key text not null,
  passphrase text,
  updated_at timestamptz not null default now()
);

create table public.bookings (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  studio_id uuid not null references public.studios(id) on delete cascade,
  class_date date not null,
  hour int not null check (hour between 5 and 18),
  status text not null default 'booked' check (status in ('booked','cancelled')),
  attended boolean,
  created_at timestamptz not null default now(),
  cancelled_at timestamptz,
  cancelled_by uuid references public.profiles(id)
);
create unique index bookings_one_per_slot on public.bookings(user_id, class_date, hour) where status = 'booked';
create index bookings_slot on public.bookings(studio_id, class_date, hour) where status = 'booked';

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  period_key text not null,                        -- 'W2026-12-14' or 'M2026-12'
  amount numeric(10,2) not null,
  method text not null check (method in ('card','pos','eft','cash')),
  ref text,                                        -- PayFast payment id for card
  recorded_by uuid references public.profiles(id),
  paid_at timestamptz not null default now(),
  unique (user_id, period_key)
);

create table public.health_updates (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  body text not null,
  is_original boolean not null default false,
  created_at timestamptz not null default now()
);

create table public.studio_links (
  a uuid not null references public.studios(id) on delete cascade,   -- requester
  b uuid not null references public.studios(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','linked')),
  primary key (a, b)
);

create table public.alerts (
  id uuid primary key default gen_random_uuid(),
  studio_id uuid not null references public.studios(id) on delete cascade,
  body text not null,
  created_at timestamptz not null default now()
);

-- ---------- helpers ----------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as
$$ select role from public.profiles where id = auth.uid() $$;

create or replace function public.my_studio() returns uuid
language sql stable security definer set search_path = public as
$$ select studio_id from public.profiles where id = auth.uid() $$;

create or replace function public.owns_studio(s uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.studios where id = s and owner_id = auth.uid()) $$;

-- New sign-ups always become attendees; owners and the franchise are promoted by Ilse / the admin.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, role, studio_id, name, surname, username, email, phone, id_number,
                               popia_at, waiver_version, waiver_at, pack_id)
  values (new.id, 'attendee',
          (new.raw_user_meta_data->>'studio_id')::uuid,
          coalesce(new.raw_user_meta_data->>'name',''),
          coalesce(new.raw_user_meta_data->>'surname',''),
          lower(coalesce(new.raw_user_meta_data->>'username', new.id::text)),
          new.email,
          new.raw_user_meta_data->>'phone',
          new.raw_user_meta_data->>'id_number',
          (new.raw_user_meta_data->>'popia_at')::timestamptz,
          (new.raw_user_meta_data->>'waiver_version')::int,
          (new.raw_user_meta_data->>'waiver_at')::timestamptz,
          (new.raw_user_meta_data->>'pack_id')::uuid);
  if new.raw_user_meta_data ? 'health' then
    insert into public.health_updates (user_id, body, is_original)
    values (new.id, coalesce(nullif(new.raw_user_meta_data->>'health',''),'None'), true);
  end if;
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Members can't change their own role, studio, consent records or ID number.
create or replace function public.guard_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- admin/server changes (no signed-in user) and the franchise owner may change anything
  if auth.uid() is null or public.my_role() = 'franchise' then return new; end if;
  if new.role is distinct from old.role or new.studio_id is distinct from old.studio_id
     or new.id_number is distinct from old.id_number or new.popia_at is distinct from old.popia_at
     or new.waiver_at is distinct from old.waiver_at or new.member_since is distinct from old.member_since then
    raise exception 'These details can only be changed by the franchise';
  end if;
  return new;
end $$;
create trigger guard_profile before update on public.profiles
  for each row execute function public.guard_profile();

-- Booking with a capacity check, so two people can't take the last spot at once.
create or replace function public.book_class(p_studio uuid, p_date date, p_hour int) returns uuid
language plpgsql security definer set search_path = public as $$
declare s public.studios; me public.profiles; taken int; new_id uuid;
begin
  select * into me from public.profiles where id = auth.uid();
  if me is null or me.role <> 'attendee' then raise exception 'Only members can book'; end if;
  if p_studio <> me.studio_id and not exists (
       select 1 from public.studio_links
       where status = 'linked' and ((a = me.studio_id and b = p_studio) or (b = me.studio_id and a = p_studio))) then
    raise exception 'This studio is not linked to your home studio';
  end if;
  select * into s from public.studios where id = p_studio for update;
  if extract(dow from p_date)::int = any(s.closed_days) or p_hour = any(s.slots_off) then raise exception 'Class not offered'; end if;
  if (p_date + make_interval(hours => p_hour)) <= (now() at time zone 'Africa/Johannesburg') then raise exception 'Class has started'; end if;
  if me.ends_at is not null and p_date > me.ends_at::date then raise exception 'Membership has ended'; end if;
  select count(*) into taken from public.bookings where studio_id = p_studio and class_date = p_date and hour = p_hour and status = 'booked';
  if taken >= s.spots then raise exception 'Class is full'; end if;
  insert into public.bookings (user_id, studio_id, class_date, hour) values (me.id, p_studio, p_date, p_hour) returning id into new_id;
  return new_id;
end $$;

-- Members may cancel up to 2 hours before class; owners any time.
create or replace function public.cancel_booking(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare b public.bookings;
begin
  select * into b from public.bookings where id = p_id;
  if b is null then raise exception 'Booking not found'; end if;
  if b.user_id = auth.uid() then
    if (b.class_date + make_interval(hours => b.hour)) - (now() at time zone 'Africa/Johannesburg') < interval '2 hours' then
      raise exception 'Bookings can only be cancelled up to 2 hours before class';
    end if;
  elsif not public.owns_studio(b.studio_id) then
    raise exception 'Not allowed';
  end if;
  update public.bookings set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid() where id = p_id;
end $$;

-- ---------- row level security ----------
alter table public.studios        enable row level security;
alter table public.packs          enable row level security;
alter table public.profiles       enable row level security;
alter table public.studio_payfast enable row level security;
alter table public.bookings       enable row level security;
alter table public.payments       enable row level security;
alter table public.health_updates enable row level security;
alter table public.studio_links   enable row level security;
alter table public.alerts         enable row level security;

-- studios: everyone signed in can see them (needed for sign-up and linked bookings)
create policy studios_read on public.studios for select using (true);
create policy studios_owner_update on public.studios for update using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy studios_franchise_all on public.studios for all using (public.my_role() = 'franchise') with check (public.my_role() = 'franchise');

-- packs
create policy packs_read on public.packs for select using (true);
create policy packs_owner_write on public.packs for all using (public.owns_studio(studio_id)) with check (public.owns_studio(studio_id));

-- profiles
create policy profiles_self on public.profiles for select using (id = auth.uid());
create policy profiles_owner_members on public.profiles for select using (
  public.my_role() = 'owner' and (
    studio_id = public.my_studio()
    or exists (select 1 from public.bookings b where b.user_id = profiles.id and b.studio_id = public.my_studio())
    or exists (select 1 from public.studios s where s.owner_id = profiles.id)));
create policy profiles_franchise on public.profiles for select using (public.my_role() = 'franchise');
create policy profiles_self_update on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());
create policy profiles_franchise_update on public.profiles for update using (public.my_role() = 'franchise');

-- PayFast secrets
create policy payfast_owner on public.studio_payfast for all using (public.owns_studio(studio_id)) with check (public.owns_studio(studio_id));

-- bookings (inserts and cancels go through book_class / cancel_booking)
create policy bookings_self on public.bookings for select using (user_id = auth.uid());
create policy bookings_owner on public.bookings for select using (public.owns_studio(studio_id));
create policy bookings_franchise on public.bookings for select using (public.my_role() = 'franchise');
create policy bookings_owner_attendance on public.bookings for update using (public.owns_studio(studio_id)) with check (public.owns_studio(studio_id));
-- the app needs open-spot counts for any studio a member can book; signed-in users get counts only:
create or replace function public.slot_counts(p_studio uuid, p_from date, p_to date)
returns table(class_date date, hour int, booked int)
language sql stable security definer set search_path = public as $$
  select b.class_date, b.hour, count(*)::int
  from public.bookings b
  where b.studio_id = p_studio and b.status = 'booked' and b.class_date between p_from and p_to
    and auth.uid() is not null
  group by b.class_date, b.hour
$$;

-- payments: owners record cash/EFT/card machine; card (PayFast) rows are written by a server function
create policy payments_self on public.payments for select using (user_id = auth.uid());
create policy payments_owner_read on public.payments for select using (
  exists (select 1 from public.profiles p where p.id = payments.user_id and public.owns_studio(p.studio_id)));
create policy payments_franchise on public.payments for select using (public.my_role() = 'franchise');
create policy payments_owner_record on public.payments for insert with check (
  method in ('cash','eft','pos') and recorded_by = auth.uid()
  and exists (select 1 from public.profiles p where p.id = payments.user_id and public.owns_studio(p.studio_id)));
create policy payments_owner_undo on public.payments for delete using (
  method in ('cash','eft','pos')
  and exists (select 1 from public.profiles p where p.id = payments.user_id and public.owns_studio(p.studio_id)));

-- health updates: locked once written (no update or delete policies)
create policy health_self_read on public.health_updates for select using (user_id = auth.uid());
create policy health_self_add on public.health_updates for insert with check (user_id = auth.uid() and is_original = false);
create policy health_owner_read on public.health_updates for select using (
  exists (select 1 from public.profiles p where p.id = health_updates.user_id
          and (public.owns_studio(p.studio_id)
               or exists (select 1 from public.bookings b where b.user_id = p.id and public.owns_studio(b.studio_id)))));
create policy health_franchise on public.health_updates for select using (public.my_role() = 'franchise');

-- studio links
create policy links_read on public.studio_links for select using (true);
create policy links_request on public.studio_links for insert with check (public.owns_studio(a) and status = 'pending');
create policy links_accept on public.studio_links for update using (public.owns_studio(b)) with check (public.owns_studio(b));
create policy links_remove on public.studio_links for delete using (public.owns_studio(a) or public.owns_studio(b));

-- alerts
create policy alerts_owner_read on public.alerts for select using (public.owns_studio(studio_id));
create policy alerts_franchise on public.alerts for select using (public.my_role() = 'franchise');
create policy alerts_add on public.alerts for insert with check (auth.uid() is not null);

-- ---------- function and table permissions ----------
revoke execute on function public.slot_counts(uuid,date,date), public.book_class(uuid,date,int),
  public.cancel_booking(uuid), public.my_role(), public.my_studio(), public.owns_studio(uuid),
  public.guard_profile(), public.handle_new_user() from public, anon;
revoke execute on function public.guard_profile(), public.handle_new_user() from authenticated;
grant execute on function public.slot_counts(uuid,date,date), public.book_class(uuid,date,int),
  public.cancel_booking(uuid), public.my_role(), public.my_studio(), public.owns_studio(uuid) to authenticated;
revoke all on public.profiles, public.studio_payfast, public.bookings, public.payments,
  public.health_updates, public.studio_links, public.alerts from anon;
grant select on public.studios, public.packs to anon;   -- needed on the sign-up form

-- live open-slot updates
alter publication supabase_realtime add table public.bookings;
