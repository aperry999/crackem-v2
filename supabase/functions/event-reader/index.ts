// On-demand events (Aubrey's spec, Dec 12): read the queued venues' Instagram posts and write
// their events, the same way the nightly run does.
// Called by pg_cron every minute (event_reads_tick) and right after an app request queues reads.
// No sign-in needed: it only reads what the queue says is due, so an extra call does no harm.
//
// Per venue: no handle yet -> look it up on the venue's website (profile links only; several ->
// best name match, logged as an 'ig_guess' flag). Then one Business Discovery call for the last
// 14 days of posts; posts not read before go to Claude with the nightly run's prompt; events with
// confidence >= 0.7 and a date from today on are upserted (id = same hash the nightly loader uses).
import { createClient } from 'npm:@supabase/supabase-js@2';

const GRAPH = 'https://graph.facebook.com/v26.0';
const IG_USER_ID = '17841410511957406';     // the Crackem business account the token belongs to
const MODEL = Deno.env.get('EVENT_READER_MODEL') ?? 'claude-sonnet-5-5';
const FETCH_DAYS = 14;
const MEDIA_LIMIT = 15;
const MAX_IMAGES = 4;
const MIN_CONFIDENCE = 0.7;

function secretKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch { /* fall back */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
}
const db = createClient(Deno.env.get('SUPABASE_URL')!, secretKey(), { auth: { persistSession: false } });
const IG_TOKEN = Deno.env.get('IG_TOKEN') ?? '';
const ANTHROPIC_KEY = Deno.env.get('CRACKEM_ANTHROPIC_KEY') ?? '';

type Job = { venue_id: string; priority: string; name: string; website: string | null; instagram_handle: string | null;
  market_id: string; tz: string; town: string | null; needs_lookup: boolean };

const CATEGORIES = ['live_music', 'trivia_games', 'food_truck_food_special', 'sports_viewing',
  'beer_release_tap_takeover', 'movie_night', 'fitness_run_club', 'class_workshop',
  'market_vendor', 'festival_party', 'comedy_open_mic', 'fundraiser_community', 'drink_special', 'other'];
const POST_KINDS = ['single_event', 'multi_event_lineup', 'recap_past_event',
  'beer_or_menu_promo_no_event', 'general_no_event', 'other'];

// Same prompt as the nightly run (event-finder/ig_event_prototype.py); keep the two in step.
const SYSTEM_PROMPT = `You read Instagram posts from craft breweries and craft beer bars and pull out the events a customer could show up for.

An event is something at a specific day (and ideally time) that gives a customer a reason to go: live music, trivia, run club, food truck, movie night, sports watch party, tap takeover, release party, class, market, festival, holiday party, fundraiser, comedy, drink or food specials tied to a day. Weekly programming named in a post (e.g. "Tabletop Tuesday") counts; set recurring_weekday.

Not events: general promos with no day ("come grab a beer"), a beer simply being on tap with no dated release, recaps of things that already happened, merch posts.

Rules:
- Read the images as well as the caption. Weekly line-up graphics often hold the whole schedule; return one event per item.
- Resolve relative dates from the post's local date: "tonight" and "today" = post date; "tomorrow" = next day; a bare weekday = the next occurrence on or after the post date. Use explicit dates when given.
- Never guess a time. Use null when the post doesn't say.
- venue: choose from the account's venue list. If the account has several venues, work out which one from anything in the caption or images: a town or neighborhood name, a street address, a "both locations" note. A post can cover several locations; give each event its own venue. Only if nothing points to a location, use the first venue in the list (the main location) and set venue_assumed to true. Don't put the location name in the title.
- If the event is somewhere else (a festival, another bar), set off_site_location.
- confidence: how sure you are this event and its date are right (0 to 1).
- details: one short line, your own words, under 20 words.
Return only the JSON described by the output schema.`;

const SCHEMA = {
  type: 'object',
  properties: {
    post_kind: { type: 'string', enum: POST_KINDS },
    events: { type: 'array', items: { type: 'object', properties: {
      title: { type: 'string' }, category: { type: 'string', enum: CATEGORIES },
      date: { type: ['string', 'null'], description: 'YYYY-MM-DD' },
      start_time: { type: ['string', 'null'], description: 'HH:MM 24h' },
      end_time: { type: ['string', 'null'], description: 'HH:MM 24h' },
      recurring_weekday: { type: ['string', 'null'] }, venue: { type: ['string', 'null'] },
      venue_assumed: { type: 'boolean' }, off_site_location: { type: ['string', 'null'] },
      price: { type: ['string', 'null'] }, details: { type: 'string' },
      source: { type: 'string', enum: ['caption', 'image', 'both'] }, confidence: { type: 'number' },
    }, required: ['title', 'category', 'date', 'start_time', 'venue', 'details', 'source', 'confidence'],
    additionalProperties: false } },
  },
  required: ['post_kind', 'events'], additionalProperties: false,
};

// ------------------------------------------------------------------ time helpers
function localParts(d: Date, tz: string) {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit',
    day: '2-digit', hour: '2-digit', minute: '2-digit', weekday: 'long', hour12: false })
    .formatToParts(d).map((x) => [x.type, x.value]));
  return { date: `${p.year}-${p.month}-${p.day}`, time: `${p.hour === '24' ? '00' : p.hour}:${p.minute}`, weekday: p.weekday };
}
function addDays(day: string, n: number) {
  const d = new Date(day + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10);
}
/** A local date + HH:MM in tz -> ISO instant. "24:30" rolls into the next day. */
function localToIso(day: string, hhmm: string | null, tz: string): string | null {
  if (!hhmm || !/^\d{1,2}:\d{2}/.test(hhmm)) return null;
  let [h, m] = hhmm.split(':').map(Number);
  const extra = Math.floor(h / 24); h %= 24;
  const d = addDays(day, extra);
  const guess = new Date(`${d}T${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}:00Z`);
  // shift by the zone's offset at that moment (twice, for DST edges)
  let t = guess.getTime();
  for (let i = 0; i < 2; i++) {
    const lp = localParts(new Date(t), tz);
    const shown = new Date(`${lp.date}T${lp.time}:00Z`).getTime();
    t += guess.getTime() - shown;
  }
  return new Date(t).toISOString();
}
const WEEKDAYS = ['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday'];
function nextWeekday(from: string, name: string): string | null {
  const want = WEEKDAYS.indexOf(name.toLowerCase().replace(/s$/, ''));
  if (want < 0) return null;
  const d = new Date(from + 'T12:00:00Z');
  return addDays(from, (want - d.getUTCDay() + 7) % 7);
}
async function sha1hex(s: string) {
  const b = new Uint8Array(await crypto.subtle.digest('SHA-1', new TextEncoder().encode(s)));
  return [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
}

// ------------------------------------------------------------------ handle lookup
const IG_LINK = /https?:\/\/(?:www\.|m\.)?instagram\.com\/([A-Za-z0-9._]{1,30})\/?(?:[?#][^"'\s<>]*)?["'\s<>]/gi;
const IG_NOT_A_PROFILE = new Set(['p', 'reel', 'reels', 'tv', 'explore', 'stories', 'accounts', 'about', 'developer',
  'legal', 'direct', 'web', 'share', 'instagram']);
const IG_PLATFORMS = new Set(['squarespace', 'wix', 'godaddy', 'shopify', 'toasttab', 'untappd', 'eventbrite', 'yelp',
  'facebook', 'meta', 'wordpress', 'weebly', 'mailchimp', 'spotapps', 'popmenu', 'bentobox']);
const words = (s: string) => s.toLowerCase().replace(/[^a-z0-9]+/g, ' ').split(' ')
  .filter((w) => w.length > 2 && !['the', 'brewing', 'brewery', 'company', 'beer', 'taproom', 'and'].includes(w));

async function lookupHandle(j: Job): Promise<{ handle: string | null; flag: string | null }> {
  if (!j.website) return { handle: null, flag: null };
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), 12000);
  let html = '';
  try {
    const r = await fetch(j.website, { signal: ctl.signal, redirect: 'follow',
      headers: { 'user-agent': 'Mozilla/5.0 (compatible; CrackemBot/1.0; +https://crackem.beer)' } });
    html = (await r.text()).slice(0, 3_000_000);
  } catch { return { handle: null, flag: null }; } finally { clearTimeout(timer); }
  const counts = new Map<string, number>();
  for (const m of html.matchAll(IG_LINK)) {
    const h = m[1].toLowerCase().replace(/\.+$/, '');
    if (IG_NOT_A_PROFILE.has(h) || IG_PLATFORMS.has(h) || h.startsWith('_u')) continue;
    counts.set(h, (counts.get(h) ?? 0) + 1);
  }
  if (counts.size === 0) return { handle: null, flag: null };
  if (counts.size === 1) return { handle: [...counts.keys()][0], flag: null };
  // Several profiles (a parent company, the restaurant next door): best name match, then most linked.
  const vw = words(j.name);
  const scored = [...counts.entries()].map(([h, n]) => ({ h, n, s: vw.filter((w) => h.includes(w)).length }))
    .sort((a, b) => b.s - a.s || b.n - a.n);
  return { handle: scored[0].h,
    flag: `Picked @${scored[0].h} from ${j.website}; also linked: ${scored.slice(1).map((x) => '@' + x.h).join(', ')}` };
}

// ------------------------------------------------------------------ Instagram + Claude
type Post = { id: string; caption: string; timestamp: string; permalink: string; images: string[] };

async function fetchPosts(handle: string): Promise<{ posts: Post[]; account: string; error?: string }> {
  const fields = `business_discovery.username(${handle}){username,name,media.limit(${MEDIA_LIMIT})` +
    '{id,caption,timestamp,permalink,media_type,media_url,thumbnail_url,children{media_type,media_url,thumbnail_url}}}';
  const r = await fetch(`${GRAPH}/${IG_USER_ID}?` + new URLSearchParams({ fields, access_token: IG_TOKEN }));
  const data = await r.json().catch(() => ({}));
  if (data.error) return { posts: [], account: '', error: `instagram ${data.error.code}: ${data.error.message}` };
  const bd = data.business_discovery ?? {};
  const cutoff = Date.now() - FETCH_DAYS * 86400_000;
  const posts: Post[] = [];
  for (const m of bd.media?.data ?? []) {
    if (Date.parse(m.timestamp) < cutoff) continue;
    const urls: string[] = [];
    const one = (x: Record<string, string>) => x.media_type === 'VIDEO' ? x.thumbnail_url : x.media_url;
    if (m.media_type === 'CAROUSEL_ALBUM') for (const c of m.children?.data ?? []) urls.push(one(c));
    else urls.push(one(m));
    posts.push({ id: m.id, caption: m.caption ?? '', timestamp: m.timestamp, permalink: m.permalink ?? '',
      images: urls.filter(Boolean).slice(0, MAX_IMAGES) });
  }
  return { posts, account: bd.name ?? handle };
}

function mediaType(b: Uint8Array): string | null {
  if (b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return 'image/jpeg';
  if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47) return 'image/png';
  if (b[0] === 0x52 && b[1] === 0x49 && b[8] === 0x57 && b[9] === 0x45) return 'image/webp';
  return null;
}
function b64(b: Uint8Array) {
  let s = ''; for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s);
}

type Ev = { title: string; category: string; date: string | null; start_time: string | null; end_time?: string | null;
  recurring_weekday?: string | null; off_site_location?: string | null; confidence: number };

async function extract(post: Post, j: Job, account: string, handle: string): Promise<Ev[]> {
  const content: unknown[] = [];
  for (const u of post.images) {
    try {
      const b = new Uint8Array(await (await fetch(u)).arrayBuffer());
      const mt = mediaType(b);
      if (mt && b.length < 4_500_000) content.push({ type: 'image', source: { type: 'base64', media_type: mt, data: b64(b) } });
    } catch { /* read from the caption only */ }
  }
  const lp = localParts(new Date(post.timestamp), j.tz);
  content.push({ type: 'text', text:
    `Account: ${account} (@${handle})\nVenues for this account: ${j.name}${j.town ? ` (${j.town})` : ''}\n` +
    `Posted (venue local time): ${lp.date} ${lp.time} (${lp.weekday})\nImages attached: ${content.length}\n\n` +
    `Caption:\n${post.caption || '(no caption)'}` });
  for (let attempt = 0; attempt < 3; attempt++) {
    const r = await fetch('https://api.anthropic.com/v1/messages', { method: 'POST',
      headers: { 'x-api-key': ANTHROPIC_KEY, 'anthropic-version': '2023-06-01', 'content-type': 'application/json' },
      body: JSON.stringify({ model: MODEL, max_tokens: 16000, system: SYSTEM_PROMPT,
        output_config: { format: { type: 'json_schema', schema: SCHEMA } },
        messages: [{ role: 'user', content }] }) });
    const data = await r.json().catch(() => ({}));
    if (r.ok) {
      const text = (data.content ?? []).filter((b: { type: string }) => b.type === 'text').map((b: { text: string }) => b.text).join('');
      return (JSON.parse(text).events ?? []) as Ev[];
    }
    const t = data?.error?.type ?? '';
    if (!['rate_limit_error', 'overloaded_error', 'api_error'].includes(t)) throw new Error(`claude: ${data?.error?.message ?? r.status}`);
    await new Promise((res) => setTimeout(res, 5000 * (attempt + 1)));
  }
  throw new Error('claude: gave up after retries');
}

async function mapLimit<T, R>(items: T[], n: number, f: (t: T) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length); let i = 0;
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => {
    while (i < items.length) { const k = i++; out[k] = await f(items[k]); }
  }));
  return out;
}

// ------------------------------------------------------------------ one venue
async function readVenue(j: Job) {
  let handle = j.instagram_handle;
  let found = 0, flag: string | null = null, looked = false;
  try {
    if (!handle) {
      looked = true;
      const lk = await lookupHandle(j);
      handle = lk.handle; flag = lk.flag;
      if (!handle) { await finish(j.venue_id, 0, null, null, true, null); return { id: j.venue_id, found: 0, handle: null }; }
    }
    const { posts, account, error } = await fetchPosts(handle);
    if (error) throw new Error(error);

    const { data: seen } = await db.from('event_read_posts').select('post_id').in('post_id', posts.map((p) => p.id));
    const seenIds = new Set((seen ?? []).map((r: { post_id: string }) => r.post_id));
    const fresh = posts.filter((p) => !seenIds.has(p.id));
    const today = localParts(new Date(), j.tz).date;
    const now = new Date().toISOString();

    const results = await mapLimit(fresh, 6, async (p) => ({ p, evs: await extract(p, j, account, handle!) }));
    const rows: Record<string, unknown>[] = [];
    for (const { p, evs } of results) {
      const posted = localParts(new Date(p.timestamp), j.tz).date;
      for (const e of evs) {
        if ((e.confidence ?? 0) < MIN_CONFIDENCE || e.off_site_location) continue;
        const weekly = !!e.recurring_weekday;
        let dates: string[] = [];
        if (e.date) dates = [e.date];
        else if (e.recurring_weekday) {
          const first = nextWeekday(today, e.recurring_weekday);
          if (first) dates = [first, addDays(first, 7)];
        }
        if (weekly && e.date) dates.push(addDays(e.date, 7));
        for (const d of dates) {
          if (!/^\d{4}-\d{2}-\d{2}$/.test(d) || d < today || d < posted) continue;
          const start = localToIso(d, e.start_time, j.tz);
          let end = localToIso(d, e.end_time ?? null, j.tz);
          if (start && end && end <= start) end = new Date(Date.parse(end) + 86400_000).toISOString();
          const title = e.title.trim();
          rows.push({ id: (await sha1hex([j.venue_id, d, e.start_time ?? '', title.toLowerCase()].join('|'))).slice(0, 20),
            venue_id: j.venue_id, market_id: j.market_id, title, category: e.category, event_date: d,
            starts_at: start, ends_at: end, is_weekly: weekly, source: 'instagram', source_url: p.permalink || null,
            gone_at: null, updated_at: now });
        }
      }
    }
    const unique = [...new Map(rows.map((r) => [r.id as string, r])).values()];
    if (unique.length) {
      const { error: e1 } = await db.from('events').upsert(unique);
      if (e1) throw new Error('events: ' + e1.message);
    }
    if (fresh.length) {
      const { error: e2 } = await db.from('event_read_posts').upsert(fresh.map((p) => ({ post_id: p.id, venue_id: j.venue_id })));
      if (e2) throw new Error('posts: ' + e2.message);
    }
    // Events found earlier from posts that are still up count as refreshed (the 14-day hide leaves them alone).
    const { data: kept } = await db.rpc('event_reads_refresh', { p_venue: j.venue_id,
      p_permalinks: posts.map((p) => p.permalink).filter(Boolean) });
    found = Number(kept ?? unique.length);   // every upcoming event the venue has now, new ones included
    await finish(j.venue_id, found, null, looked ? handle : null, looked, flag);
    return { id: j.venue_id, found, handle };
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    await finish(j.venue_id, found, msg, looked ? handle : null, looked, flag);
    return { id: j.venue_id, error: msg };
  }
}

async function finish(venue: string, found: number, error: string | null, handle: string | null, looked: boolean, flag: string | null) {
  const { error: e } = await db.rpc('event_reads_finish', { p_venue: venue, p_found: found, p_error: error,
    p_handle: handle, p_looked_up: looked, p_flag: flag });
  if (e) console.error('event_reads_finish', venue, e.message);
}

Deno.serve(async (req) => {
  if (!IG_TOKEN || !ANTHROPIC_KEY) return Response.json({ ok: false, error: 'IG_TOKEN or CRACKEM_ANTHROPIC_KEY secret missing' }, { status: 500 });
  const low = new URL(req.url).searchParams.get('low') === '1';
  const { data: jobs, error } = await db.rpc('event_reads_claim', { p_limit: low ? 3 : 5, p_low: low });
  if (error) return Response.json({ ok: false, error: error.message }, { status: 500 });
  const done = await Promise.all(((jobs ?? []) as Job[]).map(readVenue));
  return Response.json({ ok: true, read: done });
});
