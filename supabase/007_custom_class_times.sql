-- Each studio sets its own class times per weekday (e.g. Mon 05:30, 17:45; Sat 08:00).
-- studios.timetable = {"0":[],"1":[330,1065],...}  (minutes after midnight, per weekday 0=Sun)
-- bookings.hour -> bookings.start_min (minutes after midnight)

alter table public.studios add column if not exists timetable jsonb;

update public.studios s set timetable = (
  select jsonb_object_agg(d::text,
    case when d = any(s.closed_days) then '[]'::jsonb
         else coalesce((select jsonb_agg(h*60 order by h) from generate_series(5,18) h where not h = any(s.slots_off)),'[]'::jsonb) end)
  from generate_series(0,6) d)
where timetable is null;

-- keep timetable tidy and closed_days in sync (a day with no times is closed)
create or replace function private.normalise_timetable() returns trigger
language plpgsql set search_path = private, public as $$
declare d int; arr jsonb; out jsonb := '{}'::jsonb; closed int[] := '{}';
begin
  if new.timetable is null then
    for d in 0..6 loop out := out || jsonb_build_object(d::text, '[]'::jsonb); end loop;
    new.timetable := out; return new;  -- new studio: open days kept, class times set later in Settings
  end if;
  for d in 0..6 loop
    select coalesce(jsonb_agg(m order by m),'[]'::jsonb) into arr
      from (select distinct (x)::int m from jsonb_array_elements_text(coalesce(new.timetable->d::text,'[]')) x
            where (x)::int between 0 and 1439) t;
    if jsonb_array_length(arr) > 30 then raise exception 'Too many classes on one day'; end if;
    out := out || jsonb_build_object(d::text, arr);
    if jsonb_array_length(arr) = 0 then closed := closed || d; end if;
  end loop;
  new.timetable := out; new.closed_days := closed;
  return new;
end $$;
drop trigger if exists normalise_timetable on public.studios;
create trigger normalise_timetable before insert or update of timetable on public.studios
  for each row execute function private.normalise_timetable();

create or replace function public.class_offered(s public.studios, p_date date, p_min int) returns boolean
language sql immutable as $$
  select coalesce(s.timetable->(extract(dow from p_date)::int)::text, '[]'::jsonb) @> to_jsonb(p_min)
$$;

create or replace function public.hhmm(m int) returns text language sql immutable as
$$ select lpad((m/60)::text,2,'0') || ':' || lpad((m%60)::text,2,'0') $$;

-- bookings: minutes instead of hours
alter table public.bookings drop constraint if exists bookings_hour_check;
alter table public.bookings rename column hour to start_min;
update public.bookings set start_min = start_min*60 where start_min < 24;
alter table public.bookings add constraint bookings_start_min_check check (start_min between 0 and 1439);

drop function if exists public.slot_counts(uuid, date, date);
create function public.slot_counts(p_studio uuid, p_from date, p_to date)
returns table(class_date date, start_min int, booked int)
language sql stable security definer set search_path = public as $$
  select b.class_date, b.start_min, count(*)::int from public.bookings b
  where b.studio_id = p_studio and b.status = 'booked' and b.class_date between p_from and p_to and auth.uid() is not null
  group by b.class_date, b.start_min
$$;

drop function if exists public.book_class(uuid, date, int);
create function public.book_class(p_studio uuid, p_date date, p_min int) returns uuid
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
  if not public.class_offered(s, p_date, p_min) then raise exception 'Class not offered'; end if;
  if (p_date + make_interval(mins => p_min)) <= (now() at time zone 'Africa/Johannesburg') then raise exception 'Class has started'; end if;
  if me.ends_at is not null and p_date > me.ends_at::date then raise exception 'Membership has ended'; end if;
  select count(*) into taken from public.bookings where studio_id = p_studio and class_date = p_date and start_min = p_min and status = 'booked';
  if taken >= s.spots then raise exception 'Class is full'; end if;
  insert into public.bookings (user_id, studio_id, class_date, start_min) values (me.id, p_studio, p_date, p_min) returning id into new_id;
  return new_id;
end $$;

create or replace function public.cancel_booking(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare b public.bookings;
begin
  select * into b from public.bookings where id = p_id;
  if b is null then raise exception 'Booking not found'; end if;
  if b.user_id = auth.uid() then
    if (b.class_date + make_interval(mins => b.start_min)) - (now() at time zone 'Africa/Johannesburg') < interval '2 hours' then
      raise exception 'Bookings can only be cancelled up to 2 hours before class';
    end if;
  elsif not public.owns_studio(b.studio_id) then
    raise exception 'Not allowed';
  end if;
  update public.bookings set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid() where id = p_id;
end $$;

revoke all on function public.slot_counts(uuid,date,date), public.book_class(uuid,date,int) from public, anon;
grant execute on function public.slot_counts(uuid,date,date), public.book_class(uuid,date,int) to authenticated;
revoke all on function public.class_offered(public.studios,date,int) from public, anon;

-- removing a class time cancels future bookings in it (members are notified by on_booking_cancelled)
create or replace function private.on_studio_hours_changed() returns trigger
language plpgsql security definer set search_path = private, public as $$
begin
  if new.timetable is distinct from old.timetable then
    update public.bookings b set status = 'cancelled', cancelled_at = now(), cancelled_by = new.owner_id
     where b.studio_id = new.id and b.status = 'booked'
       and (b.class_date + make_interval(mins => b.start_min)) > (now() at time zone 'Africa/Johannesburg')
       and not public.class_offered(new, b.class_date, b.start_min);
  end if;
  return new;
end $$;

create or replace function private.on_booking_cancelled() returns trigger
language plpgsql security definer set search_path = private, public as $$
declare sn text;
begin
  if new.status = 'cancelled' and old.status = 'booked' and new.cancelled_by is distinct from new.user_id then
    select name into sn from public.studios where id = new.studio_id;
    perform private.notify(new.user_id, 'Class cancelled',
      'Your ' || public.hhmm(new.start_min) || ' class on ' || to_char(new.class_date,'Dy DD Mon') || ' at ' || sn || ' was cancelled by the studio.');
  end if;
  return new;
end $$;

create or replace function private.send_class_reminders() returns void
language plpgsql security definer set search_path = private, public as $$
declare b record; t timestamp := now() at time zone 'Africa/Johannesburg';
begin
  if extract(hour from t) < 6 or extract(hour from t) >= 16 then return; end if;
  for b in select bk.id, bk.user_id, bk.start_min, s.name from public.bookings bk join public.studios s on s.id = bk.studio_id
           where bk.status = 'booked' and bk.reminded_at is null and bk.class_date = t::date
             and (bk.class_date + make_interval(mins => bk.start_min)) between t + interval '2 hours 15 minutes' and t + interval '3 hours 15 minutes' loop
    perform private.notify(b.user_id, 'Class today at ' || public.hhmm(b.start_min),
      b.name || '. You can still cancel up to 2 hours before class.');
    update public.bookings set reminded_at = now() where id = b.id;
  end loop;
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
  for r in select s.owner_id, count(*) as n, count(distinct bk.start_min) as classes, min(bk.start_min) as first
           from public.bookings bk join public.studios s on s.id = bk.studio_id
           where bk.status = 'booked' and bk.class_date = tm group by s.owner_id loop
    perform private.notify(r.owner_id, 'Tomorrow at your studio',
      r.n || ' booking' || case when r.n = 1 then '' else 's' end || ' across ' || r.classes || ' class' || case when r.classes = 1 then '' else 'es' end ||
      ', first at ' || public.hhmm(r.first) || '.');
  end loop;
end $$;
