const timeFmt = new Intl.DateTimeFormat('en-US', { hour: 'numeric', minute: '2-digit' });

export function clock(iso: string | null) {
  if (!iso) return '';
  return timeFmt.format(new Date(iso)).replace(':00', '').replace(' ', '').toLowerCase();
}

// null = no map pin yet (Overture had no match and the brewery hasn't set one)
export function miles(m: number | null) {
  if (m == null) return 'Location unconfirmed';
  return m < 0.95 ? `${m.toFixed(1)} mi` : `${Math.round(m * 10) / 10} mi`;
}

export function isOnNow(e: { starts_at: string | null; ends_at: string | null }, now = new Date()) {
  if (!e.starts_at) return false;
  const s = new Date(e.starts_at);
  const end = e.ends_at ? new Date(e.ends_at) : new Date(s.getTime() + 2 * 3600e3);
  return s <= now && now < end;
}

export const TIER_LABEL = { listed: 'LISTED', connected: 'CONNECTED', verified: 'VERIFIED' } as const;

/** "15:00" -> "3pm", "17:30" -> "5:30pm", "00:00"/"24:00" -> "midnight". */
export function hhmm(t: string) {
  const [h, m] = t.split(':').map(Number);
  if ((h === 0 || h === 24) && !m) return 'midnight';
  const ap = h % 24 < 12 ? 'am' : 'pm';
  const h12 = h % 12 === 0 ? 12 : h % 12;
  return `${h12}${m ? `:${String(m).padStart(2, '0')}` : ''}${ap}`;
}

const DAYS = [['mon', 'Mon'], ['tue', 'Tue'], ['wed', 'Wed'], ['thu', 'Thu'], ['fri', 'Fri'], ['sat', 'Sat'], ['sun', 'Sun']] as const;

/** Weekly hours ({ mon: [["15:00","23:00"]], ... }) as display rows, Monday first. */
export function weekHours(hours: unknown): { key: string; day: string; text: string }[] | null {
  if (!hours || typeof hours !== 'object') return null;
  const h = hours as Record<string, [string, string][] | undefined>;
  return DAYS.map(([key, day]) => ({
    key, day,
    text: h[key]?.length ? h[key]!.map(([a, b]) => `${hhmm(a)}–${hhmm(b)}`).join(', ') : 'Closed',
  }));
}

/** "3pm", "3:30 pm", "15:00", "noon", "midnight" -> "15:00" (midnight -> "00:00", as the nightly hours read writes it); null if unreadable. */
export function parseTime(t: string): string | null {
  const s = t.trim().toLowerCase().replace(/\./g, '');
  if (s === 'noon') return '12:00';
  if (s === 'midnight' || s === '12am') return '00:00';
  const m = s.match(/^(\d{1,2})(?::(\d{2}))?\s*(am|pm|a|p)?$/);
  if (!m) return null;
  let h = Number(m[1]);
  const min = Number(m[2] ?? 0);
  const ap = m[3]?.[0];
  if (min > 59 || h > 23 || (ap && (h < 1 || h > 12))) return null;
  if (ap === 'p' && h !== 12) h += 12;
  if (ap === 'a' && h === 12) h = 0;
  if (!ap && !m[2] && h < 12) return null;   // "3" alone is ambiguous: say 3pm or 15:00
  return `${String(h).padStart(2, '0')}:${String(min).padStart(2, '0')}`;
}

/** One day's hours as typed ("3pm-11pm", "11am-2pm, 5pm-10pm", "closed", blank) -> ranges; null if unreadable. */
export function parseDayHours(text: string): [string, string][] | null {
  const s = text.trim().toLowerCase();
  if (!s || s === 'closed') return [];
  const out: [string, string][] = [];
  for (const part of s.split(/[,;&]|\band\b/)) {
    if (!part.trim()) continue;
    const [a, b, extra] = part.split(/\s*(?:-|–|—|\bto\b)\s*/);
    if (extra !== undefined || !a || !b) return null;
    const ta = parseTime(a), tb = parseTime(b);
    if (!ta || !tb) return null;
    out.push([ta, tb]);
  }
  return out;
}

/** Weekly hours -> one editable line per day (Monday first). */
export function dayHoursText(hours: unknown): Record<string, string> {
  const h = (hours && typeof hours === 'object' ? hours : {}) as Record<string, [string, string][] | undefined>;
  return Object.fromEntries(DAYS.map(([key]) => [key, h[key]?.length ? h[key]!.map(([a, b]) => `${hhmm(a)}-${hhmm(b)}`).join(', ') : hours ? 'Closed' : '']));
}

export const WEEK_DAYS = DAYS;
