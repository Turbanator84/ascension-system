-- Ascension System: database for cloud sync, parties, friends and push reminders.
-- Run once in Supabase → SQL Editor → New query → paste → Run. Safe to re-run.

-- One row per user: the whole app state, plus a small digest the reminder job reads.
create table if not exists public.ascension_state (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  state      jsonb  not null,
  updated_at bigint not null default 0,
  digest     jsonb
);
alter table public.ascension_state enable row level security;
drop policy if exists "own state" on public.ascension_state;
create policy "own state" on public.ascension_state
  for all to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- Parties: anyone signed in can look up a party by its code; members see each other's summary cards.
create table if not exists public.parties (
  code       text primary key check (code ~ '^[A-Z0-9]{4,8}$'),
  name       text not null check (char_length(name) <= 40),
  owner      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);
create table if not exists public.party_members (
  code       text not null references public.parties (code) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  name       text check (char_length(name) <= 40),
  card       jsonb,
  updated_at timestamptz not null default now(),
  primary key (code, user_id)
);
alter table public.parties enable row level security;
alter table public.party_members enable row level security;

create or replace function public.is_party_member(c text) returns boolean
  language sql stable security definer set search_path = public
  as $$ select exists (select 1 from public.party_members where code = c and user_id = auth.uid()) $$;

drop policy if exists "read parties" on public.parties;
create policy "read parties" on public.parties for select to authenticated using (true);
drop policy if exists "create party" on public.parties;
create policy "create party" on public.parties for insert to authenticated with check (owner = auth.uid());
drop policy if exists "owner deletes party" on public.parties;
create policy "owner deletes party" on public.parties for delete to authenticated using (owner = auth.uid());

drop policy if exists "members read" on public.party_members;
create policy "members read" on public.party_members for select to authenticated using (public.is_party_member(code));
drop policy if exists "join as self" on public.party_members;
create policy "join as self" on public.party_members for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "update self" on public.party_members;
create policy "update self" on public.party_members for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "leave as self" on public.party_members;
create policy "leave as self" on public.party_members for delete to authenticated using (user_id = auth.uid());

-- Friends: a public handle per person, friend requests, and cheers.
-- Your profile card (level, grades, streak, this week's XP) is visible only to you, your friends,
-- and someone you've sent a friend request to (so they can see who's asking). Sending a request
-- does not show you their card. Logs never leave ascension_state.
create table if not exists public.profiles (
  user_id    uuid primary key default auth.uid() references auth.users (id) on delete cascade,
  handle     text not null unique check (handle ~ '^[a-z0-9_]{3,20}$'),
  name       text check (char_length(name) <= 40),
  card       jsonb,
  updated_at timestamptz not null default now()
);
-- One row per pair, stored with a < b so a pair can't appear twice.
create table if not exists public.friendships (
  a            uuid not null references auth.users (id) on delete cascade,
  b            uuid not null references auth.users (id) on delete cascade,
  requested_by uuid not null default auth.uid(),
  status       text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at   timestamptz not null default now(),
  primary key (a, b),
  check (a < b),
  check (requested_by = a or requested_by = b)
);
create table if not exists public.cheers (
  id         bigint generated always as identity primary key,
  from_user  uuid not null default auth.uid() references auth.users (id) on delete cascade,
  to_user    uuid not null references auth.users (id) on delete cascade,
  kind       text not null default 'cheer' check (kind in ('cheer', 'nudge')),
  created_at timestamptz not null default now(),
  seen       boolean not null default false,
  pushed     boolean not null default false
);
create index if not exists cheers_to_user on public.cheers (to_user, created_at desc);
alter table public.profiles enable row level security;
alter table public.friendships enable row level security;
alter table public.cheers enable row level security;

create or replace function public.are_friends(other uuid) returns boolean
  language sql stable security definer set search_path = public
  as $$ select exists (select 1 from public.friendships
                       where status = 'accepted' and a = least(auth.uid(), other) and b = greatest(auth.uid(), other)) $$;
-- True when they've sent you a friend request you haven't answered yet.
create or replace function public.requested_me(other uuid) returns boolean
  language sql stable security definer set search_path = public
  as $$ select exists (select 1 from public.friendships
                       where status = 'pending' and requested_by = other
                         and a = least(auth.uid(), other) and b = greatest(auth.uid(), other)) $$;
-- Names and handles (not cards) of everyone you have a request or friendship with.
create or replace function public.linked_names() returns table (user_id uuid, handle text, name text)
  language sql stable security definer set search_path = public
  as $$ select p.user_id, p.handle, p.name from public.friendships f
        join public.profiles p on p.user_id = case when f.a = auth.uid() then f.b else f.a end
        where auth.uid() in (f.a, f.b) $$;
-- Look someone up by exact handle. Returns only their name, so nobody can browse cards.
create or replace function public.find_profile(h text) returns table (user_id uuid, handle text, name text)
  language sql stable security definer set search_path = public
  as $$ select p.user_id, p.handle, p.name from public.profiles p where p.handle = lower(trim(h)) $$;
-- At most 3 cheers a day from one person to another.
create or replace function public.cheers_today(other uuid) returns integer
  language sql stable security definer set search_path = public
  as $$ select count(*)::int from public.cheers
        where from_user = auth.uid() and to_user = other and created_at > now() - interval '1 day' $$;

drop policy if exists "read profiles" on public.profiles;
create policy "read profiles" on public.profiles for select to authenticated
  using (user_id = auth.uid() or public.are_friends(user_id) or public.requested_me(user_id));
drop policy if exists "write own profile" on public.profiles;
create policy "write own profile" on public.profiles for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "update own profile" on public.profiles;
create policy "update own profile" on public.profiles for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "delete own profile" on public.profiles;
create policy "delete own profile" on public.profiles for delete to authenticated using (user_id = auth.uid());

drop policy if exists "read own friendships" on public.friendships;
create policy "read own friendships" on public.friendships for select to authenticated
  using (auth.uid() in (a, b));
drop policy if exists "send request" on public.friendships;
create policy "send request" on public.friendships for insert to authenticated
  with check (requested_by = auth.uid() and auth.uid() in (a, b) and status = 'pending');
-- Only the person who received a request can accept it.
drop policy if exists "accept request" on public.friendships;
create policy "accept request" on public.friendships for update to authenticated
  using (auth.uid() in (a, b) and requested_by <> auth.uid())
  with check (auth.uid() in (a, b) and requested_by <> auth.uid() and status = 'accepted');
-- Either side can decline, cancel or unfriend.
drop policy if exists "remove friendship" on public.friendships;
create policy "remove friendship" on public.friendships for delete to authenticated
  using (auth.uid() in (a, b));

drop policy if exists "read own cheers" on public.cheers;
create policy "read own cheers" on public.cheers for select to authenticated
  using (to_user = auth.uid() or from_user = auth.uid());
drop policy if exists "cheer a friend" on public.cheers;
create policy "cheer a friend" on public.cheers for insert to authenticated
  with check (from_user = auth.uid() and seen = false and pushed = false
              and public.are_friends(to_user) and public.cheers_today(to_user) < 3);
drop policy if exists "mark cheers seen" on public.cheers;
create policy "mark cheers seen" on public.cheers for update to authenticated
  using (to_user = auth.uid()) with check (to_user = auth.uid());
drop policy if exists "clear own cheers" on public.cheers;
create policy "clear own cheers" on public.cheers for delete to authenticated using (to_user = auth.uid());

-- Push subscriptions: one row per device that turned reminders on.
create table if not exists public.push_subs (
  endpoint   text primary key,
  user_id    uuid not null references auth.users (id) on delete cascade,
  sub        jsonb not null,
  tz         text not null default 'UTC',
  sent       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table public.push_subs enable row level security;
drop policy if exists "own subs" on public.push_subs;
create policy "own subs" on public.push_subs
  for all to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- Let signed-in users reach these tables through the API (row-level security above still limits each row).
grant usage on schema public to authenticated;
grant select, insert, update, delete on public.ascension_state, public.parties, public.party_members, public.push_subs,
  public.profiles, public.friendships, public.cheers to authenticated;
-- Cheers may only change their seen flag from the app.
revoke update on public.cheers from authenticated;
grant update (seen) on public.cheers to authenticated;
grant execute on function public.is_party_member(text), public.are_friends(uuid), public.requested_me(uuid),
  public.linked_names(), public.find_profile(text), public.cheers_today(uuid) to authenticated;
-- The hourly reminder job uses the service role.
grant usage on schema public to service_role;
grant select, update, delete on public.ascension_state, public.push_subs to service_role;
-- …and sends cheers as push notifications.
grant select on public.profiles to service_role;
grant select, update on public.cheers to service_role;

-- Live updates between devices and party members.
do $$
begin
  begin alter publication supabase_realtime add table public.ascension_state; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.party_members; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.profiles; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.friendships; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.cheers; exception when duplicate_object then null; end;
end $$;
