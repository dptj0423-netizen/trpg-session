-- =====================================================================
-- TRPG 세션 화면용 Supabase 설정 (기존 프로젝트에 'trpg' 공간만 새로 만든다)
--
-- 이 SQL이 하는 일
--   1. 'trpg' 라는 새 공간(스키마)을 만든다. 이미 있으면 아무것도 안 하고 멈춘다.
--   2. 그 안에 표 4개(방, 참가자, 채팅, 인장 그림)를 만든다.
--   3. 표는 바깥에서 직접 못 건드리게 잠그고(RLS),
--      정해진 기능(함수)으로만 읽고 쓰게 한다. 방 코드를 알아야만 그 방 데이터에 닿는다.
--
-- 이 SQL이 하지 않는 일
--   - 기존 public 공간, 기존 표, 회원(auth), 저장소(storage)는 읽지도 바꾸지도 않는다.
--   - 무언가를 지우는(drop/delete/truncate) 명령이 없다.
-- =====================================================================

do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'trpg') then
    raise exception '이미 trpg 공간이 있어요. 아무것도 바꾸지 않고 멈췄어요.';
  end if;
end $$;

create schema trpg;

-- 방: 방 코드, 키퍼 비밀값(해시로만 저장), 공유 진행 상태
create table trpg.rooms (
  code        text primary key check (code ~ '^[A-Z0-9-]{4,24}$'),
  keeper_hash text not null,
  state       jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- 참가자: 닉네임과 작은 프로필 사진(줄인 그림)
create table trpg.members (
  id         uuid primary key default gen_random_uuid(),
  room_code  text not null references trpg.rooms(code),
  nick       text not null check (char_length(nick) between 1 and 24),
  avatar     text check (avatar is null or char_length(avatar) < 200000),
  joined_at  timestamptz not null default now(),
  seen_at    timestamptz not null default now()
);
create index on trpg.members(room_code);

-- 채팅: 메시지 한 줄 = 한 행. gm = 키퍼만 보는 메시지(비밀 굴림 등)
create table trpg.messages (
  id         bigint generated always as identity primary key,
  room_code  text not null references trpg.rooms(code),
  k          text not null,
  body       jsonb not null check (pg_column_size(body) < 20000),
  gm         boolean not null default false,
  at         timestamptz not null default now(),
  edited_at  timestamptz,
  unique (room_code, k)
);
create index on trpg.messages(room_code, id);

-- 채팅 인장 그림: 같은 그림은 한 번만 저장
create table trpg.avatars (
  room_code  text not null references trpg.rooms(code),
  hash       text not null,
  data       text not null check (char_length(data) < 200000),
  primary key (room_code, hash)
);

-- 표는 전부 잠근다. 정책(policy)을 하나도 안 만들어서 바깥에서 직접 읽기·쓰기가 안 된다.
alter table trpg.rooms    enable row level security;
alter table trpg.members  enable row level security;
alter table trpg.messages enable row level security;
alter table trpg.avatars  enable row level security;
revoke all on all tables in schema trpg from anon, authenticated;

-- 키퍼 비밀값 확인용 (내부에서만 씀)
create function trpg._is_keeper(p_code text, p_keeper text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from trpg.rooms r
    where r.code = p_code and p_keeper is not null
      and r.keeper_hash = encode(extensions.digest(p_keeper, 'sha256'), 'hex'))
$$;

-- 방 만들기 (키퍼)
create function trpg.create_room(p_code text, p_keeper text) returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  if p_keeper is null or char_length(p_keeper) < 16 then raise exception 'keeper secret too short'; end if;
  insert into trpg.rooms(code, keeper_hash)
  values (upper(p_code), encode(extensions.digest(p_keeper, 'sha256'), 'hex'));
  return true;
end $$;

-- 방 입장 (모두): 방이 있으면 참가자로 등록하고 참가자 id를 돌려준다
create function trpg.join_room(p_code text, p_nick text, p_avatar text default null, p_member uuid default null)
returns uuid
language plpgsql volatile security definer set search_path = '' as $$
declare v_id uuid;
begin
  if not exists (select 1 from trpg.rooms where code = upper(p_code)) then return null; end if;
  if p_member is not null then
    update trpg.members set nick = p_nick, avatar = coalesce(p_avatar, avatar), seen_at = now()
    where id = p_member and room_code = upper(p_code) returning id into v_id;
    if v_id is not null then return v_id; end if;
  end if;
  insert into trpg.members(room_code, nick, avatar) values (upper(p_code), p_nick, p_avatar) returning id into v_id;
  return v_id;
end $$;

-- 참가자 목록
create function trpg.list_members(p_code text)
returns table(id uuid, nick text, avatar text, seen_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select m.id, m.nick, m.avatar, m.seen_at from trpg.members m
  where m.room_code = upper(p_code) order by m.joined_at
$$;

-- 채팅 불러오기: p_after 이후 것만. 키퍼 비밀값이 맞을 때만 gm 메시지도 준다
create function trpg.get_messages(p_code text, p_after bigint default 0, p_keeper text default null)
returns table(id bigint, k text, body jsonb, gm boolean, at timestamptz, edited_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select m.id, m.k, m.body, m.gm, m.at, m.edited_at from trpg.messages m
  where m.room_code = upper(p_code) and m.id > coalesce(p_after, 0)
    and (not m.gm or trpg._is_keeper(upper(p_code), p_keeper))
  order by m.id limit 500
$$;

-- 채팅 보내기: gm 메시지는 키퍼만
create function trpg.post_message(p_code text, p_k text, p_body jsonb, p_gm boolean default false, p_keeper text default null)
returns bigint
language plpgsql volatile security definer set search_path = '' as $$
declare v_id bigint;
begin
  if not exists (select 1 from trpg.rooms where code = upper(p_code)) then raise exception 'no room'; end if;
  if p_gm and not trpg._is_keeper(upper(p_code), p_keeper) then raise exception 'keeper only'; end if;
  insert into trpg.messages(room_code, k, body, gm) values (upper(p_code), p_k, p_body, coalesce(p_gm, false))
  on conflict (room_code, k) do nothing returning id into v_id;
  return v_id;
end $$;

-- 채팅 고치기
create function trpg.edit_message(p_code text, p_k text, p_body jsonb, p_keeper text default null)
returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  update trpg.messages set body = p_body, edited_at = now()
  where room_code = upper(p_code) and k = p_k
    and (not gm or trpg._is_keeper(upper(p_code), p_keeper));
  return found;
end $$;

-- 인장 그림 저장/불러오기
create function trpg.put_avatar(p_code text, p_hash text, p_data text) returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  if not exists (select 1 from trpg.rooms where code = upper(p_code)) then return false; end if;
  insert into trpg.avatars(room_code, hash, data) values (upper(p_code), p_hash, p_data)
  on conflict do nothing;
  return true;
end $$;

create function trpg.get_avatars(p_code text, p_hashes text[])
returns table(hash text, data text)
language sql stable security definer set search_path = '' as $$
  select a.hash, a.data from trpg.avatars a where a.room_code = upper(p_code) and a.hash = any(p_hashes)
$$;

-- 공유 진행 상태: 읽기는 모두, 쓰기는 키퍼만
create function trpg.get_state(p_code text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select r.state from trpg.rooms r where r.code = upper(p_code)
$$;

create function trpg.set_state(p_code text, p_state jsonb, p_keeper text) returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  if not trpg._is_keeper(upper(p_code), p_keeper) then raise exception 'keeper only'; end if;
  if pg_column_size(p_state) > 1000000 then raise exception 'state too large'; end if;
  update trpg.rooms set state = p_state, updated_at = now() where code = upper(p_code);
  return found;
end $$;

-- 키퍼 비밀값 확인 (키퍼 화면 열 때)
create function trpg.check_keeper(p_code text, p_keeper text) returns boolean
language sql stable security definer set search_path = '' as $$
  select trpg._is_keeper(upper(p_code), p_keeper)
$$;

-- 바깥에서는 위 기능(함수)만 쓸 수 있게 한다
grant usage on schema trpg to anon, authenticated;
revoke all on all functions in schema trpg from public;
revoke all on function trpg._is_keeper(text, text) from anon, authenticated;
grant execute on function
  trpg.create_room(text, text),
  trpg.join_room(text, text, text, uuid),
  trpg.list_members(text),
  trpg.get_messages(text, bigint, text),
  trpg.post_message(text, text, jsonb, boolean, text),
  trpg.edit_message(text, text, jsonb, text),
  trpg.put_avatar(text, text, text),
  trpg.get_avatars(text, text[]),
  trpg.get_state(text),
  trpg.set_state(text, jsonb, text),
  trpg.check_keeper(text, text)
to anon, authenticated;
