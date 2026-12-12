// Crack It share text, drawn from marks only (no letters), so nobody is spoiled.
// H = right letter, right spot; N = in the word, wrong spot; M = not in the word.
const BOX: Record<string, string> = { H: '🟧', N: '🟨', M: '⬛' };

export function shareText(o: {
  no: number | null; marks: string[]; solved: boolean; hinted: boolean; streak: number;
  venue: string | null; link: string | null;
}) {
  const score = `${o.solved ? o.marks.length : 'X'}/6${o.hinted ? ' · 1 hint' : ''}`;
  return [
    `Crack It #${o.no ?? ''} — ${score}`,
    o.venue ? `at ${o.venue}` : null,
    ...o.marks.map((m) => [...m].map((c) => BOX[c] ?? '⬛').join('')),
    o.streak > 0 ? `${o.streak}-visit streak` : null,
    o.link,
  ].filter(Boolean).join('\n');
}

/** Best state per letter for the keyboard: hit > near > miss. */
export function keyStates(guesses: string[], marks: string[]) {
  const rank = { M: 1, N: 2, H: 3 } as const;
  const out: Record<string, 'H' | 'N' | 'M'> = {};
  guesses.forEach((g, gi) => [...g].forEach((c, i) => {
    const m = marks[gi]?.[i] as 'H' | 'N' | 'M' | undefined;
    if (m && (!out[c] || rank[m] > rank[out[c]])) out[c] = m;
  }));
  return out;
}
