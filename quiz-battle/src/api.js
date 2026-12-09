import { createClient } from '@supabase/supabase-js';

// index.html 의 QB_CONFIG 를 쓰고, 없으면 환경 변수를 씁니다.
const url = window.QB_CONFIG?.url || import.meta.env.VITE_SUPABASE_URL;
const key = window.QB_CONFIG?.key || import.meta.env.VITE_SUPABASE_ANON_KEY;

export const configured = Boolean(url && key);
export const supabase = configured ? createClient(url, key, { auth: { persistSession: false } }) : null;

const MESSAGES = {
  ROOM_NOT_FOUND: '그 코드의 방이 없어요.',
  NOT_IN_ROOM: '방에서 나갔거나 방이 사라졌어요.',
  NICKNAME_REQUIRED: '닉네임을 입력해 주세요.',
  SUBJECT_REQUIRED: '과목을 하나 이상 골라 주세요.',
  HOST_ONLY: '방장만 할 수 있어요.',
  NEED_TWO_PLAYERS: '2명 이상 모여야 시작할 수 있어요.',
};

export async function rpc(name, args) {
  const { data, error } = await supabase.rpc(`qb_${name}`, args);
  if (error) {
    const code = Object.keys(MESSAGES).find((k) => error.message?.includes(k));
    const e = new Error(code ? MESSAGES[code] : '서버에 연결하지 못했어요. 잠시 후 다시 시도해 주세요.');
    e.code = code;
    throw e;
  }
  return data;
}

// 방 상태가 바뀌었다는 신호만 받습니다(내용은 get_state 로 다시 읽음).
export function watchRoom(code, onChange, onStatus) {
  const channel = supabase
    .channel(`room:${code}`)
    .on('broadcast', { event: 'changed' }, onChange)
    .subscribe((status) => onStatus(status === 'SUBSCRIBED'));
  return () => supabase.removeChannel(channel);
}
