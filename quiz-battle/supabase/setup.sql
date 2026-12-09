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

insert into quiz.questions(subject,unit,question,answers) values
('bio','DNA 복제(판서)','복제 분기점에서 DNA 이중 나선을 푸는 효소는?',array['헬리케이스','헬리카아제']),
('bio','DNA 복제(판서)','풀린 단일 가닥이 다시 붙지 않도록 안정화하는 단백질은?',array['단일 가닥 결합 단백질','SSB','SSBP']),
('bio','DNA 복제(판서)','DNA 합성 시작에 필요한 RNA 프라이머를 만드는 효소는?',array['프라이메이스','프리메이스']),
('bio','DNA 복제(판서)','지연 가닥의 오카자키 절편 사이를 이어 주는 효소는?',array['DNA 연결 효소','연결 효소','리가아제','리게이스','라이게이스','DNA ligase']),
('bio','DNA 복제(판서)','원핵생물에서 RNA 프라이머를 제거하고 DNA로 바꾸는 효소는? (DNA 중합효소 ○)',array['DNA 중합효소 Ⅰ','중합효소 1','1','I','Ⅰ']),
('bio','DNA 복제(판서)','원핵생물에서 선도 가닥과 지연 가닥을 합성하는 주된 효소는? (DNA 중합효소 ○)',array['DNA 중합효소 Ⅲ','중합효소 3','3','III','Ⅲ']),
('bio','DNA 복제(판서)','지연 가닥에서 불연속적으로 합성되는 짧은 DNA 조각은?',array['오카자키 절편','오카자키','오카자키 조각']),
('bio','DNA 복제(판서)','DNA 중합효소의 재료가 되는 물질의 약자는?',array['dNTP']),
('bio','DNA 복제(판서)','RNA 중합효소의 재료가 되는 물질의 약자는?',array['NTP']),
('bio','DNA 복제(판서)','DNA와 RNA 중합효소가 새 가닥을 합성하는 방향은? (예: ○′→○′)',array['5′→3′','5-3','5''→3''']),
('bio','전사·번역(판서)','진핵생물에서 특수 전사 인자(활성자)가 결합하는 원거리 조절 부위는?',array['인핸서']),
('bio','전사·번역(판서)','진핵생물에서 보편 전사 인자가 결합하는 DNA 부위는?',array['프로모터','TATA 상자','TATA box']),
('bio','전사·번역(판서)','인핸서의 활성자와 보편 전사 인자를 이어 주는 단백질은? (○○○ 단백질)',array['매개자 단백질','매개자','mediator']),
('bio','전사·번역(판서)','원핵생물 mRNA에서 16S rRNA가 결합하는 서열은?',array['샤인-달가노 서열','샤인 달가노']),
('bio','전사·번역(판서)','원핵생물의 개시 tRNA가 운반하는 아미노산은?',array['포밀메싸이오닌','포르밀메싸이오닌','fMet','포밀메티오닌','포르밀메티오닌']),
('bio','전사·번역(판서)','번역이 시작될 때 개시 tRNA가 자리 잡는 리보솜의 자리는?',array['P자리','P']),
('bio','전사·번역(판서)','새 아미노아실 tRNA가 들어오는 리보솜의 자리는?',array['A자리','A']),
('bio','전사·번역(판서)','빈 tRNA가 빠져나가는 리보솜의 자리는?',array['E자리','E']),
('bio','전사·번역(판서)','원핵생물 리보솜의 크기는? (○○S)',array['70S','70']),
('bio','전사·번역(판서)','진핵생물 리보솜의 크기는? (○○S)',array['80S','80']),
('bio','유전체','한 생물체가 가진 모든 유전 정보를 무엇이라 하는가?',array['유전체','게놈','genome']),
('bio','유전체','진핵세포 DNA가 감겨 뉴클레오솜을 이루는 단백질은?',array['히스톤']),
('bio','유전체','진핵생물 유전자에서 단백질을 암호화하는 부분은?',array['엑손']),
('bio','유전체','1차 전사체에서 RNA 가공 중 제거되는 비암호화 부분은?',array['인트론']),
('bio','유전체','원핵생물에서 주염색체와 별도로 존재하는 작은 원형 DNA는?',array['플라스미드']),
('bio','유전체','동일하거나 유사한 유전자가 여러 개 모여 있는 것을 무엇이라 하는가?',array['다유전자군','다중 유전자군','multigene family']),
('bio','DNA가 유전 물질','폐렴 쌍구균으로 형질 전환 현상을 처음 확인한 과학자는?',array['그리피스']),
('bio','DNA가 유전 물질','분해 효소 실험으로 형질 전환 물질이 DNA임을 밝힌 과학자는?',array['에이버리']),
('bio','DNA가 유전 물질','폐렴 쌍구균 중 피막이 있어 병원성을 띠는 것은? (○형균)',array['S형균','S','S형']),
('bio','DNA가 유전 물질','허시·체이스 실험에서 ³²P로 표지되는 파지의 성분은?',array['DNA']),
('bio','DNA가 유전 물질','허시·체이스 실험에서 파지의 단백질을 표지하는 동위 원소는?',array['35S','³⁵S','S35','황35','황']),
('bio','DNA가 유전 물질','세균에 기생하여 증식하는 바이러스를 무엇이라 하는가?',array['박테리오파지','파지']),
('bio','DNA가 유전 물질','DNA에는 있지만 단백질에는 거의 없어 파지 표지에 쓰는 원소는? (원소 기호나 이름)',array['P','인']),
('bio','핵산의 구조','DNA를 구성하는 당은?',array['디옥시리보스','데옥시리보스']),
('bio','핵산의 구조','아데닌과 구아닌처럼 고리가 2개인 염기 계열은?',array['퓨린']),
('bio','핵산의 구조','사이토신, 타이민, 유라실처럼 고리가 1개인 염기 계열은?',array['피리미딘']),
('bio','핵산의 구조','뉴클레오타이드끼리 연결하는 공유 결합의 이름은? (○○○○○○ 결합)',array['포스포다이에스터 결합','포스포디에스테르','인산다이에스터','인산이에스테르']),
('bio','핵산의 구조','G와 C 사이의 수소 결합은 몇 개?',array['3개','3']),
('bio','핵산의 구조','A와 T 사이의 수소 결합은 몇 개?',array['2개','2']),
('bio','핵산의 구조','DNA에서 A=T, G=C라는 법칙을 발견한 사람의 이름을 딴 법칙은? (○○○ 법칙)',array['샤가프 법칙','샤가프']),
('bio','핵산의 구조','DNA 이중 나선 모형을 제안한 사람은 왓슨과 누구?',array['크릭']),
('bio','핵산의 구조','DNA 두 가닥의 방향이 서로 반대인 구조를 무엇이라 하는가?',array['역평행','역평행 구조']),
('bio','핵산의 구조','DNA 이중 나선 1회전에는 염기쌍이 몇 쌍 들어 있는가?',array['10쌍','10','10개']),
('bio','핵산의 구조','DNA 이중 나선이 절반 풀리는 온도(융해 온도)의 기호는?',array['Tm']),
('bio','핵산의 구조','가열 등으로 DNA 두 가닥이 단일 가닥으로 분리되는 현상은?',array['변성']),
('bio','메셀슨·스탈','메셀슨과 스탈이 증명한 DNA 복제 방식은?',array['반보존적 복제','반보존적','반보존']),
('bio','메셀슨·스탈','메셀슨·스탈 실험에서 DNA를 표지하는 데 쓴 원소는?',array['질소','N','15N']),
('bio','메셀슨·스탈','¹⁵N DNA를 ¹⁴N 배지에서 1회 분열시켰을 때(G₁) 탈락하는 복제 모델은?',array['보존적 복제','보존적','보존']),
('bio','메셀슨·스탈','G₂ 결과로 탈락하는 복제 모델은?',array['분산적 복제','분산적','분산']),
('bio','메셀슨·스탈','메셀슨·스탈 실험에서 DNA를 무게별로 나눈 방법은? (○○ ○○ 원심 분리)',array['밀도 구배 원심 분리','밀도 구배']),
('bio','복제 과정','DNA 중합효소는 새 뉴클레오타이드를 가닥의 어느 작용기에 붙이는가?',array['3′-OH','3''OH','3′ 하이드록시기','3번 탄소 OH']),
('bio','복제 과정','복제 분기점 앞쪽의 꼬임을 풀어 주는 효소는?',array['회전 효소','위상이성질화효소','토포아이소머레이스','토포이소머라아제']),
('bio','복제 과정','선형 DNA 말단에 짧은 서열이 반복되어 있는 부분은?',array['텔로미어','말단소립']),
('bio','복제 과정','짧아진 DNA 말단을 늘려 주는 효소는?',array['텔로머레이스','텔로머라제','말단소립 복원효소']),
('bio','복제 과정','DNA 복제가 시작되는 특정 지점을 무엇이라 하는가?',array['복제 원점','복제 기점']),
('bio','유전자와 단백질','붉은빵곰팡이 실험으로 1유전자 1효소설을 제안한 사람은 테이텀과 누구?',array['비들']),
('bio','유전자와 단백질','DNA→RNA→단백질로 유전 정보가 흐른다는 원리는?',array['중심 원리','중심설','센트럴 도그마']),
('bio','유전자와 단백질','RNA를 주형으로 DNA를 합성하는 과정은?',array['역전사']),
('bio','유전자와 단백질','유전 정보를 단백질에서 단백질로 전달해 광우병을 일으키는 물질은?',array['프라이온','프리온']),
('bio','유전자와 단백질','짧은 RNA가 mRNA를 분해하거나 번역을 막는 현상은?',array['RNA 간섭','RNAi']),
('bio','유전자와 단백질','하나의 mRNA에 여러 리보솜이 붙은 구조는?',array['폴리솜','폴리리보솜']),
('bio','전사·RNA 가공','RNA 중합효소가 결합해 전사를 시작하는 DNA 부위는?',array['프로모터']),
('bio','전사·RNA 가공','RNA 가공에서 5′ 말단에 붙이는 변형된 뉴클레오타이드 구조는? (5′ ○)',array['캡','5′ 캡','cap']),
('bio','전사·RNA 가공','mRNA 3′ 말단에 붙는 아데닌 반복 구조는?',array['폴리 A 꼬리','poly A','poly A tail','폴리A']),
('bio','전사·RNA 가공','인트론을 제거하고 엑손을 잇는 과정은?',array['스플라이싱','RNA 스플라이싱','splicing']),
('bio','전사·RNA 가공','snRNP 등이 모여 스플라이싱을 수행하는 복합체는?',array['스플라이세오좀','스플라이소좀','스플라이소솜']),
('bio','전사·RNA 가공','아미노산을 리보솜으로 운반하는 RNA는?',array['tRNA','운반 RNA']),
('bio','유전부호·번역','mRNA에서 아미노산 하나를 지정하는 3염기 조합은?',array['코돈']),
('bio','유전부호·번역','코돈과 상보적으로 결합하는 tRNA의 3염기 조합은?',array['안티코돈']),
('bio','유전부호·번역','개시 코돈의 염기 서열은?',array['AUG']),
('bio','유전부호·번역','64개 코돈 중 아미노산을 지정하는 코돈은 몇 개?',array['61개','61']),
('bio','유전부호·번역','종결 코돈은 몇 개인가?',array['3개','3']),
('bio','유전부호·번역','종결 코돈이 오면 리보솜 A자리에 결합하는 단백질은?',array['방출 인자']),
('bio','유전부호·번역','하나의 tRNA가 여러 코돈을 인지할 수 있음을 설명하는 가설은? (○○ 가설)',array['워블 가설','워블','wobble']),
('bio','유전부호·번역','낫모양 적혈구 빈혈증에서 글루탐산 대신 들어가는 아미노산은?',array['발린','Val']),
('bio','유전부호·번역','염기 치환으로 코돈이 종결 코돈이 되는 돌연변이는? (○○○ 돌연변이)',array['넌센스 돌연변이','넌센스','난센스']),
('bio','유전부호·번역','염기가 삽입·결실되어 그 뒤의 번역틀이 바뀌는 돌연변이는?',array['틀이동 돌연변이','틀이동','번역틀 이동','frameshift']),
('bio','원핵 발현 조절','프로모터·작동 부위·구조 유전자로 이루어진 원핵생물의 발현 단위는?',array['오페론']),
('bio','원핵 발현 조절','오페론에서 억제 단백질이 결합하는 DNA 부위는?',array['작동 부위','작동자','operator']),
('bio','원핵 발현 조절','젖당 오페론에서 억제자와 결합해 불활성화시키는 젖당의 이성질체는?',array['알로락토오스','알로락토스','젖당 이성질체']),
('bio','원핵 발현 조절','젖당을 포도당과 갈락토오스로 분해하는 효소는?',array['β-갈락토시데이스','베타 갈락토시데이스','갈락토시데이스','베타갈락토시다아제','젖당 분해 효소']),
('bio','원핵 발현 조절','트립토판 오페론에서 트립토판은 무엇으로 작용하는가?',array['보조 억제자','보조억제물질']),
('bio','원핵 발현 조절','포도당·젖당 혼합 배지에서 대장균이 두 번 나눠 자라는 현상은? (○○○○적 생장)',array['이중영양적 생장','이중영양','이중 영양 생장','diauxic']),
('bio','진핵 발현 조절','전사가 가능한 풀어진 상태의 염색질은?',array['진정 염색질','유크로마틴']),
('bio','진핵 발현 조절','히스톤에 어떤 작용기가 붙으면 염색질이 느슨해지는가?',array['아세틸기','아세틸','아세틸화']),
('bio','진핵 발현 조절','DNA의 사이토신에 붙어 전사를 억제하는 작용기는?',array['메틸기','메틸','메틸화']),
('bio','진핵 발현 조절','염기 서열 변화 없이 염색질 변형이 다음 세대에 전달되는 유전은?',array['후성 유전','후생 유전']),
('bio','진핵 발현 조절','분해될 단백질에 붙는 표지 단백질은?',array['유비퀴틴']),
('bio','진핵 발현 조절','표지된 단백질을 분해하는 거대 복합체는?',array['프로테아좀','프로테아솜']),
('bio','진핵 발현 조절','분비 단백질의 신호 펩타이드를 인식하는 입자의 약자는?',array['SRP','신호 인식 입자']),
('bio','진핵 발현 조절','한 1차 전사체에서 엑손 조합을 달리해 여러 mRNA를 만드는 과정은? (○○○ 스플라이싱)',array['선택적 스플라이싱','선택적 RNA 스플라이싱','대체 스플라이싱']),
('bio','발생','식물 세포 하나에서 완전한 개체를 만들 수 있는 능력은?',array['전형성능','전형성']),
('bio','발생','식물 조직 배양에서 생기는 미분화 세포 덩어리는?',array['캘러스','칼루스']),
('bio','발생','근육 세포 분화를 결정하는 핵심 조절 유전자는?',array['MyoD','마이오디']),
('bio','발생','초파리 배아 앞쪽에서 머리 형성을 지정하는 모계 영향 유전자는?',array['bicoid','비코이드']),
('bio','발생','ABC 모델에서 B와 C가 함께 발현되는 곳에 생기는 꽃 기관은?',array['수술']),
('bio','발생','ABC 모델에서 A만 발현되는 곳에 생기는 꽃 기관은?',array['꽃받침']),
('bio','DNA 기술','DNA 특정 부위를 짧은 시간에 대량 증폭하는 기술의 약자는?',array['PCR','중합효소 연쇄 반응']),
('bio','DNA 기술','PCR에 쓰는 내열성 DNA 중합효소는? (○○ 중합효소)',array['Taq 중합효소','Taq','Taq polymerase','택']),
('bio','DNA 기술','전기 영동에서 DNA는 어느 극으로 이동하는가? (○극)',array['양극','+','+극','(+)극','플러스극']),
('bio','DNA 기술','DNA의 특정 염기 서열을 인식해 자르는 효소는?',array['제한 효소']),
('bio','DNA 기술','제한 효소로 엇갈리게 잘려 생기는 단일 가닥 말단은?',array['점착 말단']),
('bio','DNA 기술','목적 유전자를 숙주 세포로 옮기는 DNA 운반체를 무엇이라 하는가?',array['벡터','운반체','vector']),
('bio','DNA 기술','mRNA를 역전사해 만든, 인트론이 없는 DNA는?',array['cDNA','상보적 DNA']),
('bio','DNA 기술','생어 염기 서열 분석법에서 DNA 합성을 멈추게 하는 뉴클레오타이드의 약자는?',array['ddNTP']),
('bio','DNA 기술','B림프구와 암세포를 융합해 얻는, 한 종류의 항원 결정기에만 반응하는 항체는?',array['단일 클론 항체','단클론 항체','단일 항체']),
('bio','선천성 면역','바이러스 감염 세포와 암세포를 직접 죽이는 선천성 면역 세포는?',array['자연살생세포','NK세포','자연 살해 세포']),
('bio','선천성 면역','바이러스 증식을 억제하는, 감염 세포가 분비하는 단백질은?',array['인터페론']),
('bio','선천성 면역','염증 반응에서 비만세포가 분비하는 물질은?',array['히스타민']),
('bio','선천성 면역','약 30종의 혈장 단백질이 연쇄 반응해 미생물을 용해하는 체계는?',array['보체계','보체']),
('bio','선천성 면역','병원체의 공통 특징을 인식하는 식세포 수용체의 약자는?',array['TLR','톨 유사 수용체','toll like receptor']),
('bio','적응 면역','골수에서 생긴 림프구 중 흉선에서 성숙하는 세포는?',array['T세포','T림프구','T']),
('bio','적응 면역','B세포가 분화해 항체를 분비하는 세포는?',array['형질 세포','형질세포']),
('bio','적응 면역','항원 수용체가 특이적으로 결합하는 항원의 부위는?',array['에피톱','에피토프','항원 결정기','항원 결정부']),
('bio','적응 면역','T세포에 항원 조각을 제시하는 숙주 세포 단백질의 약자는?',array['MHC','주조직적합성복합체']),
('bio','적응 면역','도움 T세포 표면의 보조 단백질은? (CD○)',array['CD4','4']),
('bio','적응 면역','세포독성 T세포 표면의 보조 단백질은? (CD○)',array['CD8','8']),
('bio','적응 면역','세포독성 T세포가 감염 세포막에 구멍을 내는 단백질은?',array['퍼포린']),
('bio','적응 면역','HIV가 주로 감염시키는 세포는?',array['도움 T세포','보조 T세포','helper T','CD4 T세포']),
('bio','적응 면역','태반이나 모유로 항체를 받아 얻는 면역은?',array['수동 면역']),
('bio','신경·막전위','신경세포의 휴지 막전위 대표값은 약 몇 mV인가?',array['-70','−70','-70mV','마이너스 70']),
('bio','신경·막전위','Na⁺-K⁺ 펌프는 Na⁺ 3개를 내보내고 K⁺ 몇 개를 들여오는가?',array['2개','2']),
('bio','신경·막전위','막전위가 휴지 전위보다 더 음(−)이 되는 현상은?',array['과분극']),
('bio','신경·막전위','Na⁺ 유입으로 막전위가 덜 음이 되는 현상은?',array['탈분극']),
('bio','신경·막전위','반응을 일으키는 데 필요한 최소한의 자극 세기는?',array['역치','문턱값']),
('bio','신경·막전위','역치 이상이면 같은 크기의 활동 전위가 생긴다는 법칙은?',array['실무율','all or none']),
('bio','활동전위·시냅스','활동 전위 직후 새 활동 전위가 생기지 않는 시기는?',array['불응기']),
('bio','활동전위·시냅스','수초가 있는 신경에서 랑비에 결절을 건너뛰며 전도되는 방식은?',array['도약 전도']),
('bio','활동전위·시냅스','말초신경계에서 수초를 만드는 세포는?',array['슈반 세포','슈반']),
('bio','활동전위·시냅스','보툴리눔 독소가 방출을 막는 신경전달물질은?',array['아세틸콜린']),
('bio','활동전위·시냅스','뇌의 대표적인 억제성 신경전달물질의 약자는?',array['GABA','가바']),
('bio','신경계','교감신경의 신경절 후 신경세포가 분비하는 물질은?',array['노르에피네프린','노르아드레날린']),
('bio','신경계','무릎 반사의 중추는?',array['척수']),
('bio','신경계','뇌와 척수를 묶어 무엇이라 하는가?',array['중추신경계','중추 신경','CNS']),
('his','1930년대 무장 투쟁','쌍성보·대전자령 전투에서 승리한 한국 독립군의 총사령관은?',array['지청천','이청천']),
('his','1930년대 무장 투쟁','영릉가·흥경성 전투에서 승리한 조선 혁명군의 총사령관은?',array['양세봉']),
('his','1930년대 무장 투쟁','남만주에서 중국군과 연합해 영릉가 전투를 치른 부대는?',array['조선 혁명군']),
('his','1930년대 무장 투쟁','1937년 동북 항일 연군의 한국인 유격대가 국내로 들어와 일제 행정 기관을 공격한 전투는?',array['보천보 전투','보천보']),
('his','1930년대 무장 투쟁','1935년 난징에서 결성된 중국 관내 최대 규모의 통일 전선 정당은?',array['조선 민족 혁명당','민족 혁명당']),
('his','1930년대 무장 투쟁','1938년 중국 관내에서 결성된 최초의 한국인 무장 부대는?',array['조선 의용대']),
('his','임시 정부','1940년 대한민국 임시 정부가 정착한 도시는?',array['충칭','중경']),
('his','임시 정부','1940년 충칭에서 창설된 대한민국 임시 정부의 정규군은?',array['한국광복군','광복군']),
('his','임시 정부','대한민국 건국 강령의 바탕이 된 조소앙의 사상은?',array['삼균주의']),
('his','임시 정부','정치·경제·교육의 균등을 주장한 삼균주의를 정립한 인물은?',array['조소앙']),
('his','임시 정부','한국광복군이 미국 OSS와 함께 준비했으나 일제 항복으로 무산된 작전은? (○○ ○○ 작전)',array['국내 진공 작전','국내 정진 작전','독수리 작전']),
('his','임시 정부','1940년 개편된 임시 정부에서 주석으로 선출된 인물은?',array['김구','백범']),
('his','광복 직전','1942년 화북에서 사회주의자들이 중심이 되어 결성한 단체는?',array['화북 조선 독립 동맹','조선 독립 동맹']),
('his','광복 직전','1944년 국내에서 조선 건국 동맹을 결성한 인물은?',array['여운형','몽양']),
('his','광복 직전','1943년 한국의 독립을 최초로 약속한 국제 회담은?',array['카이로 회담','카이로']),
('his','광복 직전','1945년 2월 소련의 대일전 참전을 비밀리에 합의한 회담은?',array['얄타 회담','얄타']),
('his','광복 직전','1945년 7월 일본의 무조건 항복을 촉구하고 카이로 선언 이행을 재확인한 선언은?',array['포츠담 선언','포츠담']),
('his','냉전','1947년 공산주의 확산을 막겠다고 선언한 미국의 외교 원칙은? (○○○ ○○○)',array['트루먼 독트린']),
('his','냉전','전쟁으로 폐허가 된 유럽 경제를 재건하려는 미국의 계획은?',array['마셜 플랜','마샬 플랜']),
('his','냉전','미국 중심 진영이 소련에 대항해 만든 군사 동맹은?',array['북대서양 조약 기구','NATO','나토']),
('his','냉전','1951년 일본이 주권을 회복하게 된 강화 조약은?',array['샌프란시스코 강화 조약','샌프란시스코 조약','샌프란시스코']),
('his','광복과 38도선','광복 직후 여운형이 좌우익을 아울러 조직한 단체는?',array['조선 건국 준비 위원회','건국 준비 위원회','건준']),
('his','광복과 38도선','건국 준비 위원회가 미군 진주를 앞두고 수립을 선포한 것은?',array['조선 인민 공화국','인민 공화국','인공']),
('his','광복과 38도선','38도선 이북에서 소련군이 행정권을 넘겨준 조직은?',array['인민 위원회']),
('his','광복과 38도선','광복 후 38도선 이남에서 미군이 설치해 직접 통치한 기구는?',array['군정청','미군정','미군정청']),
('his','모스크바 3상 회의','1945년 12월 한반도에 임시 정부 수립과 신탁 통치를 결정한 회의는?',array['모스크바 3국 외상 회의','모스크바 삼국 외상 회의','모스크바 3상 회의','3상 회의']),
('his','모스크바 3상 회의','모스크바 3국 외상 회의에서 정한 신탁 통치 기간은 최대 몇 년?',array['5년','5']),
('his','모스크바 3상 회의','임시 정부 수립을 협의하기 위해 미국과 소련이 설치한 기구는?',array['미·소 공동 위원회','미소 공위','미소 공동 위원회']),
('his','통일 정부 노력','1946년 남한만의 임시 정부 수립을 주장한 이승만의 발언은? (○○ 발언)',array['정읍 발언','정읍']),
('his','통일 정부 노력','여운형과 함께 좌우 합작 위원회를 이끈 중도 우파 인물은?',array['김규식']),
('his','통일 정부 노력','1946년 10월 좌우 합작 위원회가 발표한 원칙은?',array['좌우 합작 7원칙','7원칙']),
('his','통일 정부 노력','유엔 총회가 결정한 남북한 총선거 방식의 기준은? (○○ 비례)',array['인구 비례','인구']),
('his','통일 정부 노력','1948년 4월 남북 협상을 위해 김규식과 함께 평양에 간 인물은?',array['김구','백범']),
('his','통일 정부 노력','1948년 단독 선거 반대를 내세운 무장봉기와 진압 과정에서 많은 민간인이 희생된 사건은?',array['제주 4·3 사건','4·3 사건','43','제주 43']),
('his','통일 정부 노력','제주 4·3 사건을 다룬 현기영의 소설은?',array['순이삼촌','순이 삼촌']),
('his','정부 수립','우리 역사상 최초의 민주 선거는? (월·일 포함)',array['5·10 총선거','510 총선거','5·10 선거','5.10']),
('his','정부 수립','5·10 총선거로 구성되어 헌법을 만든 국회는?',array['제헌 국회','제헌 의회']),
('his','정부 수립','제헌 국회에서 초대 부통령으로 선출된 인물은?',array['이시영']),
('his','정부 수립','제헌 헌법이 공포된 날은? (○월 ○일)',array['7월 17일','7·17','717']),
('his','정부 수립','1948년 9월 9일 북한이 수립을 선포한 국가의 정식 명칭은?',array['조선 민주주의 인민 공화국']),
('his','정부 수립','북한 토지 개혁의 방식은? (○○ 몰수 ○○ 분배)',array['무상 몰수 무상 분배','무상 무상','무상']),
('his','친일 청산·농지 개혁','1948년 10월 ''제주 출동 반대''를 내세워 일어난 사건은?',array['여수·순천 10·19 사건','여수 순천 사건','여순 사건','여수 순천 10 19']),
('his','친일 청산·농지 개혁','여수·순천 사건을 계기로 1948년 12월에 제정된 법은?',array['국가 보안법','보안법']),
('his','친일 청산·농지 개혁','친일파 청산을 위해 제헌 국회가 설치한 특별 위원회의 줄임말은?',array['반민 특위','반민족 행위 특별 조사 위원회']),
('his','친일 청산·농지 개혁','반민 특위 소속 의원들을 공산당과 내통했다며 구속한 사건은? (국회 ○○○ 사건)',array['국회 프락치 사건','프락치']),
('his','친일 청산·농지 개혁','남한 농지 개혁의 방식은? (○○ 매입 ○○ 분배)',array['유상 매입 유상 분배','유상 유상','유상']),
('his','친일 청산·농지 개혁','남한 농지 개혁에서 한 가구당 소유 상한은 몇 정보?',array['3정보','3']),
('his','친일 청산·농지 개혁','''농사짓는 사람이 농지를 소유한다''는 원칙을 뜻하는 사자성어는?',array['경자유전']),
('his','6·25 전쟁','1950년 한반도를 태평양 방위선에서 제외한다고 밝힌 선언은?',array['애치슨 선언','애치슨 라인']),
('his','6·25 전쟁','국군과 유엔군이 전세를 뒤집고 서울을 되찾은 작전은?',array['인천 상륙 작전']),
('his','6·25 전쟁','중국군 개입으로 서울을 다시 빼앗기고 물러난 일은?',array['1·4 후퇴','14 후퇴']),
('his','6·25 전쟁','정전 협상에서 가장 큰 쟁점 중 하나로, 유엔군이 ''자유 의사''를 주장한 문제는?',array['포로 송환','포로 송환 문제']),
('his','6·25 전쟁','이승만 정부가 정전에 반대하며 일방적으로 석방한 포로는?',array['반공 포로']),
('his','6·25 전쟁','정전 협정으로 군사 분계선 양쪽에 설정된 지대는?',array['비무장 지대','DMZ']),
('his','6·25 전쟁','정전 협정이 체결된 해는?',array['1953년','1953']),
('his','6·25 전쟁','1953년 한국과 미국이 맺어 미군이 계속 주둔하게 된 조약은?',array['한·미 상호 방위 조약','상호 방위 조약']),
('his','전후 남북한','1952년 임시 수도 부산에서 대통령 직선제를 도입한 개헌은?',array['발췌 개헌']),
('his','전후 남북한','1954년 ''반올림'' 논리로 통과시킨 개헌은?',array['사사오입 개헌','사사오입']),
('his','전후 남북한','평화 통일을 주장하며 진보당을 만들었다가 사형당한 인물은?',array['조봉암']),
('his','전후 남북한','미국 원조를 바탕으로 성장한 밀가루·설탕·면직물 산업은?',array['삼백 산업','3백 산업']),
('his','전후 남북한','북한이 1956년부터 추진한 대중 노동력 동원 운동은?',array['천리마 운동','천리마']),
('his','4·19 혁명','1960년 4·19 혁명의 직접적인 원인이 된 선거는? (○·○○ 부정 선거)',array['3·15 부정 선거','315 부정 선거','3·15 선거']),
('his','4·19 혁명','3·15 부정 선거에서 자유당이 부통령으로 당선시키려 한 후보는?',array['이기붕']),
('his','4·19 혁명','1960년 2월 28일 고등학생들이 민주 운동을 일으킨 도시는?',array['대구']),
('his','4·19 혁명','마산 앞바다에서 시신으로 발견되어 시위를 확산시킨 학생은?',array['김주열']),
('his','4·19 혁명','4·19 혁명 후 과도 정부를 이끈 인물은?',array['허정']),
('his','4·19 혁명','4·19 이후 내각 책임제에서 국무총리가 된 인물은?',array['장면']),
('his','4·19 혁명','장면 내각 때 국회에서 대통령으로 선출된 인물은?',array['윤보선']),
('his','박정희 정부','5·16 군사 정변 세력이 군정을 위해 설치한 최고 기구는?',array['국가 재건 최고 회의']),
('his','박정희 정부','1965년 한·일 협정에 앞서 굴욕 외교에 반대한 시위는? (○·○ 시위)',array['6·3 시위','63 시위']),
('his','박정희 정부','한·일 회담에서 청구권 자금에 비밀 합의한 메모는 김종필·○○○ 메모. 빈칸은?',array['오히라']),
('his','박정희 정부','1966년 베트남 파병의 대가를 미국이 약속한 문서는?',array['브라운 각서']),
('his','박정희 정부','1969년 대통령의 세 번 연임을 허용한 개헌은?',array['3선 개헌','삼선 개헌']),
('his','유신 체제','1972년 남북이 평화 통일 원칙에 합의해 발표한 성명은?',array['7·4 남북 공동 성명','74 남북 공동 성명','7·4 공동 성명']),
('his','유신 체제','유신 헌법에서 대통령을 간접 선거로 뽑은 기구는?',array['통일 주체 국민 회의']),
('his','유신 체제','유신 헌법의 대통령 임기는 몇 년?',array['6년','6']),
('his','유신 체제','유신 헌법이 대통령에게 부여한, 국민 기본권을 제한할 수 있는 권한은? (○○ ○○권)',array['긴급 조치권','긴급 조치']),
('his','유신 체제','1976년 명동 성당에서 유신 체제를 비판하며 발표한 선언은?',array['3·1 민주 구국 선언','민주 구국 선언','31 구국 선언']),
('his','유신 체제','1979년 신민당 당사에서 농성하던 노동자들이 속한 회사는?',array['YH 무역','YH']),
('his','유신 체제','YH 무역 사건 이후 국회의원에서 제명된 신민당 총재는?',array['김영삼']),
('his','유신 체제','1979년 ''유신 철폐, 독재 타도''를 외치며 부산·마산에서 일어난 항쟁은?',array['부·마 민주 항쟁','부마 항쟁','부마']),
('his','유신 체제','1979년 10·26 사태에서 박정희 대통령을 살해한 중앙정보부장은?',array['김재규']);
