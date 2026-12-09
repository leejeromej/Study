// 직접 그린 캐릭터: 색 8종 × 표정 8종
const COLORS = ['#ff7a7a', '#ffb13d', '#ffe156', '#7ddc6f', '#4fd0c9', '#69a8ff', '#b28cff', '#ff8fd0'];
const INK = '#241c4f';
const eye = (x) => `<circle cx="${x}" cy="28" r="4" fill="${INK}"/><circle cx="${x + 1.4}" cy="26.6" r="1.3" fill="#fff"/>`;
const line = (d) => `<path d="${d}" fill="none" stroke="${INK}" stroke-width="3.2" stroke-linecap="round" stroke-linejoin="round"/>`;
const FACES = [
  eye(23) + eye(41) + line('M24 40q8 8 16 0'),
  line('M19 29q4-6 8 0M37 29q4-6 8 0') + line('M24 39q8 10 16 0'),
  eye(23) + eye(41) + `<circle cx="32" cy="43" r="5" fill="${INK}"/>`,
  line('M19 25l8 4M45 25l-8 4') + eye(24) + eye(40) + line('M25 44q7-6 14 0'),
  eye(23) + line('M37 28h9') + line('M25 40q9 8 15-2'),
  line('M19 28h9M36 28h9') + line('M27 43h10'),
  `<g fill="#fff" stroke="${INK}" stroke-width="3"><circle cx="22" cy="28" r="8"/><circle cx="42" cy="28" r="8"/></g><circle cx="23" cy="29" r="3" fill="${INK}"/><circle cx="41" cy="29" r="3" fill="${INK}"/>` + line('M28 44q4 3 8 0'),
  eye(23) + eye(41) + line('M23 40h18') + `<path d="M31 41h9v4a4.5 4.5 0 0 1-9 0z" fill="#ff5d7e" stroke="${INK}" stroke-width="2.4"/>`,
];
export const AVATARS = 64;
export const avatar = (n, size = 56) =>
  `<svg viewBox="0 0 64 64" width="${size}" height="${size}" aria-hidden="true"><rect x="3" y="5" width="58" height="56" rx="26" fill="${COLORS[n % 8]}" stroke="${INK}" stroke-width="3.5"/>${FACES[Math.floor(n / 8) % 8]}</svg>`;
