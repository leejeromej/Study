-- 퀴즈 배틀 DB. Supabase SQL Editor 에는 이 파일 대신 setup.sql(스키마+문제)을 붙여넣으세요.
-- 다시 실행하면 방과 문제를 지우고 새로 만듭니다.
-- 테이블은 API에 노출되지 않는 quiz 스키마에 두고, 브라우저는 public 함수만 호출합니다.

drop schema if exists quiz cascade;
create schema quiz;

create table quiz.questions (
  id serial primary key,
  subject text not null check (subject in ('bio','his')),
  unit text not null,
  question text not null,
  answers text[] not null
);

create table quiz.rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  host_id uuid,
  status text not null default 'lobby',       -- lobby | playing | finished
  phase text not null default 'lobby',        -- lobby | ready | question | reveal | vote | finished
  subjects text[] not null,
  base_q int not null,                        -- 처음 정한 총 문제 수
  total_q int not null,                       -- 연장전을 더한 총 문제 수
  overtime int not null default 0,            -- 연장전 회차
  time_limit int not null,                    -- 문제당 초
  q_no int not null default 0,
  deck int[] not null default '{}',
  deck_pos int not null default 0,
  current_qid int,
  phase_started_at timestamptz not null default now(),
  phase_ends_at timestamptz,
  event jsonb,
  event_seq int not null default 0,
  created_at timestamptz not null default now()
);

create table quiz.players (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references quiz.rooms(id) on delete cascade,
  token uuid not null default gen_random_uuid(),
  nickname text not null,
  avatar int not null default 0,
  score int not null default 0,
  correct int not null default 0,
  silence_until int not null default 0,       -- 이 문제 번호까지 대답 불가
  slow_until int not null default 0,          -- 이 문제 번호까지 5초 뒤에 입력 가능
  fog_until int not null default 0,           -- 이 문제 번호까지 문제 글자가 가려짐
  vote boolean,                               -- 연장전 투표
  gone boolean not null default false,
  last_seen timestamptz not null default now(),
  target_id uuid,
  last_wrong_at timestamptz,
  joined_at timestamptz not null default clock_timestamp()
);
create index on quiz.players(room_id);

alter table quiz.questions enable row level security;
alter table quiz.rooms enable row level security;
alter table quiz.players enable row level security;

-- ───────── 내부 함수 ─────────

-- 45초 넘게 소식이 없으면 접속이 끊긴 것으로 봅니다.
create function quiz.present(p quiz.players) returns boolean language sql stable as
$$ select not p.gone and p.last_seen > now() - interval '45 seconds' $$;

-- 정답 비교용 정규화: 대소문자·띄어쓰기·기호·위첨자 차이를 무시
create function quiz.norm(s text) returns text language sql immutable as $$
  select regexp_replace(
           regexp_replace(
             translate(
               replace(replace(replace(lower(coalesce(s,'')), 'ⅲ','3'), 'ⅱ','2'), 'ⅰ','1'),
               '⁰¹²³⁴⁵⁶⁷⁸⁹₀₁₂₃₄₅₆₇₈₉⁺⁻−', '01234567890123456789+--'),
             '[[:space:]·ㆍ・•.,''′’‘`"“”→()\[\]]', '', 'g'),
           '(.)-', '\1', 'g')
$$;

-- 초성 힌트
create function quiz.hint(s text) returns text language plpgsql immutable as $$
declare r text := ''; c text; n int; cho text := 'ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ';
begin
  for i in 1..char_length(s) loop
    c := substr(s, i, 1); n := ascii(c);
    if n between 44032 and 55203 then r := r || substr(cho, (n - 44032) / 588 + 1, 1);
    elsif c in (' ', '·', '-') then r := r || c;
    else r := r || '○';
    end if;
  end loop;
  return r;
end $$;

-- 같은 방 사람들에게 "상태가 바뀌었다"고 알림 (Supabase Realtime). 실패해도 폴링이 따라잡습니다.
create function quiz.notify(p_code text) returns void language plpgsql as $$
begin
  perform realtime.send('{}'::jsonb, 'changed', 'room:' || p_code, false);
exception when others then null;
end $$;

create function quiz.set_phase(p_room uuid, p_phase text, p_seconds numeric) returns void language sql as $$
  update quiz.rooms set phase = p_phase, phase_started_at = now(),
    phase_ends_at = now() + make_interval(secs => p_seconds::double precision) where id = p_room
$$;

create function quiz.push_event(p_room uuid, p_event jsonb) returns void language sql as
$$ update quiz.rooms set event = p_event, event_seq = event_seq + 1 where id = p_room $$;

create function quiz.next_question(p_room uuid) returns void language plpgsql as $$
declare r quiz.rooms;
begin
  select * into r from quiz.rooms where id = p_room;
  if r.deck_pos >= coalesce(array_length(r.deck, 1), 0) then
    select array_agg(id order by random()) into r.deck from quiz.questions where subject = any(r.subjects);
    r.deck_pos := 0;
  end if;
  update quiz.rooms set deck = r.deck, deck_pos = r.deck_pos + 1,
    current_qid = r.deck[r.deck_pos + 1], q_no = q_no + 1, event = null where id = p_room;
  update quiz.players set last_wrong_at = null where room_id = p_room;
  perform quiz.set_phase(p_room, 'question', r.time_limit);
end $$;

create function quiz.finish_game(p_room uuid) returns void language sql as $$
  update quiz.rooms set status = 'finished', phase = 'finished', phase_ends_at = null where id = p_room
$$;

-- 연장전 투표: 접속자의 과반이 찬성하면 true, 과반이 불가능해지면 false, 아직이면 null
create function quiz.vote_result(p_room uuid) returns boolean language sql stable as $$
  select case when count(*) filter (where p.vote) * 2 > count(*) then true
              when count(*) filter (where p.vote is false) * 2 >= count(*) then false end
  from quiz.players p where p.room_id = p_room and quiz.present(p)
$$;

-- 시간이 지난 단계를 다음 단계로 넘깁니다. 반드시 방 row 를 잠근 상태에서 호출합니다.
create function quiz.advance(p_room uuid) returns void language plpgsql as $$
declare r quiz.rooms; due boolean; q quiz.questions; v boolean;
begin
  select * into r from quiz.rooms where id = p_room;
  if r.status <> 'playing' then return; end if;
  if (select count(*) from quiz.players p where p.room_id = p_room and quiz.present(p)) < 2 then
    perform quiz.finish_game(p_room); perform quiz.notify(r.code); return;
  end if;
  due := r.phase_ends_at <= now();

  if r.phase = 'vote' then
    v := quiz.vote_result(p_room);
    if v is null and not due then return; end if;
    if v then
      update quiz.rooms set total_q = total_q + 10, overtime = overtime + 1 where id = p_room;
      perform quiz.push_event(p_room, jsonb_build_object('type','overtime','no', r.overtime + 1));
      perform quiz.set_phase(p_room, 'ready', 4);
    else
      perform quiz.finish_game(p_room);
    end if;
  elsif not due then
    return;
  elsif r.phase = 'ready' then
    perform quiz.next_question(p_room);
  elsif r.phase = 'question' then
    select * into q from quiz.questions where id = r.current_qid;
    perform quiz.push_event(p_room, jsonb_build_object('type','timeout','answer', q.answers[1]));
    perform quiz.set_phase(p_room, 'reveal', 4);
  elsif r.phase = 'reveal' then
    if r.q_no >= r.total_q then
      update quiz.players set vote = null where room_id = p_room;
      perform quiz.set_phase(p_room, 'vote', 20);
    else
      perform quiz.next_question(p_room);
    end if;
  end if;
  perform quiz.notify(r.code);
end $$;

create function quiz.auth(p_code text, p_token uuid) returns quiz.players language plpgsql as $$
declare p quiz.players;
begin
  select pl.* into p from quiz.players pl join quiz.rooms r on r.id = pl.room_id
    where r.code = upper(p_code) and pl.token = p_token and not pl.gone;
  if p.id is null then raise exception 'NOT_IN_ROOM'; end if;
  return p;
end $$;

create function quiz.add_player(p_room uuid, p_nickname text, p_avatar int) returns quiz.players language plpgsql as $$
declare p quiz.players; nick text := left(btrim(coalesce(p_nickname,'')), 10);
begin
  if nick = '' then raise exception 'NICKNAME_REQUIRED'; end if;
  insert into quiz.players(room_id, nickname, avatar) values (p_room, nick, abs(coalesce(p_avatar,0)) % 64) returning * into p;
  return p;
end $$;

-- ───────── 브라우저에서 호출하는 함수 ─────────

create or replace function public.qb_list_rooms() returns jsonb
language plpgsql security definer set search_path = quiz, pg_temp as $$
begin
  -- 10분 넘게 아무도 없는 방 정리
  delete from quiz.rooms r where r.created_at < now() - interval '10 minutes'
    and not exists (select 1 from quiz.players p where p.room_id = r.id and not p.gone and p.last_seen > now() - interval '10 minutes');
  return coalesce((
    select jsonb_agg(x order by x.created_at desc) from (
      select r.code, r.name, r.status, r.subjects, r.base_q, r.created_at,
             count(p.id) filter (where quiz.present(p)) as players
      from quiz.rooms r join quiz.players p on p.room_id = r.id
      group by r.id having count(p.id) filter (where quiz.present(p)) > 0
    ) x), '[]'::jsonb);
end $$;

create or replace function public.qb_create_room(
  p_nickname text, p_avatar int, p_name text, p_subjects text[], p_total int, p_time int) returns jsonb
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare r quiz.rooms; p quiz.players; v_code text; abc text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; subs text[]; n int;
begin
  select array_agg(distinct s) into subs from unnest(p_subjects) s where s in ('bio','his');
  if subs is null then raise exception 'SUBJECT_REQUIRED'; end if;
  loop
    select string_agg(substr(abc, 1 + floor(random() * length(abc))::int, 1), '') into v_code from generate_series(1, 5);
    exit when not exists (select 1 from quiz.rooms where code = v_code);
  end loop;
  n := least(greatest(coalesce(p_total, 20), 1), 100);
  insert into quiz.rooms(code, name, subjects, base_q, total_q, time_limit)
  values (v_code, coalesce(nullif(left(btrim(p_name), 20), ''), '퀴즈 한판'), subs, n, n,
          least(greatest(coalesce(p_time, 20), 5), 90))
  returning * into r;
  p := quiz.add_player(r.id, p_nickname, p_avatar);
  update quiz.rooms set host_id = p.id where id = r.id;
  return jsonb_build_object('code', r.code, 'token', p.token, 'player_id', p.id);
end $$;

create or replace function public.qb_join_room(p_code text, p_nickname text, p_avatar int) returns jsonb
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare r quiz.rooms; p quiz.players;
begin
  select * into r from quiz.rooms where code = upper(btrim(p_code)) for update;
  if r.id is null then raise exception 'ROOM_NOT_FOUND'; end if;
  p := quiz.add_player(r.id, p_nickname, p_avatar);   -- 게임 중에 들어와도 0점으로 바로 참가
  perform quiz.notify(r.code);
  return jsonb_build_object('code', r.code, 'token', p.token, 'player_id', p.id);
end $$;

create or replace function public.qb_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players; r quiz.rooms; q quiz.questions; host_ok boolean; need boolean; question jsonb;
        body text; fogged boolean;
begin
  me := quiz.auth(p_code, p_token);
  select * into r from quiz.rooms where id = me.room_id;
  select exists(select 1 from quiz.players p where p.id = r.host_id and quiz.present(p)) into host_ok;
  need := not host_ok or (r.status = 'playing' and (
            r.phase_ends_at <= now() or (r.phase = 'vote' and quiz.vote_result(r.id) is not null)));
  -- 교착을 피하려고 항상 방 → 플레이어 순서로 잠급니다.
  if need then perform 1 from quiz.rooms where id = r.id for update; end if;
  update quiz.players set last_seen = now() where id = me.id;
  if need then
    update quiz.rooms ro set host_id = coalesce(
        (select p.id from quiz.players p where p.room_id = ro.id and quiz.present(p) order by p.joined_at limit 1), ro.host_id)
      where ro.id = r.id and not exists (select 1 from quiz.players p where p.id = ro.host_id and quiz.present(p));
    perform quiz.advance(r.id);
  end if;
  select * into r from quiz.rooms where id = r.id;
  select * into me from quiz.players where id = me.id;

  if r.phase in ('question','reveal') then
    select * into q from quiz.questions where id = r.current_qid;
    body := q.question;
    fogged := r.phase = 'question' and me.fog_until >= r.q_no;
    if fogged then   -- 안개 저주: 글자 일부를 서버에서 가려서 보냄
      select string_agg(case when c <> ' ' and abs(hashtext(me.id::text || r.q_no || ':' || i)) % 100 < 45
                             then '▒' else c end, '' order by i)
        into body from regexp_split_to_table(q.question, '') with ordinality as t(c, i);
    end if;
    question := jsonb_build_object(
      'subject', q.subject, 'unit', q.unit, 'text', body, 'fogged', fogged,
      'length', char_length(replace(q.answers[1], ' ', '')),
      -- 제한 시간의 60%가 지나면 초성 공개
      'hint', case when r.phase = 'question' and now() >= r.phase_started_at + (r.phase_ends_at - r.phase_started_at) * 0.6
                   then quiz.hint(q.answers[1]) end);
  end if;

  return jsonb_build_object(
    'server_now', now(),
    'me', me.id,
    'my_vote', me.vote,
    'room', jsonb_build_object(
      'code', r.code, 'name', r.name, 'status', r.status, 'phase', r.phase, 'host', r.host_id,
      'subjects', r.subjects, 'base_q', r.base_q, 'total_q', r.total_q, 'overtime', r.overtime,
      'time_limit', r.time_limit, 'q_no', r.q_no,
      'started_at', r.phase_started_at, 'ends_at', r.phase_ends_at),
    'question', question,
    'event', r.event,
    'event_seq', r.event_seq,
    'players', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', p.id, 'nickname', p.nickname, 'avatar', p.avatar, 'score', p.score, 'correct', p.correct,
          'online', quiz.present(p), 'target', p.target_id, 'vote', p.vote,
          -- 남은 저주 문제 수
          'silence', greatest(p.silence_until - r.q_no + (r.phase = 'question')::int, 0),
          'slow', greatest(p.slow_until - r.q_no + (r.phase = 'question')::int, 0),
          'fog', greatest(p.fog_until - r.q_no + (r.phase = 'question')::int, 0)) order by p.joined_at)
      from quiz.players p where p.room_id = r.id and not p.gone), '[]'::jsonb));
end $$;

create or replace function public.qb_start_game(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players; r quiz.rooms;
begin
  me := quiz.auth(p_code, p_token);
  select * into r from quiz.rooms where id = me.room_id for update;
  if r.host_id <> me.id then raise exception 'HOST_ONLY'; end if;
  if r.status = 'playing' then return; end if;
  update quiz.players set last_seen = now() where id = me.id;
  if (select count(*) from quiz.players p where p.room_id = r.id and quiz.present(p)) < 2 then
    raise exception 'NEED_TWO_PLAYERS';
  end if;
  update quiz.players set score = 0, correct = 0, silence_until = 0, slow_until = 0, fog_until = 0,
    vote = null, target_id = null where room_id = r.id;
  update quiz.rooms set status = 'playing', q_no = 0, total_q = base_q, overtime = 0,
    deck = '{}', deck_pos = 0, current_qid = null where id = r.id;
  perform quiz.push_event(r.id, jsonb_build_object('type','start'));
  perform quiz.set_phase(r.id, 'ready', 3);
  perform quiz.notify(r.code);
end $$;

create or replace function public.qb_back_to_lobby(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players; r quiz.rooms;
begin
  me := quiz.auth(p_code, p_token);
  select * into r from quiz.rooms where id = me.room_id for update;
  if r.host_id <> me.id then raise exception 'HOST_ONLY'; end if;
  if r.status <> 'finished' then return; end if;
  update quiz.rooms set status = 'lobby', phase = 'lobby', q_no = 0, overtime = 0, total_q = base_q, event = null where id = r.id;
  update quiz.players set score = 0, correct = 0, silence_until = 0, slow_until = 0, fog_until = 0,
    vote = null, target_id = null where room_id = r.id;
  perform quiz.notify(r.code);
end $$;

create or replace function public.qb_set_target(p_code text, p_token uuid, p_target uuid) returns void
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players;
begin
  me := quiz.auth(p_code, p_token);
  if p_target = me.id or not exists (select 1 from quiz.players where id = p_target and room_id = me.room_id) then return; end if;
  update quiz.players set target_id = p_target where id = me.id;
  perform quiz.notify(upper(p_code));
end $$;

-- 선착 판정: 방 row 를 잠그므로 동시에 맞혀도 한 명만 점수를 얻습니다.
create or replace function public.qb_submit_answer(p_code text, p_token uuid, p_answer text) returns jsonb
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players; r quiz.rooms; q quiz.questions; t quiz.players; curse text;
begin
  me := quiz.auth(p_code, p_token);
  select * into r from quiz.rooms where id = me.room_id for update;
  update quiz.players set last_seen = now() where id = me.id returning * into me;
  if r.status <> 'playing' or r.phase <> 'question' or clock_timestamp() > r.phase_ends_at then
    return jsonb_build_object('result','late');
  end if;
  if me.silence_until >= r.q_no then return jsonb_build_object('result','silenced'); end if;
  if me.slow_until >= r.q_no and clock_timestamp() < r.phase_started_at + interval '5 seconds' then
    return jsonb_build_object('result','slowed');
  end if;
  if me.last_wrong_at > clock_timestamp() - interval '1 second' then return jsonb_build_object('result','cooldown'); end if;

  select * into q from quiz.questions where id = r.current_qid;
  if quiz.norm(p_answer) = '' or not exists (select 1 from unnest(q.answers) a where quiz.norm(a) = quiz.norm(p_answer)) then
    update quiz.players set last_wrong_at = clock_timestamp() where id = me.id;
    return jsonb_build_object('result','wrong');
  end if;

  -- 조준한 상대가 없거나 나갔으면 무작위
  select * into t from quiz.players p
    where p.id = me.target_id and p.room_id = r.id and p.id <> me.id and quiz.present(p);
  if t.id is null then
    select * into t from quiz.players p
      where p.room_id = r.id and p.id <> me.id and quiz.present(p) order by random() limit 1;
  end if;

  update quiz.players set score = score + 1, correct = correct + 1 where id = me.id;
  if t.id is not null then
    curse := (array['silence','minus','steal','slow','fog'])[1 + floor(random() * 5)::int];
    if curse = 'silence' then update quiz.players set silence_until = r.q_no + 2 where id = t.id;
    elsif curse = 'slow' then update quiz.players set slow_until = r.q_no + 2 where id = t.id;
    elsif curse = 'fog' then update quiz.players set fog_until = r.q_no + 2 where id = t.id;
    else
      update quiz.players set score = score - 1 where id = t.id;
      if curse = 'steal' then update quiz.players set score = score + 1 where id = me.id; end if;
    end if;
  end if;
  perform quiz.push_event(r.id, jsonb_build_object(
    'type','hit', 'attacker', me.id, 'attacker_name', me.nickname, 'target', t.id, 'target_name', t.nickname,
    'curse', curse, 'answer', q.answers[1]));
  perform quiz.set_phase(r.id, 'reveal', 4);
  perform quiz.notify(r.code);
  return jsonb_build_object('result','correct');
end $$;

create or replace function public.qb_vote(p_code text, p_token uuid, p_yes boolean) returns void
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players; r quiz.rooms;
begin
  me := quiz.auth(p_code, p_token);
  select * into r from quiz.rooms where id = me.room_id for update;
  if r.phase <> 'vote' then return; end if;
  update quiz.players set vote = p_yes, last_seen = now() where id = me.id;
  perform quiz.advance(r.id);
  perform quiz.notify(r.code);
end $$;

create or replace function public.qb_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = quiz, pg_temp as $$
declare me quiz.players; r quiz.rooms;
begin
  me := quiz.auth(p_code, p_token);
  select * into r from quiz.rooms where id = me.room_id for update;
  update quiz.players set gone = true where id = me.id;
  if not exists (select 1 from quiz.players p where p.room_id = r.id and quiz.present(p)) then
    delete from quiz.rooms where id = r.id;
    return;
  end if;
  if r.host_id = me.id then
    update quiz.rooms set host_id = (select p.id from quiz.players p where p.room_id = r.id and quiz.present(p) order by p.joined_at limit 1)
      where id = r.id;
  end if;
  perform quiz.advance(r.id);
  perform quiz.notify(r.code);
end $$;

grant execute on function
  public.qb_list_rooms(),
  public.qb_create_room(text,int,text,text[],int,int),
  public.qb_join_room(text,text,int),
  public.qb_get_state(text,uuid),
  public.qb_start_game(text,uuid),
  public.qb_back_to_lobby(text,uuid),
  public.qb_set_target(text,uuid,uuid),
  public.qb_submit_answer(text,uuid,text),
  public.qb_vote(text,uuid,boolean),
  public.qb_leave_room(text,uuid)
to anon, authenticated;
