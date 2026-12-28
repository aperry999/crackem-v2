import { supabase } from './supabase';

export type Tier = 'listed' | 'connected' | 'verified';

/** crackem = set by Crackem staff with Edit listing (the nightly read leaves it alone). */
export type HoursSource = 'website' | 'instagram' | 'brewery' | 'crackem' | null;

export type FeedEvent = {
  event_id: string;
  title: string;
  category: string | null;
  starts_at: string | null;
  ends_at: string | null;
  is_weekly: boolean;
  source_url: string | null;
  venue_id: string;
  venue_name: string;
  tier: Tier;
  miles: number | null;
};

export type NearbyVenue = {
  venue_id: string;
  name: string;
  tier: Tier;
  hours: unknown;
  hours_source: HoursSource;
  town: string | null;
  miles: number;
};

export type Venue = {
  id: string;
  market_id: string;
  name: string;
  tier: Tier;
  town: string | null;
  website: string | null;
  instagram_handle: string | null;
  hours: unknown;
  hours_source: HoursSource;
  group_fit: GroupFit;
  address?: string | null;
  google_place_id?: string | null;
  menu_url?: string | null;   // food menu on the brewery's website
  taps_url?: string | null;   // what's on tap
  hours_confirmed_at?: string | null;   // a visitor said the hours are right
  hours_disputed_at?: string | null;    // a visitor said they're wrong (cleared by a later confirm)
  status?: string;
  community_fit?: GroupFit;
  events_read_at?: string | null;   // last on-demand read of its Instagram/website (found events or not)
};

export type VenueEvent = {
  id: string;
  title: string;
  event_date: string;
  starts_at: string | null;
  ends_at: string | null;
  source: string | null;
  category: string | null;
};

export type CheckInFailure = {
  ok: false; reason: 'too_far' | 'already_checked_in' | 'mock_location' | 'not_yet' | 'expired'; ready_at?: string;
  /** too_far only: metres from the pin, so the app can ask whether the pin is off. */
  distance_m?: number; venue_name?: string;
};
export type CheckInDone = {
  ok: true; pending: false; checkin_id: number; first_visit: boolean; visited: number; total: number; reward_grant_id: number | null;
};
export type CheckInPending = { ok: true; pending: true; checkin_id: number; ready_at: string; credited_minutes: number };
export type CheckInResult = CheckInFailure | CheckInDone | CheckInPending;

export type OpenedReward = { title: string; details: string | null; code: string; expires_at: string };

/** Fewer events than this and the Tonight tab leads with nearby breweries instead. */
export const THIN_FEED = 3;

function unwrap<T>({ data, error }: { data: T | null; error: { message: string } | null }): T {
  if (error) throw new Error(error.message);
  return data as T;
}

export async function tonightFeed(lat: number, lon: number, radiusMi = 10) {
  return unwrap(await supabase.rpc('tonight_feed', { p_lat: lat, p_lon: lon, p_radius_mi: radiusMi })) as FeedEvent[];
}

export async function nearbyVenues(lat: number, lon: number, limit = 10) {
  return unwrap(await supabase.rpc('nearby_venues', { p_lat: lat, p_lon: lon, p_limit: limit })) as NearbyVenue[];
}

export async function getVenue(id: string) {
  return unwrap(
    await supabase
      .from('venues')
      .select('*')
      .eq('id', id)
      .single(),
  ) as Venue;
}

export async function venueEvents(id: string, fromDate: string, days = 7) {
  const to = new Date(fromDate);
  to.setDate(to.getDate() + days);
  return unwrap(
    await supabase
      .from('events')
      .select('id, title, event_date, starts_at, ends_at, source, category')
      .eq('venue_id', id)
      .gte('event_date', fromDate)
      .lte('event_date', to.toISOString().slice(0, 10))
      .order('event_date')
      .order('starts_at', { nullsFirst: true }),
  ) as VenueEvent[];
}

export async function checkIn(venueId: string, fix: { lat: number; lon: number; mocked: boolean }) {
  return unwrap(await supabase.rpc('check_in', {
    p_venue: venueId, p_lat: fix.lat, p_lon: fix.lon, p_mocked: fix.mocked,
  })) as CheckInResult;
}

export async function confirmCheckIn(checkinId: number, fix: { lat: number; lon: number; mocked: boolean }) {
  return unwrap(await supabase.rpc('confirm_check_in', {
    p_checkin: checkinId, p_lat: fix.lat, p_lon: fix.lon, p_mocked: fix.mocked,
  })) as CheckInFailure | CheckInDone;
}

export async function openReward(grantId: number) {
  return unwrap(await supabase.rpc('open_reward', { p_grant: grantId })) as OpenedReward;
}

export async function cityProgress(market: string) {
  const rows = unwrap(await supabase.rpc('city_progress', { p_market: market })) as { visited: number; total: number }[];
  return rows[0] ?? { visited: 0, total: 0 };
}

/** Brewery page count: the city for our cities, else breweries within 25 miles (scope 'nearby'). */
export async function venueProgress(venueId: string) {
  const rows = unwrap(await supabase.rpc('venue_progress', { p_venue: venueId })) as { visited: number; total: number; scope: 'city' | 'nearby' }[];
  return rows[0] ?? null;
}

export type YearReview = {
  year: number; visits: number; breweries: number; new_breweries: number; towns: number; states: number;
  top_day: string | null; top_month: string | null; redeemed: number;
  first: { venue_id: string; name: string; at: string } | null;
  top: { venue_id: string; name: string; town: string | null; state: string | null; visits: number; last_at: string }[];
};

/** Year in review: null outside its window (Monday after December's first weekend to Jan 31); admins can preview a year. */
export async function yearInReview(year?: number) {
  return unwrap(await supabase.rpc('year_in_review', year ? { p_year: year } : {})) as YearReview | null;
}

export type SpinResult = { id: number; prize_index: number; label: string; details: string | null; is_prize: boolean; redeemed_at?: string | null };
export type SpinStatus = { day_name: string; days: string; is_day: boolean; can_spin: boolean; prizes: string[]; result: SpinResult | null };
export type SpinPrize = { label: string; weight: number; details?: string; no_prize?: boolean };

/** Spin Day on a brewery page: null when the brewery has no wheel (or the feature is off). */
export async function spinStatus(venueId: string) {
  return unwrap(await supabase.rpc('spin_status', { p_venue: venueId })) as SpinStatus | null;
}
export async function spinWheel(venueId: string, at: { lat: number; lon: number; mocked?: boolean }) {
  return unwrap(await supabase.rpc('spin_wheel', { p_venue: venueId, p_lat: at.lat, p_lon: at.lon, p_mocked: !!at.mocked })) as
    ({ ok: true } & SpinResult) | { ok: false; reason: 'off' | 'not_today' | 'too_far' | 'mock_location' | 'already_spun' };
}
/** Staff only: clear your own spin here today (for demos). */
export async function resetMySpin(venueId: string) {
  return unwrap(await supabase.rpc('reset_my_spin', { p_venue: venueId })) as boolean;
}
export async function redeemSpin(resultId: number) {
  return unwrap(await supabase.rpc('redeem_spin', { p_result: resultId })) as { ok: boolean; reason?: string; redeemed_at?: string };
}
export async function adminGetSpin(venueId: string) {
  return unwrap(await supabase.rpc('admin_get_spin', { p_venue: venueId })) as { active: boolean; spin_dow: number; spin_days?: number[]; prizes: SpinPrize[] } | null;
}
/** days: 0 Sunday ... 6 Saturday, one or more. */
export async function adminSetSpin(venueId: string, active: boolean, days: number[], prizes: SpinPrize[] | null) {
  return unwrap(await supabase.rpc('admin_set_spin_days', { p_venue: venueId, p_active: active, p_days: days, p_prizes: prizes }));
}

export async function flagOn(key: string) {
  return unwrap(await supabase.rpc('flag_on', { p_key: key })) as boolean;
}

/** Login by a 6-digit code sent to the email. No passwords (Bubble's can't be migrated). */
/** Rejects after ms so a request that never answers can't leave a button stuck. */
function withTimeout<T>(p: Promise<T>, ms: number, what: string): Promise<T> {
  return Promise.race([p, new Promise<T>((_, no) => setTimeout(() => no(new Error(`${what} timed out. Check your connection and try again.`)), ms))]);
}

export async function sendCode(email: string) {
  const { error } = await withTimeout(
    supabase.auth.signInWithOtp({ email, options: { shouldCreateUser: true } }), 20000, 'Sending the code');
  if (error) throw new Error(error.message);
}

export async function verifyCode(email: string, token: string) {
  const { error } = await supabase.auth.verifyOtp({ email, token, type: 'email' });
  if (error) throw new Error(error.message);
}

export async function deleteMyAccount() {
  unwrap(await supabase.rpc('delete_my_account'));
  await supabase.auth.signOut();
}

export type GroupFit = Partial<Record<
  'kids' | 'dogs' | 'kitchen' | 'food_trucks' | 'cocktails' | 'wine' | 'cider' | 'seltzer' |
  'na_beer' | 'mocktails' | 'low_abv' | 'outdoor_seating' | 'covered_outdoor' | 'indoor_ac',
  { value: string; types?: string[]; until?: string }
>>;

export type HomePlace = {
  venue_id: string;
  name: string;
  tier: Tier;
  town: string | null;
  miles: number | null;
  open_now: boolean | null;       // null = hours unknown
  closes_at: string | null;
  opens_at: string | null;        // closed now but opens later today
  last_checkin?: string | null;   // your latest confirmed check-in here
  hours_source: HoursSource;
  fits: boolean | null;           // null = unconfirmed for the saved group
  group_fit: GroupFit;
  food_title: string | null;      // tonight's food truck or food special from the event feed
  food_starts_at: string | null;
  food_ends_at: string | null;
  event_title: string | null;
  event_starts_at: string | null;
  event_on_now: boolean;
};

/** Location-based home: open breweries near you, ranked by the brewery decision points. */
export async function homePlaces(lat: number, lon: number, group: { kids: boolean; dog: boolean }, radiusMi = 15) {
  return unwrap(await supabase.rpc('home_places', {
    p_lat: lat, p_lon: lon, p_radius_mi: radiusMi, p_kids: group.kids, p_dog: group.dog, p_limit: 60,
  })) as HomePlace[];
}

export type Prefs = { home_view: 'places' | 'events'; with_kids: boolean; with_dog: boolean };

export async function getProfilePrefs(userId: string) {
  const { data } = await supabase.from('profiles').select('home_view, with_kids, with_dog').eq('id', userId).maybeSingle();
  return data as Prefs | null;
}

export async function saveProfilePrefs(userId: string, prefs: Prefs) {
  const { error } = await supabase.from('profiles').upsert({ id: userId, ...prefs });
  if (error) throw new Error(error.message);
}

/** One answer after a check-in ("Do they serve NA beer?"), or a wrong-hours flag. */
export async function reportAttribute(venueId: string, checkinId: number, attribute: string, value: string) {
  const { error } = await supabase.from('attribute_reports').insert({
    venue_id: venueId, checkin_id: checkinId, attribute, value,
    user_id: (await supabase.auth.getUser()).data.user?.id,
  });
  if (error) throw new Error(error.message);
}

export async function venueStatus(id: string) {
  const rows = unwrap(await supabase.rpc('venue_status', { p_venue: id })) as { open_now: boolean | null; closes_at: string | null }[];
  return rows[0] ?? { open_now: null, closes_at: null };
}

/** The one question asked after a check-in: the first decision-point field still unknown. */
export const ASKABLE = [
  ['kitchen', 'Do they serve food from their own kitchen?'],
  ['cocktails', 'Do they serve cocktails?'],
  ['na_beer', 'Do they have non-alcoholic beer?'],
  ['mocktails', 'Do they have mocktails?'],
  ['covered_outdoor', 'Is there covered outdoor seating?'],
  ['indoor_ac', 'Is it air-conditioned inside?'],
] as const;

/** Your confirmed check-ins at a venue, newest first (RLS: own rows only). */
export async function myCheckins(venueId: string) {
  const { data } = await supabase.from('checkins').select('confirmed_at')
    .eq('venue_id', venueId).eq('status', 'confirmed').order('confirmed_at', { ascending: false });
  return ((data ?? []) as { confirmed_at: string }[]).map((r) => r.confirmed_at);
}

export type VisitedVenue = { venue_id: string; name: string; town: string | null; last_visit: string; visits: number };

/** The breweries you've checked into (confirmed), most recent visit first; one city, or anywhere. */
export async function myVisited(market?: string | null) {
  let q = supabase.from('checkins').select('venue_id, confirmed_at, venues!inner(name, town, market_id, status)')
    .eq('status', 'confirmed').order('confirmed_at', { ascending: false });
  if (market) q = q.eq('venues.market_id', market).eq('venues.status', 'active');
  const rows = unwrap(await q) as unknown as { venue_id: string; confirmed_at: string; venues: { name: string; town: string | null } }[];
  const by = new Map<string, VisitedVenue>();
  for (const r of rows) {
    const v = by.get(r.venue_id);
    if (v) v.visits += 1;
    else by.set(r.venue_id, { venue_id: r.venue_id, name: r.venues.name, town: r.venues.town, last_visit: r.confirmed_at, visits: 1 });
  }
  return [...by.values()];
}

/** How many different breweries you've checked into (confirmed), anywhere. */
export async function breweriesSupported() {
  const { data } = await supabase.from('checkins').select('venue_id').eq('status', 'confirmed');
  return new Set(((data ?? []) as { venue_id: string }[]).map((r) => r.venue_id)).size;
}

/** The nightly city you're in (within 60 miles), or null outside them. */
export async function myCity(lat: number, lon: number) {
  const rows = unwrap(await supabase.rpc('my_city', { p_lat: lat, p_lon: lon })) as { id: string; name: string }[];
  return rows[0] ?? null;
}

// Community updates ----------------------------------------------------------------------

export type SuggestKind = 'closed' | 'hours_wrong' | 'hours_right' | 'dogs' | 'kids' | 'location_wrong' | 'other';

/** outcome: applied (shown now), hidden (closed: off the list at once, support checks), digest (Crackem reviews it). */
/** "I'm at the brewery": files a pin report with their position (Aubrey reviews it; nothing moves). */
export async function reportPin(venueId: string, fix: { lat: number; lon: number; accuracy?: number | null }) {
  return unwrap(await supabase.rpc('report_pin', {
    p_venue: venueId, p_lat: fix.lat, p_lon: fix.lon, p_accuracy: fix.accuracy ?? null,
  })) as { ok: boolean; outcome?: string; reason?: string };
}

export async function suggestUpdate(venueId: string, kind: SuggestKind, value?: string | null, note?: string | null) {
  return unwrap(await supabase.rpc('suggest_update', {
    p_venue: venueId, p_kind: kind, p_value: value ?? null, p_note: note ?? null,
  })) as { ok: boolean; outcome?: 'applied' | 'hidden' | 'digest'; reason?: string };
}

/** hidden = we have it but keep it off the list (inside a city guide); adding it shows it. */
export type FoundVenue = { id: string; name: string; town: string | null; address: string | null; miles: number | null; lat: number | null; lon: number | null; hidden: boolean };

/** Breweries already on Crackem whose name matches, nearest first. */
export type SearchHit = { venue_id: string; name: string; town: string | null; state: string | null; tier: Tier; miles: number | null };

/** Home search by name: ignores case, spaces and punctuation ("sun creek" finds SunCreek). */
export async function searchVenues(q: string, near?: { lat: number; lon: number } | null) {
  return unwrap(await supabase.rpc('search_venues', { p_q: q, p_lat: near?.lat ?? null, p_lon: near?.lon ?? null })) as SearchHit[];
}

export async function findVenues(q: string, near?: { lat: number; lon: number } | null) {
  return unwrap(await supabase.rpc('find_venues', { p_q: q, p_lat: near?.lat ?? null, p_lon: near?.lon ?? null })) as FoundVenue[];
}

export type AddVenueResult =
  | { ok: true; venue_id: string; existing: boolean; name: string }
  | { ok: false; reason: 'too_many' | 'outside_area' };

export async function addVenue(v: { name: string; lat: number; lon: number; address?: string | null; town?: string | null; website?: string | null; osm?: string | null }) {
  return unwrap(await supabase.rpc('add_venue', {
    p_name: v.name, p_lat: v.lat, p_lon: v.lon, p_address: v.address ?? null, p_town: v.town ?? null,
    p_website: v.website ?? null, p_osm: v.osm ?? null,
  })) as AddVenueResult;
}

export type MapVenue = {
  venue_id: string; name: string; town: string | null; lat: number; lon: number;
  miles: number; open_now: boolean | null; closes_at: string | null;
};

/** Every brewery within radiusMi of a point (the map's center), nearest first, at most 300. */
export async function mapVenues(lat: number, lon: number, radiusMi: number) {
  return unwrap(await supabase.rpc('map_venues', { p_lat: lat, p_lon: lon, p_radius_mi: radiusMi })) as MapVenue[];
}

// Edit listing (Crackem staff only) ---------------------------------------------------------

/** True when the signed-in account is Crackem staff. */
export async function isAdmin() {
  const { data, error } = await supabase.rpc('is_admin');
  return !error && data === true;
}

export type VenueEdit = {
  name?: string; address?: string; town?: string; website?: string; instagram_handle?: string;
  status?: 'active' | 'closed';
  hours?: Record<string, [string, string][]> | null;   // null = clear, back to website/Instagram
  fit?: Record<string, string>;                         // 'unknown' clears Crackem's answer
};

/** Saves staff edits; they stick through the nightly load. Returns the updated venue. */
export async function adminUpdateVenue(id: string, edit: VenueEdit) {
  return unwrap(await supabase.rpc('admin_update_venue', { p_venue: id, p_edit: edit })) as Venue;
}

// Brewery incentives -------------------------------------------------------------------------

/** available_at null = yours to use now; otherwise when it's back. */
export type Incentive = {
  venue_id: string; incentive_id: number; title: string; details: string | null; redeem_days: number; available_at: string | null;
};

/** Incentives at these breweries (empty while the brewery_incentives flag is off for you). */
export async function incentiveStatus(venueIds: string[]) {
  if (!venueIds.length) return new Map<string, Incentive>();
  const rows = unwrap(await supabase.rpc('incentive_status', { p_venues: venueIds })) as Incentive[];
  return new Map(rows.map((r) => [r.venue_id, r]));
}

export type RedeemResult =
  | { ok: true; committed: boolean; redeemed_at?: string; available_at?: string;
      checkin?: { ok: boolean; checkin_id: number; first_visit: boolean; visited: number; total: number; pending_checkin: number | null } | null }
  | { ok: false; reason: 'too_far' | 'mock_location' | 'not_yet' | 'gone' | 'off' | 'not_plus'; available_at?: string };

/** commit false = check you're at the brewery and it's available; true = the bartender's tap. */
export async function redeemIncentive(id: number, fix: { lat: number; lon: number; mocked: boolean }, commit: boolean) {
  return unwrap(await supabase.rpc('redeem_incentive', {
    p_incentive: id, p_lat: fix.lat, p_lon: fix.lon, p_mocked: fix.mocked, p_commit: commit,
  })) as RedeemResult;
}

export async function adminGetIncentive(venueId: string) {
  const rows = unwrap(await supabase.rpc('admin_get_incentive', { p_venue: venueId })) as
    { title: string; details: string | null; redeem_days: number; active: boolean }[];
  return rows[0] ?? null;
}

/** Empty title turns the brewery's incentive off. */
export async function adminSetIncentive(venueId: string, title: string, details: string, days: number) {
  return unwrap(await supabase.rpc('admin_set_incentive', { p_venue: venueId, p_title: title, p_details: details, p_days: days }));
}

// Crackem Plus ---------------------------------------------------------------------------------

export type PlusStatus = { plus: boolean; status: string; valid_until: string | null; checked_at: string | null; pending: boolean };

export async function plusStatus() {
  return unwrap(await supabase.rpc('plus_status')) as PlusStatus;
}

/** Ask Stripe again (by your sign-in email) and wait up to ~8 s for the answer. */
export async function refreshPlus(): Promise<PlusStatus> {
  const r = unwrap(await supabase.rpc('plus_refresh')) as { ok: boolean; reason?: string };
  if (!r.ok) return plusStatus();
  for (let i = 0; i < 8; i++) {
    await new Promise((res) => setTimeout(res, 1000));
    const s = await plusStatus();
    if (!s.pending) return s;
  }
  return plusStatus();
}

/** Old enough (a day) or past the paid-through date: worth asking Stripe again. */
export function plusStale(s: PlusStatus) {
  if (!s.checked_at) return true;
  if (Date.now() - new Date(s.checked_at).getTime() > 864e5) return true;
  return !!s.valid_until && new Date(s.valid_until).getTime() < Date.now();
}

export async function appConfig() {
  const { data } = await supabase.from('app_config').select('key, value');
  return Object.fromEntries(((data ?? []) as { key: string; value: string }[]).map((r) => [r.key, r.value])) as Record<string, string>;
}

/** Staff: put (or move) your private test brewery where you're standing. Returns its id. */
export async function placeTestVenue(lat: number, lon: number) {
  // The phone's time zone, so game nights there are scheduled in local time (e.g. Europe/Madrid).
  let tz: string | null = null;
  try { tz = Intl.DateTimeFormat().resolvedOptions().timeZone ?? null; } catch { /* older engine: server keeps its default */ }
  return unwrap(await supabase.rpc('admin_place_test_venue', { p_lat: lat, p_lon: lon, p_tz: tz })) as string;
}

/** Staff: emails that can see your test brewery (and play Liebation there). Matched to the sign-in email. */
export type TestTester = { email: string; added_at: string; signed_up: boolean };
export async function testTesters() {
  return unwrap(await supabase.rpc('admin_test_testers')) as TestTester[];
}
export async function addTestTester(email: string) {
  return unwrap(await supabase.rpc('admin_add_test_tester', { p_email: email })) as { ok: boolean; email?: string; reason?: string };
}
export async function removeTestTester(email: string) {
  return unwrap(await supabase.rpc('admin_remove_test_tester', { p_email: email })) as boolean;
}

/** On-demand events: queue reads for nearby breweries; returns the ones being read right now. */
export async function requestEventReads(lat: number, lon: number) {
  return unwrap(await supabase.rpc('request_event_reads', { p_lat: lat, p_lon: lon })) as string[];
}
export type EventReadStatus = { venue_id: string; done: boolean; found: number | null; read_at: string | null };
/** Brewery page: read this brewery's events now if they're stale. True while the read runs. */
export async function requestVenueRead(venueId: string) {
  return unwrap(await supabase.rpc('request_venue_read', { p_venue: venueId })) as boolean;
}

export async function eventReadStatus(ids: string[]) {
  return unwrap(await supabase.rpc('event_read_status', { p_venue_ids: ids })) as EventReadStatus[];
}

/** Opening splash: brewery count, the quote list, and a message that replaces the quote when set. */
export type SplashInfo = { breweries: number; quotes: string[]; message: string | null; trivia?: { week_of: string; theme: string }[] | null };
export async function splashInfo() {
  return unwrap(await supabase.rpc('splash_info')) as SplashInfo;
}
/** Staff: change the splash quotes and message (blank message = show quotes). */
export async function adminSetSplash(quotes: string[], message: string) {
  return unwrap(await supabase.rpc('admin_set_splash', { p_quotes: quotes, p_message: message })) as SplashInfo;
}

export type Badge = {
  key: string; name: string; blurb: string; unit: string; levels: number[];
  count: number; level: number; earned_at: string | null; level_at: string | null; new: boolean;
};
export type MyBadges = { title: string | null; breweries: number; earned: number; total: number; badges: Badge[] };
export type NewBadge = { key: string; name: string; level: number; levels: number };

/** Badges for the You tab and badges page; null while badges are switched off for this person. */
export async function myBadges() {
  return unwrap(await supabase.rpc('my_badges')) as MyBadges | null;
}
/** Badges earned in the last day and not shown yet; marks them shown. */
export async function newBadges() {
  return (unwrap(await supabase.rpc('new_badges')) as NewBadge[] | null) ?? [];
}
export async function markBadgesSeen() {
  unwrap(await supabase.rpc('mark_badges_seen'));
}

// Anytime Trivia ------------------------------------------------------------------------------
export type TriviaStatus = {
  week_of: string; city: string; checked_in: boolean; played_today: boolean; has_pool: boolean;
  my_best: number | null; players: number; score: number | null; city_rank: number | null; city_ranked: number;
  prize: string | null; needs_name: boolean; champ: { week_of: string; city: string } | null;
  theme?: TriviaTheme | null; upcoming?: TriviaTheme[];
  rounds_today?: number; round2_at?: string | null; round2_minutes?: number;
};
export type TriviaTheme = { week_of: string; theme: string; description: string | null };
export type TriviaQuestion =
  | { done: true }
  | { done: false; n: number; category: string; question: string; options: string[] | null; read_ms: number; ms_left: number; gone?: number[]; pick?: number | null };
export type TriviaResult = {
  score: number; correct: number; new_best: boolean; here_rank: number; here_players: number;
  city_rank: number | null; city_rank_before: number | null; city: string;
};
export type TriviaStanding = { venue_id: string; name: string; score: number; players: number; rank: number | null; here: boolean };
export type TriviaBoard = {
  week_of: string; city: string; hidden: boolean;
  top: { rank: number; best: number; name: string; me: boolean }[];
  me: { rank: number; best: number } | null;
  standings: TriviaStanding[];
};

/** The trivia card on a brewery page; null when trivia is off for this person. */
export async function triviaStatus(venueId: string) {
  return unwrap(await supabase.rpc('trivia_status', { p_venue: venueId })) as TriviaStatus | null;
}
/** True when this location is within 150 m of the brewery (same rule as starting a round). */
export async function triviaHere(venueId: string, at: { lat: number; lon: number }) {
  return unwrap(await supabase.rpc('trivia_here', { p_venue: venueId, p_lat: at.lat, p_lon: at.lon })) as boolean | null;
}
export async function triviaStart(venueId: string, at: { lat: number; lon: number; mocked?: boolean }) {
  return unwrap(await supabase.rpc('trivia_start', { p_venue: venueId, p_lat: at.lat, p_lon: at.lon, p_mocked: !!at.mocked })) as
    | { ok: true; round: number; round_no?: number }
    | { ok: false; reason: 'signed_out' | 'off' | 'unknown' | 'mock_location' | 'not_checked_in' | 'too_far' | 'no_questions' | 'played_today' | 'round2_wait'; ready_at?: string };
}
export async function triviaNext(round: number) {
  return unwrap(await supabase.rpc('trivia_next', { p_round: round })) as TriviaQuestion;
}
export async function triviaAnswer(round: number, n: number, choice: number | null) {
  return unwrap(await supabase.rpc('trivia_answer', { p_round: round, p_n: n, p_choice: choice })) as
    { right_index: number; points: number; score: number; fact?: string | null };
}
/** Pick or change an answer while the clock runs; returns the wrong answers dropped so far. */
export async function triviaPick(round: number, n: number, choice: number) {
  return unwrap(await supabase.rpc('trivia_pick', { p_round: round, p_n: n, p_choice: choice })) as
    { ok: boolean; reason?: 'gone' | 'closed'; pick?: number | null; gone: number[] };
}
/** At 15 s: score the final pick. wait_ms when called a little early. */
export async function triviaFinish(round: number, n: number) {
  return unwrap(await supabase.rpc('trivia_finish', { p_round: round, p_n: n })) as
    { wait_ms: number } | { right_index: number; points: number; score: number; choice: number | null; fact?: string | null };
}
export async function triviaResult(round: number) {
  return unwrap(await supabase.rpc('trivia_result', { p_round: round })) as TriviaResult;
}
export async function triviaBoard(venueId: string) {
  return unwrap(await supabase.rpc('trivia_board', { p_venue: venueId })) as TriviaBoard;
}
export async function triviaSetName(name: string | null, hidden: boolean) {
  unwrap(await supabase.rpc('trivia_set_name', { p_name: name, p_hidden: hidden }));
}
export type BoardName = { mode: 'nickname' | 'name' | 'hidden'; nickname: string | null; name: string | null; shown_as: string | null };
export async function myBoardName() {
  return unwrap(await supabase.rpc('my_board_name')) as BoardName;
}
export async function nicknameAvailable(nickname: string) {
  return unwrap(await supabase.rpc('nickname_available', { p_nickname: nickname })) as boolean;
}
/** Throws with a message to show (taken, too short, etc.). Null nickname/name keeps the saved one. */
export async function setBoardName(mode: BoardName['mode'], nickname: string | null, name: string | null) {
  return unwrap(await supabase.rpc('set_board_name', { p_mode: mode, p_nickname: nickname, p_name: name })) as BoardName;
}
export async function adminSetTriviaPrize(venueId: string, prize: string) {
  unwrap(await supabase.rpc('admin_set_trivia_prize', { p_venue: venueId, p_prize: prize }));
}
export async function triviaLoadQuestions(rows: { week_of: string; category: string; question: string; correct: string; wrong: string[]; difficulty?: string; status?: 'Live' | 'Retired' }[]) {
  return unwrap(await supabase.rpc('trivia_load_questions', { p_rows: rows })) as { loaded: number; weeks: Record<string, number> | null };
}
/** Public TV board for a brewery (no login). */
export async function triviaLoadThemes(rows: { week_of: string; theme: string; description?: string }[]) {
  return unwrap(await supabase.rpc('trivia_load_themes', { p_rows: rows })) as { loaded: number };
}
export async function triviaRound2Minutes() {
  return unwrap(await supabase.rpc('trivia_round2_minutes')) as number;
}
export async function adminSetTriviaRound2(minutes: number) {
  return unwrap(await supabase.rpc('admin_set_trivia_round2', { p_minutes: minutes })) as number;
}
export async function triviaHalftime(round: number) {
  return unwrap(await supabase.rpc('trivia_halftime', { p_round: round })) as
    { score: number; correct: number; rank_here: number; players_here: number };
}
export type TriviaActivity = {
  totals: { rounds: number; players: number; venues: number };
  days: { day: string; rounds: number; players: number; venues: number; finished: number; avg_score: number | null }[];
  venues: { venue_id: string; name: string; test: boolean; rounds: number; players: number; last_played: string }[];
};
export async function triviaActivity(days = 14) {
  return unwrap(await supabase.rpc('trivia_activity', { p_days: days })) as TriviaActivity;
}
export type OffHoursFlag = {
  user_id: string; who: string; venue_id: string; venue: string; tz: string;
  count: number; last_at: string; recent: string[]; others_here: number;
};
export type OffHours = {
  days: number; total: number; flags: OffHoursFlag[];
  venues: { venue_id: string; venue: string; people: number; count: number; last_at: string }[];
};
/** Staff: people checking in 3+ times while a venue's listed hours say it's closed. */
export async function adminOffHours(days = 90) {
  return unwrap(await supabase.rpc('admin_offhours_checkins', { p_days: days })) as OffHours;
}
export const triviaTvUrl = (venueId: string) => `https://crackem-support.pages.dev/tv/?v=${encodeURIComponent(venueId)}`;

// Crack It: daily five-letter word puzzle unlocked by a verified check-in (flag crack_it).
export type CrackitStatus = {
  has_puzzle: boolean; puzzle_no: number | null; theme: string | null; unlocked: boolean;
  played: boolean; played_venue: string | null; played_here: boolean | null;
  guesses: string[]; marks: string[]; solved: boolean; finished: boolean; answer: string | null;
  hint_pos: number | null; hint_letter: string | null; hint_available: boolean;
  streak: number; games: number; resets_at: string;
};
/** null when Crack It is off for this person. */
export async function crackitStatus(venueId: string) {
  return unwrap(await supabase.rpc('crackit_status', { p_venue: venueId })) as CrackitStatus | null;
}
export async function crackitStart(venueId: string, at: { lat: number; lon: number; mocked?: boolean }) {
  return unwrap(await supabase.rpc('crackit_start', { p_venue: venueId, p_lat: at.lat, p_lon: at.lon, p_mocked: !!at.mocked })) as
    | { ok: true; resumed: boolean }
    | { ok: false; reason: 'signed_out' | 'off' | 'no_puzzle' | 'mock_location' | 'not_checked_in' | 'too_far' };
}
export async function crackitGuess(word: string) {
  return unwrap(await supabase.rpc('crackit_guess', { p_word: word })) as
    | { ok: true; mark: string; n: number; solved: boolean; finished: boolean; answer: string | null; streak: number | null }
    | { ok: false; reason: 'off' | 'not_started' | 'finished' | 'five_letters' | 'not_a_word' };
}
export async function crackitHint() {
  return unwrap(await supabase.rpc('crackit_hint', {})) as
    | { ok: true; pos: number; letter: string }
    | { ok: false; reason: string };
}
