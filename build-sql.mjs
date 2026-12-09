// questions/*.txt 를 고친 뒤 `npm run sql` → supabase/setup.sql 을 다시 만듭니다.
import { readFileSync, writeFileSync } from 'node:fs';
const root = new URL('..', import.meta.url);
const read = (p) => readFileSync(new URL(p, root), 'utf8');
const q = (s) => `'${s.replace(/'/g, "''")}'`;
const rows = [];
for (const [subject, file] of [['bio', 'questions/biology.txt'], ['his', 'questions/history.txt']]) {
  read(file).split('\n').forEach((line, i) => {
    if (!line.trim() || line.startsWith('#')) return;
    const f = line.split('|');
    if (f.length !== 3 || f.some((x) => !x.trim())) throw new Error(`${file} ${i + 1}번째 줄 형식 오류: ${line}`);
    const answers = f[2].split(';').map((a) => a.trim()).filter(Boolean);
    rows.push(`(${q(subject)},${q(f[0].trim())},${q(f[1].trim())},array[${answers.map(q).join(',')}])`);
  });
}
writeFileSync(new URL('supabase/setup.sql', root),
  `${read('supabase/schema.sql')}\ninsert into quiz.questions(subject,unit,question,answers) values\n${rows.join(',\n')};\n`);
console.log(`setup.sql 생성: 문제 ${rows.length}개`);
