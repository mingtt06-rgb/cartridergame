-- =====================================================================
--  카트 퀴즈 레이서 (Kart Quiz Racer) - Supabase 설정 스크립트
--  사용법: Supabase 대시보드 > SQL Editor > New query 에 전체 붙여넣고 Run
--  (여러 번 실행해도 안전하도록 작성되어 있습니다)
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1. 테이블
-- ---------------------------------------------------------------------
create table if not exists public.rooms (
  id          uuid primary key default gen_random_uuid(),
  room_code   text unique not null,
  status      text not null default 'waiting' check (status in ('waiting','racing','finished')),
  settings    jsonb not null,           -- { grade, difficulty, mode, time_limit, target_questions, target_distance, allow_attack }
  questions   jsonb not null,           -- [{ id, question, options:[4] }]  (정답 없음!)
  started_at  timestamptz,
  ended_at    timestamptz,
  created_at  timestamptz not null default now()
);

-- 정답지 격리 테이블 (학생은 절대 조회 불가)
create table if not exists public.room_secrets (
  room_id     uuid primary key references public.rooms(id) on delete cascade,
  answers     jsonb not null,           -- { "0": 2, "1": 0, ... }
  host_token  uuid not null default gen_random_uuid()
);

create table if not exists public.players (
  id             uuid primary key default gen_random_uuid(),
  room_id        uuid not null references public.rooms(id) on delete cascade,
  nickname       text not null,
  kart_type      text not null default '🐶',
  distance       int  not null default 0,
  combo          int  not null default 0,
  correct_count  int  not null default 0,
  answered_count int  not null default 0,
  q_order        int[] not null default '{}',
  current_q      int  not null default 0,
  has_shield     boolean not null default false,
  items          text[] not null default '{}',   -- 아이템 칸 (최대 2개)
  stun_until     timestamptz,
  finished_at    timestamptz,
  created_at     timestamptz not null default now(),
  unique (room_id, nickname)
);
create index if not exists players_room_idx on public.players(room_id);
-- 이전 버전에서 업그레이드하는 경우
alter table public.players add column if not exists items text[] not null default '{}';

-- 학생 본인 확인용 토큰 (조회 불가)
create table if not exists public.player_secrets (
  player_id uuid primary key references public.players(id) on delete cascade,
  token     uuid not null default gen_random_uuid()
);

create table if not exists public.race_events (
  id               bigint generated always as identity primary key,
  room_id          uuid not null references public.rooms(id) on delete cascade,
  event_type       text not null,        -- boost | banana | popcorn | attack | gift | finish | shield | lead | system
  message          text not null,
  actor_player_id  uuid,
  target_player_id uuid,
  created_at       timestamptz not null default now()
);
create index if not exists race_events_room_idx on public.race_events(room_id, id);
create index if not exists race_events_target_idx on public.race_events(target_player_id);

-- ---------------------------------------------------------------------
-- 2. RLS: 읽기만 공개, 쓰기는 오직 RPC(security definer)로만
-- ---------------------------------------------------------------------
alter table public.rooms          enable row level security;
alter table public.room_secrets   enable row level security;
alter table public.players        enable row level security;
alter table public.player_secrets enable row level security;
alter table public.race_events    enable row level security;

drop policy if exists "rooms_read"   on public.rooms;
drop policy if exists "players_read" on public.players;
drop policy if exists "events_read"  on public.race_events;
create policy "rooms_read"   on public.rooms       for select using (true);
create policy "players_read" on public.players     for select using (true);
create policy "events_read"  on public.race_events for select using (true);
-- room_secrets / player_secrets 에는 정책이 없으므로 anon 은 아무것도 볼 수 없습니다.

-- ---------------------------------------------------------------------
-- 3. 내부 도우미 함수
-- ---------------------------------------------------------------------
create or replace function public._ms(t timestamptz) returns bigint
language sql immutable as $$
  select case when t is null then null else (extract(epoch from t) * 1000)::bigint end
$$;

create or replace function public._ranked(p_room uuid)
returns table (id uuid, nickname text, kart_type text, distance int, finished_at timestamptz, rk bigint)
language sql stable as $$
  select p.id, p.nickname, p.kart_type, p.distance, p.finished_at,
         row_number() over (order by (p.finished_at is null), p.finished_at, p.distance desc, p.created_at) as rk
  from public.players p
  where p.room_id = p_room
$$;

create or replace function public._leader(p_room uuid) returns uuid
language sql stable as $$
  select r.id from public._ranked(p_room) r where r.rk = 1
$$;

create or replace function public._tier(p_room uuid, p_player uuid) returns text
language plpgsql stable as $$
declare v_rk bigint; v_n bigint; v_pct numeric;
begin
  select r.rk into v_rk from public._ranked(p_room) r where r.id = p_player;
  select count(*) into v_n from public.players where room_id = p_room;
  v_pct := (coalesce(v_rk,1) - 1)::numeric / greatest(v_n, 1);
  return case when v_pct < 0.3 then 'top' when v_pct >= 0.7 then 'bottom' else 'mid' end;
end $$;

create or replace function public._auth(p_player uuid, p_token uuid) returns public.players
language plpgsql as $$
declare v public.players;
begin
  select p.* into v
  from public.players p join public.player_secrets s on s.player_id = p.id
  where p.id = p_player and s.token = p_token
  for update of p;
  if not found then raise exception 'INVALID_PLAYER'; end if;
  return v;
end $$;

create or replace function public._event(p_room uuid, p_type text, p_msg text, p_actor uuid, p_target uuid)
returns void language sql as $$
  insert into public.race_events(room_id, event_type, message, actor_player_id, target_player_id)
  values (p_room, p_type, p_msg, p_actor, p_target)
$$;

create or replace function public._attack_targets(p_player uuid) returns jsonb
language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'nickname', t.nickname, 'kart_type', t.kart_type,
                                               'distance', t.distance) order by t.distance), '[]'::jsonb)
  from (
    select p.* from public.players p, public.players me
    where me.id = p_player and p.room_id = me.room_id and p.id <> me.id
      and p.finished_at is null and p.distance > me.distance
    order by p.distance asc
    limit 3
  ) t
$$;

-- 이동 후 결승선 통과 처리 (문항 수 모드)
create or replace function public._after_move(p_player uuid) returns boolean
language plpgsql as $$
declare v public.players; v_room public.rooms; v_k int; v_left int;
begin
  select * into v from public.players where id = p_player;
  select * into v_room from public.rooms where id = v.room_id;
  if v_room.settings->>'mode' = 'questions' and v.finished_at is null
     and v.distance >= coalesce((v_room.settings->>'target_distance')::int, 1500) then
    update public.players set finished_at = clock_timestamp() where id = p_player;
    select count(*) into v_k from public.players where room_id = v.room_id and finished_at is not null;
    perform public._event(v.room_id, 'finish',
      format('🏁 [%s]님이 %s등으로 결승선을 통과했습니다!', v.nickname, v_k), v.id, null);
    select count(*) into v_left from public.players where room_id = v.room_id and finished_at is null;
    if v_left = 0 then
      update public.rooms set status = 'finished', ended_at = now() where id = v.room_id and status = 'racing';
      perform public._event(v.room_id, 'system', '🏆 모든 레이서가 결승선을 통과했습니다! 레이스 종료!', null, null);
    end if;
    return true;
  end if;
  return false;
end $$;

create or replace function public._lead_check(p_room uuid, p_player uuid, p_before uuid) returns void
language plpgsql as $$
declare v_after uuid; v_nick text;
begin
  v_after := public._leader(p_room);
  if v_after = p_player and p_before is distinct from p_player
     and (select count(*) from public.players where room_id = p_room) > 1
     and (select finished_at from public.players where id = p_player) is null then
    select nickname into v_nick from public.players where id = p_player;
    perform public._event(p_room, 'lead', format('👑 [%s]님이 1등으로 올라섰습니다! 대역전!', v_nick), p_player, null);
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 4. 교사용 RPC
-- ---------------------------------------------------------------------
create or replace function public.create_room(p_settings jsonb, p_questions jsonb, p_answers jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_code text; v_id uuid; v_tok uuid; i int := 0;
begin
  if jsonb_typeof(p_questions) <> 'array' or jsonb_array_length(p_questions) < 1
     or jsonb_array_length(p_questions) > 100 then
    raise exception 'BAD_QUESTIONS';
  end if;
  -- 하루 지난 방은 자동 정리 (무료 플랜 용량 절약)
  delete from rooms where created_at < now() - interval '1 day';
  loop
    v_code := (100000 + floor(random() * 900000))::int::text;
    exit when not exists (select 1 from rooms where room_code = v_code);
    i := i + 1;
    if i > 50 then raise exception 'CODE_FAIL'; end if;
  end loop;
  insert into rooms(room_code, settings, questions) values (v_code, p_settings, p_questions) returning id into v_id;
  insert into room_secrets(room_id, answers) values (v_id, p_answers) returning host_token into v_tok;
  return jsonb_build_object('room_id', v_id, 'room_code', v_code, 'host_token', v_tok);
end $$;

create or replace function public.start_race(p_room_id uuid, p_host_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from room_secrets where room_id = p_room_id and host_token = p_host_token) then
    raise exception 'NOT_HOST';
  end if;
  update rooms set status = 'racing', started_at = now() where id = p_room_id and status = 'waiting';
  if found then
    perform _event(p_room_id, 'system', '🚦 레이스 시작! 모두 힘차게 출발!', null, null);
  end if;
  return jsonb_build_object('ok', true, 'started_at', _ms((select started_at from rooms where id = p_room_id)),
                            'server_now', _ms(now()));
end $$;

create or replace function public.end_race(p_room_id uuid, p_host_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from room_secrets where room_id = p_room_id and host_token = p_host_token) then
    raise exception 'NOT_HOST';
  end if;
  update rooms set status = 'finished', ended_at = now() where id = p_room_id and status <> 'finished';
  if found then
    perform _event(p_room_id, 'system', '🏆 레이스 종료! 시상식을 시작합니다!', null, null);
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 5. 학생용 RPC
-- ---------------------------------------------------------------------
create or replace function public.join_room(p_code text, p_nickname text, p_kart text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_room rooms; v_id uuid; v_tok uuid; v_n int; v_order int[]; v_nick text := btrim(p_nickname);
begin
  select * into v_room from rooms where room_code = btrim(p_code);
  if not found then raise exception 'ROOM_NOT_FOUND'; end if;
  if v_room.status = 'finished' then raise exception 'ROOM_FINISHED'; end if;
  if char_length(v_nick) < 1 or char_length(v_nick) > 10 then raise exception 'BAD_NICKNAME'; end if;
  if (select count(*) from players where room_id = v_room.id) >= 60 then raise exception 'ROOM_FULL'; end if;
  if exists (select 1 from players where room_id = v_room.id and nickname = v_nick) then
    raise exception 'NICKNAME_TAKEN';
  end if;
  v_n := jsonb_array_length(v_room.questions);
  select array_agg(i order by random()) into v_order from generate_series(0, v_n - 1) i;
  insert into players(room_id, nickname, kart_type, q_order, current_q)
  values (v_room.id, v_nick, left(coalesce(p_kart, '🐶'), 8), v_order, v_order[1])
  returning id into v_id;
  insert into player_secrets(player_id) values (v_id) returning token into v_tok;
  return jsonb_build_object('player_id', v_id, 'token', v_tok, 'room_id', v_room.id,
                            'status', v_room.status, 'current_q', v_order[1]);
end $$;

-- 아이템 상자: 순위가 낮을수록 좋은 아이템이 잘 나옴 (역전 밸런스)
create or replace function public._roll_item(p_room uuid, p_player uuid) returns text
language plpgsql volatile as $$
declare v_tier text; v_allow boolean; w jsonb; v_total numeric; r numeric; acc numeric := 0; rec record;
begin
  v_tier  := public._tier(p_room, p_player);
  v_allow := coalesce((select (settings->>'allow_attack')::boolean from public.rooms where id = p_room), true);
  w := case v_tier
    when 'top'    then '{"banana":30,"popcorn":10,"water":15,"boost":25,"shield":20}'
    when 'mid'    then '{"banana":20,"popcorn":20,"water":20,"boost":20,"magnet":10,"shield":10}'
    else               '{"popcorn":15,"water":15,"lightning":10,"boost":25,"magnet":25,"shield":10}'
  end::jsonb;
  if not v_allow then w := w - 'banana' - 'popcorn' - 'water' - 'lightning'; end if;
  select sum(value::numeric) into v_total from jsonb_each_text(w);
  r := random() * v_total;
  for rec in select key, value::numeric as val from jsonb_each_text(w) loop
    acc := acc + rec.val;
    if r < acc then return rec.key; end if;
  end loop;
  return 'boost';
end $$;

create or replace function public.submit_answer(p_player_id uuid, p_token uuid, p_question_idx int, p_selected int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v players; v_room rooms; v_now timestamptz := now();
  v_ans int; v_correct boolean; v_n int; v_next int;
  v_before uuid; v_finished boolean := false; v_rank bigint; v_tier text; v_prob numeric; v_new text;
begin
  v := _auth(p_player_id, p_token);
  select * into v_room from rooms where id = v.room_id;

  if v_room.status <> 'racing' then
    return jsonb_build_object('ok', false, 'reason', case when v_room.status = 'waiting' then 'not_started' else 'race_over' end,
                              'server_now', _ms(v_now));
  end if;
  if v_room.settings->>'mode' = 'time'
     and v_now > v_room.started_at + make_interval(secs => coalesce((v_room.settings->>'time_limit')::int, 180)) then
    return jsonb_build_object('ok', false, 'reason', 'time_over', 'server_now', _ms(v_now));
  end if;
  if v.finished_at is not null then
    return jsonb_build_object('ok', false, 'reason', 'finished', 'server_now', _ms(v_now));
  end if;
  if v.stun_until is not null and v.stun_until > v_now then
    return jsonb_build_object('ok', false, 'reason', 'stunned', 'stun_until', _ms(v.stun_until), 'server_now', _ms(v_now));
  end if;
  if p_question_idx is distinct from v.current_q then
    return jsonb_build_object('ok', false, 'reason', 'stale', 'current_q', v.current_q, 'server_now', _ms(v_now));
  end if;

  select (answers->>(p_question_idx::text))::int into v_ans from room_secrets where room_id = v.room_id;
  v_correct := (v_ans = p_selected);
  v_n := jsonb_array_length(v_room.questions);

  if v.answered_count + 1 < v_n then
    v_next := v.q_order[v.answered_count + 2];
  else
    v_next := floor(random() * v_n)::int;
    if v_n > 1 and v_next = v.current_q then v_next := (v_next + 1) % v_n; end if;
  end if;

  v_before := _leader(v.room_id);

  if v_correct then
    update players set
      distance = distance + 100, combo = combo + 1, correct_count = correct_count + 1,
      answered_count = answered_count + 1, current_q = v_next
    where id = v.id returning * into v;
    perform _event(v.room_id, 'boost', format('🚀 [%s]님이 정답을 맞히고 5초 부스터로 질주합니다!', v.nickname), v.id, null);
    v_finished := _after_move(v.id);
    perform _lead_check(v.room_id, v.id, v_before);
    -- 아이템 상자 (칸이 2개 미만일 때): 3콤보마다 확정, 그 외에는 순위별 확률
    if not v_finished and coalesce(array_length(v.items, 1), 0) < 2 then
      v_tier := _tier(v.room_id, v.id);
      v_prob := case v_tier when 'top' then 0.35 when 'mid' then 0.5 else 0.7 end;
      if v.combo % 3 = 0 or random() < v_prob then
        v_new := _roll_item(v.room_id, v.id);
        update players set items = array_append(items, v_new) where id = v.id;
      end if;
    end if;
  else
    update players set
      combo = 0, answered_count = answered_count + 1, current_q = v_next,
      stun_until = v_now + interval '3 seconds'
    where id = v.id returning * into v;
    perform _event(v.room_id, 'banana', format('🍌 [%s]님이 바나나 껍질을 밟고 3초간 미끄러집니다!', v.nickname), v.id, null);
  end if;

  select * into v from players where id = v.id;
  select r.rk into v_rank from _ranked(v.room_id) r where r.id = v.id;

  return jsonb_build_object(
    'ok', true, 'correct', v_correct, 'correct_index', v_ans,
    'distance', v.distance, 'combo', v.combo, 'has_shield', v.has_shield,
    'stun_until', _ms(v.stun_until), 'current_q', v.current_q,
    'items', to_jsonb(v.items), 'new_item', v_new,
    'finished', v.finished_at is not null, 'rank', v_rank, 'server_now', _ms(v_now));
end $$;

-- 공격 1명 적용 (실드가 있으면 막힘)
create or replace function public._hit(p_room uuid, p_actor players, p_target uuid, p_kind text, p_meters int, p_stun_ms int, p_msg text)
returns boolean language plpgsql as $$
declare t players;
begin
  select * into t from players where id = p_target for update;
  if t.has_shield then
    update players set has_shield = false where id = t.id;
    perform _event(p_room, 'shield', format('🛡️ [%s]님이 실드로 [%s]님의 %s 공격을 막아냈습니다!', t.nickname, p_actor.nickname,
      case p_kind when 'banana' then '바나나' when 'popcorn' then '팝콘' when 'attack' then '물폭탄' else '번개' end), p_actor.id, t.id);
    return false;
  end if;
  update players set distance = greatest(0, distance - p_meters),
    stun_until = case when p_stun_ms > 0 then greatest(coalesce(stun_until, now()), now() + make_interval(secs => p_stun_ms / 1000.0)) else stun_until end
  where id = t.id;
  if p_msg is not null then perform _event(p_room, p_kind, p_msg, p_actor.id, t.id); end if;
  return true;
end $$;

-- 아이템 사용: 칸 번호(1~2)를 눌러서 직접 사용. 물폭탄은 대상 선택 필요.
create or replace function public.use_item(p_player_id uuid, p_token uuid, p_slot int, p_target_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v players; t players; v_room rooms; v_item text; v_targets jsonb; v_before uuid;
  v_hit boolean; v_cnt int := 0; v_blocked int := 0; v_rank bigint; v_gain int; rec record;
begin
  v := _auth(p_player_id, p_token);
  select * into v_room from rooms where id = v.room_id;
  if v_room.status <> 'racing' then return jsonb_build_object('ok', false, 'reason', 'race_over'); end if;
  if v.finished_at is not null then return jsonb_build_object('ok', false, 'reason', 'finished'); end if;
  if v.stun_until is not null and v.stun_until > now() then
    return jsonb_build_object('ok', false, 'reason', 'stunned', 'stun_until', _ms(v.stun_until), 'server_now', _ms(now()));
  end if;
  if p_slot is null or p_slot < 1 or p_slot > coalesce(array_length(v.items, 1), 0) then
    return jsonb_build_object('ok', false, 'reason', 'no_item', 'items', to_jsonb(v.items));
  end if;
  v_item := v.items[p_slot];

  -- 대상 확인 (대상이 없으면 아이템을 쓰지 않고 그대로 둠)
  if v_item = 'banana' then
    select p.* into t from players p where p.room_id = v.room_id and p.id <> v.id and p.finished_at is null and p.distance > v.distance
      order by p.distance asc limit 1;
    if not found then return jsonb_build_object('ok', false, 'reason', 'no_target', 'items', to_jsonb(v.items)); end if;
  elsif v_item = 'popcorn' then
    select p.* into t from _ranked(v.room_id) r join players p on p.id = r.id
      where p.id <> v.id and p.finished_at is null order by r.rk limit 1;
    if not found then return jsonb_build_object('ok', false, 'reason', 'no_target', 'items', to_jsonb(v.items)); end if;
    select r.rk into v_rank from _ranked(v.room_id) r where r.id = t.id;
  elsif v_item = 'water' then
    v_targets := _attack_targets(v.id);
    if jsonb_array_length(v_targets) = 0 then return jsonb_build_object('ok', false, 'reason', 'no_target', 'items', to_jsonb(v.items)); end if;
    if p_target_id is null or not exists (select 1 from jsonb_array_elements(v_targets) e where (e->>'id')::uuid = p_target_id) then
      return jsonb_build_object('ok', false, 'reason', 'need_target', 'targets', v_targets, 'items', to_jsonb(v.items));
    end if;
    select * into t from players where id = p_target_id;
  elsif v_item = 'lightning' then
    if not exists (select 1 from players p where p.room_id = v.room_id and p.id <> v.id and p.finished_at is null and p.distance > v.distance) then
      return jsonb_build_object('ok', false, 'reason', 'no_target', 'items', to_jsonb(v.items));
    end if;
  end if;

  -- 아이템 소모
  update players set items = items[1:p_slot - 1] || items[p_slot + 1:] where id = v.id;

  if v_item = 'boost' then
    v_before := _leader(v.room_id);
    update players set distance = distance + 150 where id = v.id;
    perform _event(v.room_id, 'item', format('🚀 [%s]님이 부스터 아이템을 터뜨려 +150m 질주합니다!', v.nickname), v.id, null);
    perform _after_move(v.id); perform _lead_check(v.room_id, v.id, v_before);
  elsif v_item = 'magnet' then
    select p.* into t from players p where p.room_id = v.room_id and p.id <> v.id and p.finished_at is null and p.distance > v.distance
      order by p.distance asc limit 1;
    v_before := _leader(v.room_id);
    if found then
      v_gain := least(greatest(50, t.distance - 10 - v.distance), 300);
      update players set distance = distance + v_gain where id = v.id;
      perform _event(v.room_id, 'item', format('🧲 [%s]님이 자석으로 [%s]님 바로 뒤까지 끌려갑니다! (+%sm)', v.nickname, t.nickname, v_gain), v.id, null);
    else
      v_gain := 100;
      update players set distance = distance + v_gain where id = v.id;
      perform _event(v.room_id, 'item', format('🧲 [%s]님이 자석을 써서 +100m 앞으로 나갑니다!', v.nickname), v.id, null);
    end if;
    perform _after_move(v.id); perform _lead_check(v.room_id, v.id, v_before);
  elsif v_item = 'shield' then
    update players set has_shield = true where id = v.id;
    perform _event(v.room_id, 'item', format('🛡️ [%s]님이 방어막 실드를 장착했습니다!', v.nickname), v.id, null);
  elsif v_item = 'banana' then
    v_hit := _hit(v.room_id, v, t.id, 'banana', 0, 3000, format('🍌 [%s]님이 [%s]님 앞에 바나나를 던졌습니다! (3초 미끄러짐)', v.nickname, t.nickname));
  elsif v_item = 'popcorn' then
    v_hit := _hit(v.room_id, v, t.id, 'popcorn', 50, 0, format('🍿 [%s]님이 날린 팝콘 과자가 %s등 [%s]님의 카트를 강타했습니다! (-50m)', v.nickname, v_rank, t.nickname));
  elsif v_item = 'water' then
    v_hit := _hit(v.room_id, v, t.id, 'attack', 80, 2000, format('💧 [%s]님이 앞선 [%s]님에게 물폭탄을 뿅! (-80m)', v.nickname, t.nickname));
  elsif v_item = 'lightning' then
    for rec in select p.id from players p where p.room_id = v.room_id and p.id <> v.id and p.finished_at is null and p.distance > v.distance loop
      if _hit(v.room_id, v, rec.id, 'lightning_hit', 40, 2000, '⚡') then v_cnt := v_cnt + 1; else v_blocked := v_blocked + 1; end if;
    end loop;
    perform _event(v.room_id, 'lightning', format('⚡ [%s]님이 번개를 내리쳐 앞선 %s명을 모두 멈춰 세웠습니다! (-40m)', v.nickname, v_cnt), v.id, null);
  end if;

  select * into v from players where id = v.id;
  return jsonb_build_object('ok', true, 'item', v_item,
    'blocked', case when v_item in ('banana','popcorn','water') then not v_hit else false end,
    'target_nickname', case when v_item in ('banana','popcorn','water') then t.nickname else null end,
    'hit_count', v_cnt, 'blocked_count', v_blocked,
    'distance', v.distance, 'has_shield', v.has_shield, 'items', to_jsonb(v.items), 'finished', v.finished_at is not null);
end $$;

drop function if exists public.use_attack(uuid, uuid, uuid);
drop function if exists public.open_gift(uuid, uuid);

-- 학생 화면 3초 폴링용 경량 요약
create or replace function public.get_my_rank_summary(p_player_id uuid, p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v players; v_room rooms; v_rank bigint; v_total int; v_top jsonb; v_ahead jsonb; v_behind jsonb;
begin
  select p.* into v from players p join player_secrets s on s.player_id = p.id
  where p.id = p_player_id and s.token = p_token;
  if not found then raise exception 'INVALID_PLAYER'; end if;
  select * into v_room from rooms where id = v.room_id;
  select count(*) into v_total from players where room_id = v.room_id;

  with r as (select * from _ranked(v.room_id)),
       me as (select r.rk from r where r.id = v.id)
  select (select me.rk from me),
         (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'nickname', r.nickname, 'kart_type', r.kart_type,
                  'distance', r.distance, 'finished', r.finished_at is not null) order by r.rk), '[]'::jsonb)
            from r where r.rk <= 3),
         (select jsonb_build_object('id', r.id, 'nickname', r.nickname, 'kart_type', r.kart_type,
                  'distance', r.distance, 'finished', r.finished_at is not null)
            from r, me where r.rk = me.rk - 1),
         (select jsonb_build_object('id', r.id, 'nickname', r.nickname, 'kart_type', r.kart_type,
                  'distance', r.distance, 'finished', r.finished_at is not null)
            from r, me where r.rk = me.rk + 1)
    into v_rank, v_top, v_ahead, v_behind;

  return jsonb_build_object(
    'ok', true, 'status', v_room.status, 'started_at', _ms(v_room.started_at), 'server_now', _ms(now()),
    'settings', v_room.settings, 'total', v_total, 'rank', v_rank,
    'top3', v_top, 'ahead', v_ahead, 'behind', v_behind,
    'me', jsonb_build_object('id', v.id, 'nickname', v.nickname, 'kart_type', v.kart_type,
      'distance', v.distance, 'combo', v.combo, 'has_shield', v.has_shield,
      'stun_until', _ms(v.stun_until), 'items', to_jsonb(v.items),
      'current_q', v.current_q, 'correct_count', v.correct_count, 'answered_count', v.answered_count,
      'finished', v.finished_at is not null),
    'attack_targets', _attack_targets(v.id));
end $$;

-- ---------------------------------------------------------------------
-- 6. 권한: 내부 함수는 외부 호출 차단, 공개 RPC 만 허용
-- ---------------------------------------------------------------------
revoke all on function public._ms(timestamptz)                         from public;
revoke all on function public._ranked(uuid)                             from public;
revoke all on function public._leader(uuid)                             from public;
revoke all on function public._tier(uuid, uuid)                         from public;
revoke all on function public._auth(uuid, uuid)                         from public;
revoke all on function public._event(uuid, text, text, uuid, uuid)      from public;
revoke all on function public._attack_targets(uuid)                     from public;
revoke all on function public._after_move(uuid)                         from public;
revoke all on function public._lead_check(uuid, uuid, uuid)             from public;
revoke all on function public._roll_item(uuid, uuid)                    from public;
revoke all on function public._hit(uuid, public.players, uuid, text, int, int, text) from public;

do $$
declare r text;
begin
  foreach r in array array['anon','authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on function public._ms(timestamptz), public._ranked(uuid), public._leader(uuid),
        public._tier(uuid,uuid), public._auth(uuid,uuid), public._event(uuid,text,text,uuid,uuid),
        public._attack_targets(uuid), public._after_move(uuid), public._lead_check(uuid,uuid,uuid),
        public._roll_item(uuid,uuid), public._hit(uuid,public.players,uuid,text,int,int,text) from %I', r);
      execute format('grant execute on function public.create_room(jsonb,jsonb,jsonb), public.start_race(uuid,uuid),
        public.end_race(uuid,uuid), public.join_room(text,text,text), public.submit_answer(uuid,uuid,int,int),
        public.use_item(uuid,uuid,int,uuid), public.get_my_rank_summary(uuid,uuid) to %I', r);
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 7. Realtime 구독 대상 등록 (교사 화면: players / race_events / rooms)
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.players;     exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.race_events; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.rooms;       exception when duplicate_object then null; end;
  end if;
end $$;

-- 완료! 이제 index.html 의 ⚙️ 연결 설정에 Project URL 과 anon key 를 입력하세요.
