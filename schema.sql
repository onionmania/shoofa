-- 아빠들의 여행 기록 · Supabase SQL Editor에 통째로 붙여 넣고 Run

create extension if not exists pgcrypto;

create table if not exists families (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  adults text default '',            -- 성인 이름들 (쉼표로 구분), 가족 대표 이름으로 사용
  kids jsonb default '[]',           -- [{name, gender: 'M'|'F', year}]
  account text default '',
  created_at timestamptz default now()
);

create table if not exists profiles (
  user_id uuid primary key references auth.users on delete cascade,
  family_id uuid references families on delete set null,
  email text,
  created_at timestamptz default now()
);

create table if not exists trips (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  place text default '',
  start_date date not null,
  end_date date not null,
  album_url text default '',
  memo text default '',
  cover text default '',          -- 대표 사진(압축된 이미지)
  photos jsonb default '[]',      -- 추가 사진들
  families jsonb default '[]',    -- [{fid, n}] 참가 가족과 인원
  paid jsonb default '[]',        -- 송금 완료 체크
  created_at timestamptz default now()
);

create table if not exists expenses (
  id uuid primary key default gen_random_uuid(),
  trip_id uuid references trips on delete cascade,
  title text default '',
  category text default '기타',
  amount integer not null,
  payer uuid,
  mode text default 'family',     -- family: 가족별 똑같이 / person: 인원수대로
  targets jsonb default '[]',     -- [{fid, n}] 나눌 대상
  spent_on date default current_date,
  updated_by text,
  updated_at timestamptz default now(),
  history jsonb default '[]'
);

create table if not exists app_config (key text primary key, value text);
insert into app_config values ('invite_code', encode(gen_random_bytes(5), 'hex'))
  on conflict (key) do nothing;

-- 모임 멤버인지 확인
create or replace function is_member() returns boolean
language sql security definer stable set search_path = public as $$
  select exists (select 1 from profiles where user_id = auth.uid() and family_id is not null)
$$;

alter table families enable row level security;
alter table profiles enable row level security;
alter table trips enable row level security;
alter table expenses enable row level security;
alter table app_config enable row level security;

create policy "members all families" on families for all to authenticated using (is_member()) with check (is_member());
create policy "members all trips" on trips for all to authenticated using (is_member()) with check (is_member());
create policy "members all expenses" on expenses for all to authenticated using (is_member()) with check (is_member());
create policy "read own or members profiles" on profiles for select to authenticated using (user_id = auth.uid() or is_member());
create policy "members read config" on app_config for select to authenticated using (is_member());

-- 초대 코드가 맞으면 가족 명단을 보여 줌 (가입 전용)
create or replace function invite_families(code text)
returns table (id uuid, name text)
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from app_config where key = 'invite_code' and value = code) then
    raise exception '초대 코드가 올바르지 않아요';
  end if;
  return query select f.id, f.name from families f order by f.name;
end $$;

-- 초대 코드 확인 후 내 구글 계정을 가족에 연결 (fid가 없으면 새 가족 생성)
create or replace function join_group(code text, fid uuid, new_name text default null, new_adults text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare f uuid := fid;
begin
  if auth.uid() is null then raise exception '로그인이 필요해요'; end if;
  if not exists (select 1 from app_config where key = 'invite_code' and value = code) then
    raise exception '초대 코드가 올바르지 않아요';
  end if;
  if f is null then
    insert into families (name, adults) values (coalesce(nullif(trim(new_name), ''), '새 가족'), coalesce(new_adults, '')) returning id into f;
  end if;
  insert into profiles (user_id, family_id, email) values (auth.uid(), f, auth.jwt() ->> 'email')
    on conflict (user_id) do update set family_id = excluded.family_id;
  return f;
end $$;

-- 로그인하지 않은 사람(anon)은 함수를 호출하지 못하게 막기
revoke execute on function invite_families(text) from public, anon;
revoke execute on function join_group(text, uuid, text, text) from public, anon;
revoke execute on function is_member() from public, anon;
grant execute on function invite_families(text) to authenticated;
grant execute on function join_group(text, uuid, text, text) to authenticated;
grant execute on function is_member() to authenticated;
