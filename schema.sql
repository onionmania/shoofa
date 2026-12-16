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

-- ===== 모임 접속 코드 로그인 (익명 로그인 + 코드 확인) =====
-- 틀린 코드 시도 기록 (API로는 접근 불가: RLS만 켜고 정책은 없음)
create table if not exists code_attempts (
  user_id uuid,
  at timestamptz not null default now()
);
alter table code_attempts enable row level security;

-- 공백·대소문자 무시하고 비교하기 위한 정리 함수
create or replace function norm_code(t text) returns text
language sql immutable set search_path = public as $$
  select regexp_replace(lower(coalesce(t, '')), '\s+', '', 'g')
$$;

-- 접속 코드 확인: ok / wrong / too_many (10분에 10번, 전체 200번 넘게 틀리면 잠시 막음)
create or replace function _check_code(code text) returns text
language plpgsql security definer set search_path = public as $$
declare mine int; total int;
begin
  delete from code_attempts where at < now() - interval '1 day';
  select count(*) into mine from code_attempts where user_id = auth.uid() and at > now() - interval '10 minutes';
  select count(*) into total from code_attempts where at > now() - interval '10 minutes';
  if mine >= 10 or total >= 200 then return 'too_many'; end if;
  if norm_code(code) <> '' and exists (select 1 from app_config where key = 'invite_code' and norm_code(value) = norm_code(code)) then
    return 'ok';
  end if;
  insert into code_attempts(user_id) values (auth.uid());
  return 'wrong';
end $$;

-- 코드가 맞으면 가족 명단을 돌려줌 (가입 전용)
create or replace function invite_families(code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r text;
begin
  if auth.uid() is null then raise exception '로그인이 필요해요'; end if;
  r := _check_code(code);
  if r <> 'ok' then return jsonb_build_object('ok', false, 'error', r); end if;
  return jsonb_build_object('ok', true, 'families',
    coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name) order by f.name) from families f), '[]'::jsonb));
end $$;

-- 코드 확인 후 이 기기를 가족에 연결 (fid가 없으면 새 가족 생성)
create or replace function join_group(code text, fid uuid, new_name text default null, new_adults text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare f uuid := fid; r text;
begin
  if auth.uid() is null then raise exception '로그인이 필요해요'; end if;
  r := _check_code(code);
  if r <> 'ok' then return jsonb_build_object('ok', false, 'error', r); end if;
  if f is not null and not exists (select 1 from families where id = f) then
    return jsonb_build_object('ok', false, 'error', 'family');
  end if;
  if f is null then
    insert into families (name, adults) values (coalesce(nullif(trim(new_name), ''), '새 가족'), coalesce(new_adults, '')) returning id into f;
  end if;
  insert into profiles (user_id, family_id, email) values (auth.uid(), f, null)
    on conflict (user_id) do update set family_id = excluded.family_id;
  return jsonb_build_object('ok', true, 'family_id', f);
end $$;

-- 로그인하지 않은 사람(anon)은 함수를 호출하지 못하게 막기
revoke execute on function invite_families(text) from public, anon;
revoke execute on function join_group(text, uuid, text, text) from public, anon;
revoke execute on function _check_code(text) from public, anon, authenticated;
revoke execute on function norm_code(text) from public, anon;
revoke execute on function is_member() from public, anon;
grant execute on function invite_families(text) to authenticated;
grant execute on function join_group(text, uuid, text, text) to authenticated;
grant execute on function norm_code(text) to authenticated;
grant execute on function is_member() to authenticated;

-- 숙소 카드 (여행마다 여러 곳)
alter table trips add column if not exists lodgings jsonb not null default '[]'::jsonb;

-- 가족이 삭제돼 family_id가 비어도, 접속 코드로 들어온 기기(profiles 행 존재)는 계속 멤버로 인정
create or replace function public.is_member() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where user_id = auth.uid())
$$;

-- 숙소는 일정(schedule)의 한 종류(icon='🏠')로 통합: 기존 lodgings 데이터를 일정으로 옮김
update trips t set
  schedule = t.schedule || coalesce((select jsonb_agg(jsonb_build_object(
    'id', l->>'id', 'date', l->>'checkin', 'time', '', 'icon', '🏠', 'title', l->>'name',
    'note', '', 'url', coalesce(l->>'url',''), 'out', l->>'checkout',
    'rooms', coalesce(l->>'rooms',''), 'booking', coalesce(l->>'booking',''))) from jsonb_array_elements(t.lodgings) l where l->>'checkin' is not null), '[]'::jsonb),
  lodgings = '[]'::jsonb
where jsonb_array_length(t.lodgings) > 0;
