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
