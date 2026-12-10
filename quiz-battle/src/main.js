import './style.css';
import { avatar, AVATARS } from './avatar.js';
import { configured, rpc, watchRoom } from './api.js';

const app = document.getElementById('app');
const $ = (s, el = app) => el.querySelector(s);
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const store = {
  get(k, s = localStorage) { try { return JSON.parse(s.getItem(k)); } catch { return null; } },
  set(k, v, s = localStorage) { try { v == null ? s.removeItem(k) : s.setItem(k, JSON.stringify(v)); } catch { /* 사생활 보호 모드 */ } },
};

const SUBJECT = { bio: '생물', his: '한국사', ear: '지구과학', eng: '공학개론' };
const CURSE = {
  silence: { icon: '🤐', name: '침묵', desc: '2문제 동안 대답 불가' },
  minus: { icon: '💥', name: '감점', desc: '1점 감점' },
  steal: { icon: '🫳', name: '점수 도둑', desc: '1점을 빼앗김' },
  slow: { icon: '🐢', name: '거북이', desc: '2문제 동안 5초 뒤에 입력' },
  fog: { icon: '🌫️', name: '안개', desc: '2문제 동안 문제가 가려짐' },
};

const profile = store.get('qb.profile') || { nick: '', avatar: Math.floor(Math.random() * AVATARS) };
let session = store.get('qb.session', sessionStorage); // { code, token }
let cleanup = () => {};

let toastTimer;
function toast(msg) {
  const t = document.getElementById('toast');
  t.textContent = msg;
  t.className = 'show';
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (t.className = ''), 2600);
}

function setSession(s) {
  session = s;
  store.set('qb.session', s, sessionStorage);
  history.replaceState(null, '', s ? `?room=${s.code}` : location.pathname);
}

// ───────────────────────── 로비 ─────────────────────────
function showHome() {
  cleanup();
  const invited = new URLSearchParams(location.search).get('room')?.toUpperCase() || '';
  app.innerHTML = `
    <header class="logo"><span>저주</span> 퀴즈 대전</header>
    <main class="home">
      <section class="panel me">
        <button type="button" class="face" id="face" aria-label="캐릭터 바꾸기">${avatar(profile.avatar, 120)}<small>눌러서 바꾸기</small></button>
        <label class="field">닉네임<input id="nick" maxlength="10" autocomplete="off" value="${esc(profile.nick)}" placeholder="10자 이내"></label>
        ${invited ? `<button class="btn go" id="invite">초대받은 방 ${esc(invited)} 입장</button>` : ''}
        <button class="btn ${invited ? '' : 'go'}" id="create">방 만들기</button>
        <form class="codeform" id="codeform"><input id="code" maxlength="5" placeholder="방 코드" autocomplete="off" autocapitalize="characters"><button class="btn">코드로 입장</button></form>
      </section>
      <section class="panel rooms"><h2>게임 로비</h2><div id="list" class="roomlist"><p class="empty">방을 찾는 중…</p></div></section>
    </main>
    <dialog id="dlg">
      <form method="dialog" id="roomform" class="panel">
        <h2>방 만들기</h2>
        <label class="field">방 이름<input name="name" maxlength="20" placeholder="퀴즈 한판"></label>
        <fieldset><legend>과목</legend><div class="chips">
          <label><input type="checkbox" name="sub" value="bio" checked><span>생물</span></label>
          <label><input type="checkbox" name="sub" value="his" checked><span>한국사</span></label>
          <label><input type="checkbox" name="sub" value="ear" checked><span>지구과학</span></label>
          <label><input type="checkbox" name="sub" value="eng" checked><span>공학개론</span></label></div></fieldset>
        <fieldset><legend>총 문제 수</legend><div class="chips">
          ${[10, 20, 30, 50].map((n) => `<label><input type="radio" name="total" value="${n}" ${n === 20 ? 'checked' : ''}><span>${n}문제</span></label>`).join('')}</div></fieldset>
        <fieldset><legend>문제당 시간</legend><div class="chips">
          ${[15, 20, 30].map((n) => `<label><input type="radio" name="time" value="${n}" ${n === 20 ? 'checked' : ''}><span>${n}초</span></label>`).join('')}</div></fieldset>
        <div class="row"><button class="btn" value="cancel" type="button" id="cancel">취소</button><button class="btn go">만들기</button></div>
      </form>
    </dialog>`;

  const saveProfile = () => {
    profile.nick = $('#nick').value.trim();
    store.set('qb.profile', profile);
    if (!profile.nick) { toast('닉네임을 먼저 입력해 주세요.'); $('#nick').focus(); return false; }
    return true;
  };
  let busy = false;
  const enter = async (fn) => {
    if (busy || !saveProfile()) return;
    busy = true;
    try { const r = await fn(); setSession({ code: r.code, token: r.token }); showRoom(); }
    catch (e) { toast(e.message); }
    busy = false;
  };
  const join = (code) => enter(() => rpc('join_room', { p_code: code, p_nickname: profile.nick, p_avatar: profile.avatar }));

  $('#face').onclick = () => {
    profile.avatar = (profile.avatar + 9) % AVATARS;
    store.set('qb.profile', profile);
    $('#face').innerHTML = `${avatar(profile.avatar, 120)}<small>눌러서 바꾸기</small>`;
  };
  $('#create').onclick = () => saveProfile() && $('#dlg').showModal();
  $('#cancel').onclick = () => $('#dlg').close();
  $('#invite') && ($('#invite').onclick = () => join(invited));
  $('#codeform').onsubmit = (e) => { e.preventDefault(); const c = $('#code').value.trim(); if (c) join(c); };
  $('#roomform').onsubmit = (e) => {
    e.preventDefault();
    const f = new FormData(e.target);
    if (!f.getAll('sub').length) return toast('과목을 하나 이상 골라 주세요.');
    $('#dlg').close();
    enter(() => rpc('create_room', {
      p_nickname: profile.nick, p_avatar: profile.avatar, p_name: f.get('name'),
      p_subjects: f.getAll('sub'), p_total: +f.get('total'), p_time: +f.get('time'),
    }));
  };
  $('#list').onclick = (e) => { const b = e.target.closest('[data-code]'); if (b) join(b.dataset.code); };

  let alive = true, timer;
  const refresh = async () => {
    try {
      const rooms = await rpc('list_rooms');
      if (!alive) return;
      $('#list').innerHTML = rooms.length ? rooms.map((r) => `
        <button class="roomcard ${r.status}" data-code="${esc(r.code)}">
          <strong>${esc(r.name)}</strong>
          <span>${r.subjects.map((s) => SUBJECT[s]).join(' · ')} · ${r.base_q}문제</span>
          <span class="meta"><b>${r.players}명</b><em>${r.status === 'playing' ? '게임 중' : r.status === 'finished' ? '결과 발표' : '대기 중'}</em></span>
        </button>`).join('') : '<p class="empty">아직 열린 방이 없어요.<br>첫 번째 방을 만들어 보세요!</p>';
    } catch (e) {
      if (alive) $('#list').innerHTML = `<p class="empty">${esc(e.message)}</p>`;
    }
    if (alive) timer = setTimeout(refresh, 3000);
  };
  refresh();
  cleanup = () => { alive = false; clearTimeout(timer); };
}

// ───────────────────────── 방 ─────────────────────────
function showRoom() {
  cleanup();
  const { code, token } = session;
  const auth = { p_code: code, p_token: token };
  let state = null, alive = true, fetching = false, again = false, pollTimer, live = false;
  let offset = 0, lastSeq = null, lastQ = '', view = '';

  const refresh = async () => {
    if (!alive) return;
    if (fetching) { again = true; return; }
    fetching = true;
    clearTimeout(pollTimer);
    try {
      const sent = Date.now();
      const s = await rpc('get_state', auth);
      if (!alive) return;
      offset = Date.parse(s.server_now) - (sent + Date.now()) / 2;
      state = s;
      render();
    } catch (e) {
      if (!alive) return;
      if (e.code === 'NOT_IN_ROOM') { toast(e.message); setSession(null); return showHome(); }
      toast(e.message);
    }
    fetching = false;
    if (again) { again = false; return refresh(); }
    pollTimer = setTimeout(refresh, (live ? 2200 : 1100) + Math.random() * 300);
  };

  const act = async (name, args) => {
    try { const r = await rpc(name, { ...auth, ...args }); refresh(); return r; }
    catch (e) { toast(e.message); return null; }
  };

  const leave = async () => {
    if (state?.room.status === 'playing' && !confirm('게임 중인 방에서 나갈까요?')) return;
    cleanup();
    try { await rpc('leave_room', auth); } catch { /* 이미 없는 방 */ }
    setSession(null);
    showHome();
  };

  app.onclick = (e) => {
    const el = e.target.closest('[data-act]');
    if (!el) return;
    const a = el.dataset.act;
    if (a === 'leave') leave();
    else if (a === 'start') act('start_game');
    else if (a === 'again') act('back_to_lobby');
    else if (a === 'vote') act('vote', { p_yes: el.dataset.yes === '1' });
    else if (a === 'copy') {
      const link = `${location.origin}${location.pathname}?room=${code}`;
      navigator.clipboard?.writeText(link).then(() => toast('초대 링크를 복사했어요.'), () => toast(link));
    } else if (a === 'target' && el.dataset.id !== state.me) {
      state.players.find((p) => p.id === state.me).target = el.dataset.id;
      render();
      act('set_target', { p_target: el.dataset.id });
    }
  };

  const nameTag = (p) => `${esc(p.nickname)}${p.id === state.room.host ? ' <i title="방장">👑</i>' : ''}`;
  const ranking = () => [...state.players].sort((a, b) => b.score - a.score || b.correct - a.correct);

  function renderWaiting() {
    const { room, players, me } = state;
    if (view !== 'waiting') {
      view = 'waiting';
      app.innerHTML = `<div class="bar"><button class="btn small" data-act="leave">← 나가기</button><h1 id="rname"></h1><button class="btn small" data-act="copy">초대 링크 복사</button></div>
        <section class="panel wait"><p class="codebig">방 코드 <b>${esc(code)}</b></p><p id="rules" class="muted"></p>
        <div id="seats" class="seats"></div><div id="startbox"></div></section>
        <section class="panel howto"><h2>게임 방법</h2><p>가장 먼저 맞히면 <b>+1점</b>, 그리고 조준한 상대에게 랜덤 저주가 걸려요. 상대 카드를 눌러 조준하세요(안 고르면 무작위).</p>
        <ul>${Object.values(CURSE).map((c) => `<li><span>${c.icon}</span><b>${c.name}</b> ${c.desc}</li>`).join('')}</ul></section>`;
    }
    $('#rname').textContent = room.name;
    $('#rules').textContent = `${room.subjects.map((s) => SUBJECT[s]).join(' · ')} · 총 ${room.base_q}문제 · 문제당 ${room.time_limit}초 · 접속 ${players.filter((p) => p.online).length}명`;
    $('#seats').innerHTML = players.map((p) => `<div class="seat ${p.id === me ? 'mine' : ''} ${p.online ? '' : 'off'}">${avatar(p.avatar, 72)}<span>${nameTag(p)}</span></div>`).join('');
    const ready = players.filter((p) => p.online).length >= 2;
    $('#startbox').innerHTML = room.host === me
      ? `<button class="btn go big" data-act="start" ${ready ? '' : 'disabled'}>${ready ? '게임 시작' : '2명 이상 필요해요'}</button>`
      : '<p class="muted">방장이 시작하기를 기다리는 중…</p>';
  }

  function renderResult() {
    view = 'result';
    const { room, me } = state;
    const list = ranking();
    const top = list[0];
    const winners = list.filter((p) => p.score === top.score && p.correct === top.correct);
    app.innerHTML = `<div class="bar"><button class="btn small" data-act="leave">← 나가기</button><h1>${esc(room.name)}</h1><span></span></div>
      <section class="panel result">
        <p class="muted">${room.overtime ? `연장 ${room.overtime}회차까지 ` : ''}총 ${room.q_no}문제</p>
        <h2>${winners.length > 1 ? '공동 우승' : '우승'}</h2>
        <div class="champs">${winners.map((p) => `<div>${avatar(p.avatar, 110)}<strong>${esc(p.nickname)}</strong></div>`).join('')}</div>
        <ol class="board">${list.map((p, i) => `<li class="${p.id === me ? 'mine' : ''}"><i>${i + 1}</i>${avatar(p.avatar, 34)}<span>${esc(p.nickname)}</span><em>정답 ${p.correct}</em><b>${p.score}점</b></li>`).join('')}</ol>
        ${room.host === me ? '<button class="btn go big" data-act="again">대기실로</button>' : '<p class="muted">방장이 대기실로 돌아가길 기다리는 중…</p>'}
      </section>`;
  }

  function buildGame() {
    view = 'game';
    lastQ = '';
    app.innerHTML = `<div class="bar"><button class="btn small" data-act="leave">← 나가기</button><h1 id="progress"></h1><span id="myscore" class="pill"></span></div>
      <div class="timer"><i id="fill"></i></div>
      <section class="panel stage" id="stage" aria-live="polite"></section>
      <p class="aim" id="aim"></p>
      <div id="players" class="players"></div>
      <form id="answerform" class="answer" autocomplete="off">
        <input id="answer" maxlength="40" enterkeyhint="send" autocapitalize="off" spellcheck="false">
        <button class="btn go" id="send">전송</button>
      </form>`;
    $('#answerform').onsubmit = async (e) => {
      e.preventDefault();
      const input = $('#answer');
      const text = input.value.trim();
      if (!text || input.dataset.blocked) return;
      const r = await act('submit_answer', { p_answer: text });
      if (!r) return;
      if (r.result === 'wrong') {
        if (input.value.trim() === text) input.value = '';
        input.classList.remove('shake'); void input.offsetWidth; input.classList.add('shake');
        toast(`"${text}" 땡!`);
      } else if (r.result === 'correct') input.value = '';
      else if (r.result === 'late') toast('한발 늦었어요!');
      else if (r.result === 'cooldown') toast('1초만 쉬었다 보내세요.');
    };
  }

  function stageHTML() {
    const { room, question: q, event: ev, players, me, my_vote } = state;
    if (room.phase === 'ready') {
      return ev?.type === 'overtime'
        ? `<div class="big-msg"><strong>연장전 ${ev.no}회차!</strong><p>10문제 더 갑니다</p></div>`
        : '<div class="big-msg"><strong>준비!</strong><p>상대를 눌러 조준해 두세요</p></div>';
    }
    if (room.phase === 'vote') {
      const online = players.filter((p) => p.online);
      const yes = online.filter((p) => p.vote === true).length;
      const no = online.filter((p) => p.vote === false).length;
      return `<div class="vote"><strong>연장전 ${room.overtime + 1}회차 할까요?</strong>
        <p>과반(${Math.floor(online.length / 2) + 1}명) 이상 찬성하면 10문제 더!</p>
        <div class="row"><button class="btn go ${my_vote === true ? 'picked' : ''}" data-act="vote" data-yes="1">찬성 ${yes}</button>
        <button class="btn ${my_vote === false ? 'picked' : ''}" data-act="vote" data-yes="0">반대 ${no}</button></div>
        <p class="muted">${online.length - yes - no}명이 아직 고르는 중</p></div>`;
    }
    if (!q) return '';
    const head = `<div class="qhead"><span class="tag ${q.subject}">${SUBJECT[q.subject]}</span><span>${esc(q.unit)}</span></div>`;
    if (room.phase === 'reveal') {
      let result = '<p class="verdict">시간 초과! 아무도 못 맞혔어요.</p>';
      if (ev?.type === 'hit') {
        const c = CURSE[ev.curse];
        result = `<p class="verdict"><b>${esc(ev.attacker_name)}</b> 정답! +1점</p>` +
          (c ? `<p class="cursed">${c.icon} <b>${esc(ev.target_name)}</b>에게 <b>${c.name}</b> — ${c.desc}</p>` : '');
      }
      return `${head}<p class="qtext">${esc(q.text)}</p><p class="reveal">${esc(ev?.answer)}</p>${result}`;
    }
    return `${head}<p class="qtext">${esc(q.text)}</p>
      <p class="hint">${q.hint ? `초성 <b>${esc(q.hint)}</b>` : `${q.length}글자`}${q.fogged ? ' · 🌫️ 안개에 가려졌어요' : ''}</p>`;
  }

  function renderGame() {
    if (view !== 'game') buildGame();
    const { room, players, me, event_seq } = state;
    const mine = players.find((p) => p.id === me);
    $('#progress').innerHTML = room.phase === 'vote' ? '연장전 투표'
      : `${room.overtime ? `<small>연장 ${room.overtime}</small> ` : ''}${Math.max(room.q_no, 1)} / ${room.total_q} 문제`;
    $('#myscore').textContent = `내 점수 ${mine.score}`;

    $('#aim').hidden = $('#answerform').hidden = room.phase === 'vote';

    const html = stageHTML();
    const stage = $('#stage');
    if (stage.dataset.html !== html) { stage.dataset.html = html; stage.innerHTML = html; }

    const target = players.find((p) => p.id === mine.target && p.online && p.id !== me);
    $('#aim').innerHTML = target ? `🎯 <b>${esc(target.nickname)}</b> 조준 중` : '🎯 상대를 눌러 조준하세요 (안 고르면 무작위)';

    const rank = ranking();
    const box = $('#players');
    box.classList.toggle('many', players.length > 8);
    for (const el of [...box.children]) if (!players.some((p) => p.id === el.dataset.id)) el.remove();
    for (const p of players) {
      let el = box.querySelector(`[data-id="${p.id}"]`);
      if (!el) {
        el = document.createElement('button');
        el.type = 'button';
        el.dataset.id = p.id;
        el.dataset.act = 'target';
        box.append(el);
      }
      el.classList.add('player');
      el.classList.toggle('mine', p.id === me);
      el.classList.toggle('aimed', p.id === target?.id);
      el.classList.toggle('off', !p.online);
      const curses = ['silence', 'slow', 'fog'].filter((k) => p[k] > 0)
        .map((k) => `<span title="${CURSE[k].desc}">${CURSE[k].icon}${p[k]}</span>`).join('');
      const aimingAtMe = p.target === me && p.id !== me;
      const inner = `<span class="rank">${rank.findIndex((x) => x.score === p.score) + 1}위</span>${avatar(p.avatar, 58)}
        <span class="nick">${nameTag(p)}</span><b class="score">${p.score}점</b>
        <span class="curses">${curses}${aimingAtMe ? '<span class="watch">나를 조준</span>' : ''}</span>`;
      if (el.dataset.html !== inner) { el.dataset.html = inner; el.innerHTML = inner; }
    }

    if (lastSeq !== null && event_seq !== lastSeq && state.event?.type === 'hit') attack(state.event);
    lastSeq = event_seq;

    const qKey = room.phase === 'question' ? `q${room.q_no}` : '';
    if (qKey && qKey !== lastQ) { $('#answer').value = ''; $('#answer').focus({ preventScroll: true }); }
    lastQ = qKey;
    tick();
  }

  function attack(ev) {
    const from = $(`#players [data-id="${ev.attacker}"]`);
    const to = $(`#players [data-id="${ev.target}"]`);
    if (!from || !to || matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    const a = from.getBoundingClientRect(), b = to.getBoundingClientRect();
    const shot = document.createElement('div');
    shot.className = 'shot';
    shot.textContent = CURSE[ev.curse].icon;
    document.body.append(shot);
    const at = (r, s) => `translate(${r.left + r.width / 2 - 24}px, ${r.top + r.height / 2 - 24}px) scale(${s})`;
    shot.animate([{ transform: at(a, 0.6) }, { transform: at(b, 1.8) }], { duration: 650, easing: 'cubic-bezier(.5,0,.8,.6)' })
      .onfinish = () => { shot.remove(); to.classList.remove('hit'); void to.offsetWidth; to.classList.add('hit'); };
  }

  // 남은 시간 표시와 입력 가능 여부 (서버 시각 기준)
  let askedAt = 0;
  function tick() {
    if (view !== 'game' || !state) return;
    const { room, players, me } = state;
    const now = Date.now() + offset;
    const start = Date.parse(room.started_at), end = Date.parse(room.ends_at);
    const left = Math.max(0, end - now);
    $('#fill').style.width = `${Math.min(100, (left / (end - start)) * 100)}%`;
    $('#fill').classList.toggle('low', left < 5000);
    const mine = players.find((p) => p.id === me);
    const input = $('#answer');
    let blocked = '';
    if (room.phase !== 'question') blocked = '다음 문제를 기다려요';
    else if (mine.silence > 0) blocked = `🤐 침묵! 이번 포함 ${mine.silence}문제 대답 불가`;
    else if (mine.slow > 0 && now - start < 5000) blocked = `🐢 ${Math.ceil((5000 - (now - start)) / 1000)}초 뒤에 입력 가능`;
    const was = input.dataset.blocked;
    input.dataset.blocked = blocked;
    // disabled 대신 readonly: 휴대폰 키보드가 매 문제마다 닫히지 않게
    input.readOnly = Boolean(blocked);
    input.placeholder = blocked || '정답을 입력하고 Enter';
    $('#send').disabled = Boolean(blocked);
    if (was && !blocked) input.focus({ preventScroll: true });
    // 시간이 끝났거나 초성 공개 시점이면 바로 새로 읽기
    const hintDue = room.phase === 'question' && !state.question?.hint && now - start >= (end - start) * 0.6;
    if ((left === 0 || hintDue) && Date.now() - askedAt > 700) { askedAt = Date.now(); refresh(); }
  }

  function render() {
    const { status } = state.room;
    if (status === 'lobby') renderWaiting();
    else if (status === 'finished') { if (view !== 'result' || app.dataset.sig !== sig()) { app.dataset.sig = sig(); renderResult(); } }
    else renderGame();
  }
  const sig = () => JSON.stringify([state.room.host, state.players.map((p) => [p.id, p.score])]);

  app.innerHTML = '<p class="empty">방에 들어가는 중…</p>';
  const unwatch = watchRoom(code, refresh, (ok) => (live = ok));
  const clock = setInterval(tick, 100);
  const onVisible = () => !document.hidden && refresh();
  document.addEventListener('visibilitychange', onVisible);
  cleanup = () => {
    alive = false;
    clearTimeout(pollTimer);
    clearInterval(clock);
    document.removeEventListener('visibilitychange', onVisible);
    unwatch();
    app.onclick = null;
    cleanup = () => {};
  };
  refresh();
}

if (!configured) {
  app.innerHTML = `<header class="logo"><span>저주</span> 퀴즈 대전</header><section class="panel setup"><h2>Supabase 연결이 필요해요</h2>
    <p><code>index.html</code>의 <code>QB_CONFIG</code>에 주소와 키를 넣고 다시 배포해 주세요. 방법은 README에 있어요.</p></section>`;
} else if (session && (new URLSearchParams(location.search).get('room') || session.code) === session.code) showRoom();
else showHome();
