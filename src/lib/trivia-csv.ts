// Reads the question bank as pasted from the Sheet (CSV, or tab-separated when copied straight
// from the grid). Keeps Live rows (and Retired ones, so the server can pull them from the pool).
export type TriviaRow = {
  week_of: string; category: string; question: string; correct: string; wrong: string[];
  difficulty?: string; status: 'Live' | 'Retired'; fact?: string;
};

function split(text: string, sep: string): string[][] {
  const rows: string[][] = [];
  let row: string[] = [];
  let cell = '';
  let quoted = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (quoted) {
      if (c === '"' && text[i + 1] === '"') { cell += '"'; i++; }
      else if (c === '"') quoted = false;
      else cell += c;
    } else if (c === '"' && cell === '') quoted = true;
    else if (c === sep) { row.push(cell); cell = ''; }
    else if (c === '\n' || c === '\r') {
      if (c === '\r' && text[i + 1] === '\n') i++;
      row.push(cell); rows.push(row); row = []; cell = '';
    } else cell += c;
  }
  if (cell !== '' || row.length) { row.push(cell); rows.push(row); }
  return rows.filter((r) => r.some((x) => x.trim() !== ''));
}

// "88.0" -> "88" (the Sheet stores some answers as numbers).
const tidy = (s: string) => {
  const t = (s ?? '').trim();
  return /^-?\d+\.0+$/.test(t) ? t.replace(/\.0+$/, '') : t;
};

// "12/7/2026", "2026-12-07" or "Dec 7, 2026" -> "2026-12-07".
function isoDate(s: string): string | null {
  const t = s.trim();
  let m = /^(\d{4})-(\d{1,2})-(\d{1,2})/.exec(t);
  if (m) return `${m[1]}-${m[2].padStart(2, '0')}-${m[3].padStart(2, '0')}`;
  m = /^(\d{1,2})\/(\d{1,2})\/(\d{2,4})$/.exec(t);
  if (m) return `${m[3].length === 2 ? '20' + m[3] : m[3]}-${m[1].padStart(2, '0')}-${m[2].padStart(2, '0')}`;
  const d = new Date(t + ' 12:00');
  return isNaN(d.getTime()) ? null : `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
}

export function parseTriviaSheet(text: string): { rows: TriviaRow[]; skipped: number; problems: string[] } {
  const sep = text.split('\n')[0].includes('\t') ? '\t' : ',';
  const all = split(text, sep);
  const problems: string[] = [];
  if (all.length < 2) return { rows: [], skipped: 0, problems: ['Paste the header row and at least one question.'] };
  const head = all[0].map((h) => h.trim().toLowerCase());
  const col = (name: string) => head.findIndex((h) => h.startsWith(name));
  const ix = {
    week: col('week'), cat: col('category'), q: col('question'), right: col('correct'),
    w1: col('wrong answer 1'), w2: col('wrong answer 2'), w3: col('wrong answer 3'),
    diff: col('difficulty'), status: col('status'), fact: col('fun fact'),
  };
  const missing = Object.entries(ix).filter(([k, v]) => v < 0 && k !== 'diff' && k !== 'fact').map(([k]) => k);
  if (missing.length) return { rows: [], skipped: 0, problems: [`Missing columns: ${missing.join(', ')}. Include the header row.`] };
  const rows: TriviaRow[] = [];
  let skipped = 0;
  all.slice(1).forEach((r, i) => {
    const status = tidy(r[ix.status]);
    if (status !== 'Live' && status !== 'Retired') { skipped++; return; }
    const week = isoDate(r[ix.week] ?? '');
    const row = {
      week_of: week ?? '', category: tidy(r[ix.cat]), question: tidy(r[ix.q]), correct: tidy(r[ix.right]),
      wrong: [tidy(r[ix.w1]), tidy(r[ix.w2]), tidy(r[ix.w3])],
      difficulty: ix.diff >= 0 ? tidy(r[ix.diff]) || undefined : undefined, status,
      fact: ix.fact >= 0 ? tidy(r[ix.fact]) || undefined : undefined,
    } as TriviaRow;
    const bad = !week ? 'no week' : !row.question ? 'no question' : !row.correct ? 'no answer'
      : row.wrong.some((w) => !w) ? 'needs 3 wrong answers'
      : new Set([row.correct, ...row.wrong].map((x) => x.toLowerCase())).size < 4 ? 'repeated answer' : null;
    if (bad) problems.push(`Row ${i + 2}: ${bad}`);
    else rows.push(row);
  });
  return { rows, skipped, problems };
}

/** True when the pasted rows are from the Themes tab (Week of, Theme, Description). */
export function isThemeSheet(text: string) {
  const head = text.split('\n')[0].toLowerCase();
  return head.includes('theme') && !head.includes('question');
}

export function parseThemeSheet(text: string): { rows: { week_of: string; theme: string; description?: string }[]; problems: string[] } {
  const sep = text.split('\n')[0].includes('\t') ? '\t' : ',';
  const all = split(text, sep);
  const head = (all[0] ?? []).map((h) => h.trim().toLowerCase());
  const wk = head.findIndex((h) => h.startsWith('week')), th = head.findIndex((h) => h.startsWith('theme')),
    ds = head.findIndex((h) => h.startsWith('description'));
  if (wk < 0 || th < 0) return { rows: [], problems: ['Include the header row: Week of, Theme, Description.'] };
  const rows: { week_of: string; theme: string; description?: string }[] = [];
  const problems: string[] = [];
  all.slice(1).forEach((r, i) => {
    const week = isoDate(r[wk] ?? '');
    if (!week) { problems.push(`Row ${i + 2}: no week`); return; }
    if (new Date(week + 'T12:00:00').getDay() !== 1) { problems.push(`Row ${i + 2}: ${week} isn’t a Monday`); return; }
    rows.push({ week_of: week, theme: tidy(r[th]), description: ds >= 0 ? tidy(r[ds]) || undefined : undefined });
  });
  return { rows, problems };
}
