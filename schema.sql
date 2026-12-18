-- GamePlatform / Backend/Database/schema.sql  (Supabase, PostgreSQL) — 초안
-- 실행 순서: 위에서 아래로 한 번에 실행

create extension if not exists pgcrypto;

-- ───────────── ENUM ─────────────
create type user_role         as enum ('user', 'admin');
create type friendship_status as enum ('pending', 'accepted');
create type presence_status   as enum ('offline', 'online', 'in_game');
create type invite_status     as enum ('pending', 'accepted', 'declined', 'expired', 'cancelled');
create type version_status    as enum ('draft', 'published', 'deprecated');
create type log_level         as enum ('debug', 'info', 'warn', 'error', 'fatal');

-- ───────────── 헬퍼 함수 ─────────────
create or replace function public.gen_friend_code()
returns text language sql volatile as $$
  select upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
$$;

-- ───────────── 테이블 ─────────────
create table public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  username     text not null unique check (username ~ '^[A-Za-z0-9_]{3,20}$'),
  nickname     text not null check (char_length(nickname) between 1 and 20),
  friend_code  text not null unique default public.gen_friend_code(),
  role         user_role not null default 'user',
  created_at   timestamptz not null default now()
);

create table public.friendships (
  id            uuid primary key default gen_random_uuid(),
  requester_id  uuid not null references public.profiles(id) on delete cascade,
  addressee_id  uuid not null references public.profiles(id) on delete cascade,
  status        friendship_status not null default 'pending',
  created_at    timestamptz not null default now(),
  responded_at  timestamptz,
  check (requester_id <> addressee_id)
);
-- (A,B)와 (B,A) 중복 방지
create unique index friendships_pair_uq
  on public.friendships (least(requester_id, addressee_id), greatest(requester_id, addressee_id));
create index friendships_addressee_idx on public.friendships (addressee_id, status);

create table public.games (
  id           text primary key check (id ~ '^[a-z0-9_]{2,32}$'),
  name         text not null,
  description  text,
  is_published boolean not null default false,
  created_at   timestamptz not null default now()
);

create table public.game_versions (
  id                     uuid primary key default gen_random_uuid(),
  game_id                text not null references public.games(id) on delete cascade,
  version                text not null check (version ~ '^\d+\.\d+\.\d+$'),
  protocol_version       int  not null default 1,
  min_compatible_version text not null,
  manifest_url           text not null,
  manifest               jsonb not null,
  status                 version_status not null default 'draft',
  release_notes          text,
  created_at             timestamptz not null default now(),
  published_at           timestamptz,
  unique (game_id, version)
);

create table public.presence (
  user_id       uuid primary key references public.profiles(id) on delete cascade,
  status        presence_status not null default 'offline',
  game_id       text references public.games(id) on delete set null,
  game_version  text,
  lobby_id      text,
  updated_at    timestamptz not null default now()
);

create table public.invites (
  id            uuid primary key default gen_random_uuid(),
  from_user     uuid not null references public.profiles(id) on delete cascade,
  to_user       uuid not null references public.profiles(id) on delete cascade,
  game_id       text not null references public.games(id) on delete cascade,
  game_version  text not null,
  lobby_id      text not null,
  join_code     text not null,           -- Unity Lobby/Relay 참가 코드 (수신자만 조회 가능)
  status        invite_status not null default 'pending',
  created_at    timestamptz not null default now(),
  expires_at    timestamptz not null default now() + interval '10 minutes',
  check (from_user <> to_user)
);
create index invites_to_user_idx on public.invites (to_user, status);

create table public.announcements (
  id            uuid primary key default gen_random_uuid(),
  title         text not null,
  body          text not null,
  pinned        boolean not null default false,
  is_published  boolean not null default false,
  created_by    uuid references public.profiles(id) on delete set null,
  created_at    timestamptz not null default now()
);

create table public.error_logs (
  id               bigint generated always as identity primary key,
  user_id          uuid references public.profiles(id) on delete set null,
  level            log_level not null default 'error',
  source           text not null,                 -- 'launcher' | 'game' | 'backend'
  game_id          text,
  game_version     text,
  launcher_version text,
  message          text not null check (char_length(message) <= 4000),
  context          jsonb,
  created_at       timestamptz not null default now()
);
create index error_logs_created_idx on public.error_logs (created_at desc);

-- 최신 게시 버전 뷰
create view public.game_latest with (security_invoker = true) as
select distinct on (game_id) *
from public.game_versions
where status = 'published'
order by game_id, string_to_array(version, '.')::int[] desc;

-- ───────────── 보안 헬퍼 (RLS에서 사용) ─────────────
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

create or replace function public.are_friends(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.friendships
    where status = 'accepted'
      and ((requester_id = a and addressee_id = b) or (requester_id = b and addressee_id = a))
  );
$$;

-- ───────────── 트리거 ─────────────
-- 가입 시 프로필 + presence 자동 생성
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  uname text := coalesce(new.raw_user_meta_data->>'username', 'user_' || substr(new.id::text, 1, 8));
begin
  insert into public.profiles (id, username, nickname)
  values (new.id, uname, coalesce(new.raw_user_meta_data->>'nickname', uname));
  insert into public.presence (user_id) values (new.id);
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- friendships: 당사자 ID 변경 금지, 응답 시각 기록
create or replace function public.guard_friendship_update()
returns trigger language plpgsql as $$
begin
  if new.requester_id <> old.requester_id or new.addressee_id <> old.addressee_id then
    raise exception 'requester/addressee cannot be changed';
  end if;
  if new.status <> old.status then new.responded_at := now(); end if;
  return new;
end $$;
create trigger friendships_guard before update on public.friendships
  for each row execute function public.guard_friendship_update();

-- invites: 상태 외 컬럼 변경 금지
create or replace function public.guard_invite_update()
returns trigger language plpgsql as $$
begin
  if (new.from_user, new.to_user, new.game_id, new.game_version, new.lobby_id, new.join_code, new.expires_at)
     is distinct from
     (old.from_user, old.to_user, old.game_id, old.game_version, old.lobby_id, old.join_code, old.expires_at) then
    raise exception 'only status can be changed';
  end if;
  if old.status <> 'pending' then raise exception 'invite already resolved'; end if;
  if old.expires_at < now() and new.status = 'accepted' then raise exception 'invite expired'; end if;
  return new;
end $$;
create trigger invites_guard before update on public.invites
  for each row execute function public.guard_invite_update();

-- presence 갱신 시각
create or replace function public.touch_presence()
returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
create trigger presence_touch before update on public.presence
  for each row execute function public.touch_presence();

-- ───────────── 관리자 전용 RPC ─────────────
create or replace function public.admin_set_role(target uuid, new_role user_role)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  update public.profiles set role = new_role where id = target;
end $$;

-- ───────────── 권한 (컬럼 단위로 최소화) ─────────────
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant update (nickname) on public.profiles to authenticated;

revoke all on public.error_logs from anon;
revoke execute on function public.admin_set_role(uuid, user_role) from anon;

-- ───────────── RLS ─────────────
alter table public.profiles      enable row level security;
alter table public.friendships   enable row level security;
alter table public.games         enable row level security;
alter table public.game_versions enable row level security;
alter table public.presence      enable row level security;
alter table public.invites       enable row level security;
alter table public.announcements enable row level security;
alter table public.error_logs    enable row level security;

-- profiles: 로그인 사용자는 검색용으로 조회 가능, 수정은 본인 닉네임만
create policy profiles_select on public.profiles
  for select to authenticated using (true);
create policy profiles_update_own on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- friendships
create policy friendships_select on public.friendships
  for select to authenticated using (auth.uid() in (requester_id, addressee_id));
create policy friendships_insert on public.friendships
  for insert to authenticated
  with check (requester_id = auth.uid() and status = 'pending');
create policy friendships_accept on public.friendships
  for update to authenticated
  using (addressee_id = auth.uid() and status = 'pending')
  with check (addressee_id = auth.uid() and status = 'accepted');
create policy friendships_delete on public.friendships
  for delete to authenticated using (auth.uid() in (requester_id, addressee_id));

-- games / game_versions: 게시된 것만 일반 조회, 관리자는 전체
create policy games_select on public.games
  for select to authenticated using (is_published or public.is_admin());
create policy games_admin on public.games
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy game_versions_select on public.game_versions
  for select to authenticated
  using ((status in ('published', 'deprecated')
          and exists (select 1 from public.games g where g.id = game_id and g.is_published))
         or public.is_admin());
create policy game_versions_admin on public.game_versions
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- presence: 본인 + 수락된 친구만 조회
create policy presence_select on public.presence
  for select to authenticated
  using (user_id = auth.uid() or public.are_friends(user_id, auth.uid()));
create policy presence_update_own on public.presence
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- invites: 친구 여부와 무관하게 초대 가능(비친구 초대 참가 요구사항), 조회는 당사자만
create policy invites_select on public.invites
  for select to authenticated using (auth.uid() in (from_user, to_user));
create policy invites_insert on public.invites
  for insert to authenticated
  with check (from_user = auth.uid() and status = 'pending');
create policy invites_respond on public.invites
  for update to authenticated
  using (to_user = auth.uid() and status = 'pending')
  with check (to_user = auth.uid() and status in ('accepted', 'declined'));
create policy invites_cancel on public.invites
  for update to authenticated
  using (from_user = auth.uid() and status = 'pending')
  with check (from_user = auth.uid() and status = 'cancelled');

-- announcements
create policy announcements_select on public.announcements
  for select to authenticated using (is_published or public.is_admin());
create policy announcements_admin on public.announcements
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- error_logs: 본인(또는 익명) 기록만 추가, 조회는 관리자만
create policy error_logs_insert on public.error_logs
  for insert to authenticated
  with check (user_id is null or user_id = auth.uid());
create policy error_logs_select_admin on public.error_logs
  for select to authenticated using (public.is_admin());

-- ───────────── Realtime (친구 상태/초대 알림) ─────────────
alter publication supabase_realtime add table public.presence;
alter publication supabase_realtime add table public.invites;
alter publication supabase_realtime add table public.friendships;
