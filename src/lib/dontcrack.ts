// Don't Crack: a live bluffing game night at one brewery. The server runs the night; this file
// reads it and keeps the screen in step.
//
// The clock is the night's phase_ends_at. Each phone counts down against the server's time (the
// state carries server_now, so a phone with a wrong clock still counts right) and calls dc_advance
// at zero; the server moves the night once however many phones call. Changes arrive on the
// night's private Realtime channel; if nothing has arrived for 10 seconds we read dc_state anyway.
import { useCallback, useEffect, useRef, useState } from 'react';
import * as Notifications from 'expo-notifications';
import { AppState, Platform } from 'react-native';

import { supabase } from '@/lib/supabase';

function unwrap<T>({ data, error }: { data: T | null; error: { message: string } | null }): T {
  if (error) throw new Error(error.message);
  return data as T;
}

export type DcOption = { id: string; text: string };
export type DcRevealItem = {
  id: string; text: string; kind: 'player' | 'house' | 'truth'; authors: string[]; fooled: string[];
  author_photos?: (string | null)[]; fooled_photos?: (string | null)[];
};
export type DcBoardRow = { rank: number; name: string; score: number; place: number | null; me: boolean };
export type DcPrompt = { id: number; text: string };
// Brewery promo images (lobby and breaks). Image k shows from cycle_from + k * every_secs.
export type DcPromos = { images: { url: string; w: number | null; h: number | null }[]; every_secs?: number; show_secs?: number; cycle_from?: string };
export type DcPromo = { id: number; path: string; width: number | null; height: number | null; starts_on: string | null;
  ends_on: string | null; sort_order: number; active: boolean };
export async function dcPromosList(venue: string) {
  return unwrap(await supabase.rpc('dc_promos_list', { p_venue: venue })) as { max: number; today: string; promos: DcPromo[] };
}
export async function dcPromoAdd(venue: string, path: string, width: number, height: number) {
  return unwrap(await supabase.rpc('dc_promo_add', { p_venue: venue, p_path: path, p_width: width, p_height: height })) as { ok: boolean; reason?: string; active?: boolean };
}
export async function dcPromoUpdate(id: number, active: boolean, starts: string | null, ends: string | null) {
  return unwrap(await supabase.rpc('dc_promo_update', { p_id: id, p_active: active, p_starts: starts, p_ends: ends })) as { ok: boolean; reason?: string };
}
export async function dcPromoReorder(venue: string, ids: number[]) {
  return unwrap(await supabase.rpc('dc_promo_reorder', { p_venue: venue, p_ids: ids }));
}
export async function dcPromoDelete(id: number) {
  const r = unwrap(await supabase.rpc('dc_promo_delete', { p_id: id })) as { ok: boolean; path: string };
  if (r.ok) await supabase.storage.from('dc-promos').remove([r.path]);
  return r;
}
export async function dcPromosFor(venues: string[]) {
  return unwrap(await supabase.rpc('dc_promos_for', { p_venues: venues })) as { id: number; venue_id: string; path: string; starts_on: string | null; ends_on: string | null }[];
}
export const promoUrl = (path: string) => supabase.storage.from('dc-promos').getPublicUrl(path).data.publicUrl;
// The promo the TV is showing now, or the last one it showed (the first before any).
export function currentPromo(p: DcPromos | undefined, offsetMs: number) {
  if (!p || !p.images?.length || !p.cycle_from || !p.every_secs) return null;
  const e = (Date.now() + offsetMs - new Date(p.cycle_from).getTime()) / 1000;
  const k = Math.max(1, Math.floor(e / p.every_secs));
  return p.images[(k - 1) % p.images.length];
}

export type DcState = {
  night_id: number; venue_id: string; venue: string; starts_at: string; mode: 'family' | 'after_dark';
  status: 'scheduled' | 'lobby' | 'live' | 'paused' | 'finished' | 'cancelled';
  phase: 'lobby' | 'write' | 'vote' | 'reveal' | 'scores' | 'break' | 'halflie' | 'final';
  /** rounds: this night's round count; the last one is the player round. break_secs: this night's break. */
  round: number; q: number; rounds?: number; break_secs?: number; ends_at: string | null; paused_remaining_ms: number | null; server_now: string;
  room_code: string | null; players: number; joined: boolean; left?: boolean; staff: boolean; tv_url: string;
  /** One of the first 3 players still in the night: only they (and the TV) call dc_advance. */
  advancer?: boolean;
  checkin: { id: number; status: 'pending' | 'confirmed'; ready_at: string } | null;
  me: null | {
    score: number; place: number | null; eligible: boolean | null; name: string; prompt_id: number | null;
    prompt_answer: string | null; active: boolean; subject: boolean; photo?: string | null; photo_set?: boolean;
  };
  question?: { id: number; text: string; multiplier: number; about: string | null; about_photo?: string | null };
  my_fake?: string | null; done?: number; of?: number;
  options?: DcOption[]; my_vote?: string | null;
  reveal?: DcRevealItem[]; my_points?: number | null;
  leaderboard?: DcBoardRow[];
  promo?: string | null; promos?: DcPromos; optins?: number; optin_goal?: number; prompts?: DcPrompt[] | null;
  winner?: string | null; title?: string | null; top?: { place: number; name: string; score: number }[];
  best_lie?: { text: string; fooled: number } | null; badge_earned?: boolean | null;
  rematch?: DcRematch | null; rematch_of?: number | null; after_dark_requested?: boolean;
  league?: { market: string; rank: number; of: number } | null;
  /** Between rounds: the next round, what it counts, and this player's place right now. */
  next_round?: number; next_mult?: number; my_rank?: number | null;
  /** Lie of the half (break): up to 8 lies to pick the funniest from, and the winners after. */
  half_lie?: { options: DcHalfOption[]; my_vote: string | null } | null;
  half_winners?: DcHalfWinner[];
  /** People this player has fooled: all time (real breweries, finished nights) and tonight. */
  fooled?: { all: number; tonight: number; next: number; to_next: number; test_venue: boolean; passed: number | null };
};
export type DcHalfOption = { id: string; text: string; question: string };
export type DcHalfWinner = { text: string; question: string; votes: number; authors: { name: string; photo: string | null }[] };
export async function dcHalfVote(night: number, fake: string) {
  return unwrap(await supabase.rpc('dc_half_vote', { p_night: night, p_fake: fake })) as { ok: boolean; reason?: string };
}
/** You tab: people this player has fooled, all time, and the next milestone. */
export async function dcMyLiebation() {
  return unwrap(await supabase.rpc('dc_my_liebation')) as { played: number; fooled: number; next: number; to_next: number } | null;
}
/** "Round 3 counts triple": how a multiplier reads in a sentence. */
export const timesWord = (m: number) => (m === 2 ? 'double' : m === 3 ? 'triple' : `${m} times`);
/** The "Play again?" vote after the final screen. */
export type DcRematch = {
  state: 'voting' | 'created' | 'declined'; reason: 'not_enough' | 'max' | 'closing' | null;
  decide_at: string | null; starts_at: string | null; yes: number; need: number; night_id: number | null;
  after_dark_allowed: boolean; can_vote: boolean; my_vote: boolean | null; my_after_dark: boolean | null; in_rematch: boolean;
};
export type DcVenueNight = { id: number; starts_at: string; status: DcState['status']; mode: DcState['mode']; joined: boolean; players: number };

export async function dcVenueNights(venueId: string) {
  return (unwrap(await supabase.rpc('dc_venue_nights', { p_venue: venueId })) ?? []) as DcVenueNight[];
}
export async function dcMyNight() {
  return unwrap(await supabase.rpc('dc_my_night')) as number | null;
}
export async function dcState(night: number) {
  return unwrap(await supabase.rpc('dc_state', { p_night: night })) as DcState | null;
}
export async function dcJoin(night: number, at: { lat: number; lon: number; mocked?: boolean } | null, roomCode: string | null) {
  return unwrap(await supabase.rpc('dc_join', {
    p_night: night, p_lat: at?.lat ?? null, p_lon: at?.lon ?? null, p_room_code: roomCode, p_mocked: at?.mocked ?? false,
  })) as
    { ok: boolean; reason?: string; opens_at?: string };
}
export async function dcSetPrompt(night: number, prompt: number | null, answer: string | null) {
  return unwrap(await supabase.rpc('dc_set_prompt', { p_night: night, p_prompt: prompt, p_answer: answer })) as { ok: boolean; reason?: string };
}
export async function dcSubmitFake(nq: number, text: string) {
  return unwrap(await supabase.rpc('dc_submit_fake', { p_nq: nq, p_text: text })) as { ok: boolean; reason?: string; text?: string };
}
export async function dcVote(nq: number, option: string) {
  return unwrap(await supabase.rpc('dc_vote', { p_nq: nq, p_option: option })) as { ok: boolean; reason?: string };
}
export async function dcRematchVote(night: number, yes: boolean, afterDark: boolean | null = null) {
  return unwrap(await supabase.rpc('dc_rematch_vote', { p_night: night, p_yes: yes, p_after_dark: afterDark })) as { ok: boolean; reason?: string };
}
export async function dcApproveAfterDark(night: number, ok: boolean) {
  return unwrap(await supabase.rpc('dc_approve_after_dark', { p_night: night, p_ok: ok })) as { ok: boolean; reason?: string };
}
export async function dcAdvance(night: number) {
  return unwrap(await supabase.rpc('dc_advance', { p_night: night })) as string;
}

/** Why a fake or prompt answer was refused, in words for the player. */
export const DC_REASON: Record<string, string> = {
  too_close: 'That’s the real answer (or too close to it). Write a fake one.',
  blocked: 'Let’s keep it friendly. Try different words.',
  empty: 'Type an answer first.',
  too_long: 'Keep it under 60 characters.',
  closed: 'Time’s up for this one.',
  about_you: 'This one’s about you. Sit back and watch.',
  next_question: 'You joined mid-question. You’re in from the next one.',
  not_an_option: 'That option isn’t on your screen any more.',
  too_far: 'You need to be at the brewery to play. Try again once you’re there (location on).',
  mocked: 'Your phone is reporting a fake location. Turn that off to play.',
  bad_code: 'That room code doesn’t match. Check the TV.',
  in_other_night: 'You’re already in another game night.',
  not_open: 'The lobby isn’t open yet.',
  over: 'This game night is over.',
  not_found: 'This game night isn’t available.',
  signed_out: 'Sign in on the You tab to play.',
  too_late: 'The player round has started, so prompts are closed.',
  answered_tonight: 'You answered that one earlier tonight. Pick a different prompt.',
  not_joined: 'Only players from this game can vote.',
};

/** Live state for one night: realtime first, a read every 10 s if the channel goes quiet, and (for
 * the night's 3 advancers) a dc_advance call when the countdown reaches zero. `left` is seconds left in the phase. */
export function useNight(night: number | null) {
  const [st, setSt] = useState<DcState | null | undefined>(undefined);
  const [left, setLeft] = useState(0);
  const offset = useRef(0);          // server time minus phone time, ms
  const lastMsg = useRef(0);
  const advancing = useRef<string | null>(null);
  const stRef = useRef<DcState | null | undefined>(undefined);

  const load = useCallback(async () => {
    if (!night) return;
    try {
      const s = await dcState(night);
      if (s) offset.current = new Date(s.server_now).getTime() - Date.now();
      stRef.current = s;
      setSt(s);
    } catch { /* keep what's on screen; the next tick tries again */ }
  }, [night]);
  const pending = useRef(false);
  const soon = useCallback(() => {
    if (pending.current) return;
    pending.current = true;
    setTimeout(() => { pending.current = false; load(); }, Math.random() * 750);
  }, [load]);

  // Realtime channel, private to this night's players. Re-subscribe when joining changes access.
  const joined = st?.joined ?? false;
  useEffect(() => {
    if (!night) return;
    let ch: ReturnType<typeof supabase.channel> | null = null;
    let gone = false;
    (async () => {
      await supabase.realtime.setAuth();
      if (gone) return;
      ch = supabase.channel(`dc_night:${night}`, { config: { private: true } })
        .on('broadcast', { event: '*' }, (msg) => {
          lastMsg.current = Date.now();
          const p = msg.payload as { event?: string; done?: number; of?: number; count?: number };
          if (msg.event === 'progress' && stRef.current) {
            setSt({ ...stRef.current, done: p.done, of: p.of });
          } else if (msg.event === 'players' && typeof p.count === 'number' && stRef.current) {
            // A join or leave only changes the count: no need for every phone to read the night again.
            setSt({ ...stRef.current, players: p.count });
          } else {
            // Spread the room's reads over most of a second instead of all at once.
            soon();
          }
        })
        .subscribe();
    })();
    return () => { gone = true; if (ch) supabase.removeChannel(ch); };
  }, [night, joined, soon]);

  // First read, and back to the right screen whenever the app returns to the foreground.
  useEffect(() => {
    Promise.resolve().then(load);
    const sub = AppState.addEventListener('change', (s) => { if (s === 'active') load(); });
    return () => sub.remove();
  }, [load]);

  // Countdown, advance at zero, and the 10 s fallback read.
  useEffect(() => {
    const t = setInterval(() => {
      const s = stRef.current;
      if (!s || !night) return;
      if (Date.now() - lastMsg.current > 10000) { lastMsg.current = Date.now(); load(); }
      if (!s.ends_at || s.status === 'paused') { setLeft(s.paused_remaining_ms ? Math.ceil(s.paused_remaining_ms / 1000) : 0); return; }
      const ms = new Date(s.ends_at).getTime() - (Date.now() + offset.current);
      setLeft(Math.max(0, Math.ceil(ms / 1000)));
      const key = `${s.phase}/${s.round}/${s.q}/${s.ends_at}`;
      const due = ['scheduled', 'lobby', 'live'].includes(s.status) || (s.status === 'finished' && s.rematch?.state === 'voting');
      if (ms <= 0 && advancing.current !== key && due) {
        advancing.current = key;
        if (s.advancer) {
          // Only the first 3 players call, 0.5 to 2 s after zero; the TV and a server job every
          // 5 seconds cover the rest. Everyone else waits for the realtime update.
          setTimeout(() => { dcAdvance(night).catch(() => {}).finally(load); }, 500 + Math.random() * 1500);
        }
      }
    }, 250);
    return () => clearInterval(t);
  }, [night, load]);

  return { st, left, reload: load };
}

/** "Back in 2 minutes": a local notification 2 minutes before the break ends, for breaks of 3
 * minutes or more. Rescheduled when the break's end moves (staff changed its length), cancelled
 * when the break is over, paused or cancelled, or the player leaves. A change made while the app
 * is in the background reaches the phone only when the app is opened again. */
export function useBreakReminder(st: DcState | null) {
  const night = st?.night_id;
  const on = !!st && st.joined && st.status === 'live' && st.phase === 'break' && (st.break_secs ?? 0) >= 180 && !!st.ends_at;
  const endsAt = on ? st!.ends_at : null;
  const next = st ? (st.next_round ?? st.round + 1) : null;
  const serverNow = st?.server_now;
  useEffect(() => {
    if (!night || Platform.OS === 'web') return;
    if (!endsAt) { cancelBreakReminder(night); return; }
    const offset = serverNow ? new Date(serverNow).getTime() - Date.now() : 0;
    const when = new Date(new Date(endsAt).getTime() - offset - 120000);
    if (when.getTime() <= Date.now() + 5000) { cancelBreakReminder(night); return; }
    (async () => {
      const perm = await Notifications.getPermissionsAsync().catch(() => null);
      const granted = perm?.granted || (perm?.canAskAgain && (await Notifications.requestPermissionsAsync().catch(() => null))?.granted);
      if (!granted) return;
      await Notifications.scheduleNotificationAsync({
        identifier: `dc-break-${night}`,
        content: { title: 'Liebation', body: `Round ${next} starts in 2 minutes.`, data: { dcNight: night } },
        trigger: { type: Notifications.SchedulableTriggerInputTypes.DATE, date: when },
      }).catch(() => {});
    })();
  }, [night, endsAt, next, serverNow]);
}
export function cancelBreakReminder(night: number) {
  if (Platform.OS === 'web') return;
  Notifications.cancelScheduledNotificationAsync(`dc-break-${night}`).catch(() => {});
}

// Staff -----------------------------------------------------------------------------------------
export type DcAdminNight = {
  id: number; venue: string; venue_id: string; market_id: string; market: string; starts_at: string; tz: string;
  status: DcState['status']; phase: DcState['phase']; round: number; q: number; ends_at: string | null; room_code: string;
  mode: DcState['mode']; problem: string | null; no_charge: boolean; players: number; bill_cents: number | null;
  rematch_of?: number | null; after_dark_requested?: boolean;
};
export type DcQuestion = {
  id: number; kind: 'general' | 'local' | 'brewery'; venue_id: string | null; venue: string | null; market_id: string | null;
  question: string; answer: string; house_lies: string[]; source_url: string | null; family_safe: boolean;
  status: 'draft' | 'approved' | 'rejected' | 'retired'; used: number;
};
export async function dcAdminNights(market: string | null = null, status: string | null = null) {
  return unwrap(await supabase.rpc('dc_admin_nights', { p_market: market, p_status: status })) as DcAdminNight[];
}
export async function dcAdminNight(id: number) {
  return unwrap(await supabase.rpc('dc_admin_night', { p_night: id })) as {
    night: { id: number; status: string; phase: string; round_no: number; q_no: number; room_code: string; problem: string | null; starts_at: string; break_secs: number | null };
    venue: string; tv_url: string;
    players: { name: string; photo: string | null; photo_hidden: boolean; left?: boolean; score: number; fooled: number; method: string; staff: boolean; eligible: boolean | null; place: number | null; opted_in: boolean; checked_in: boolean }[];
    question: { text: string; truth: string; round: number; q: number } | null;
    fakes: { id: string; text: string; kind: string; by: string | null; hidden: boolean; merged: boolean }[];
    bill: { player_count: number; amount_cents: number; no_charge: boolean } | null;
  } | null;
}
export async function dcSchedule(venues: string[], localStart: string, mode: string, promo: string, noCharge: boolean, rematch: boolean, promoIds: number[] | null = null, breakMins: number | null = null) {
  return unwrap(await supabase.rpc('dc_schedule_night', {
    p_venues: venues, p_local_start: localStart, p_mode: mode, p_promo: promo, p_no_charge: noCharge, p_rematch: rematch, p_promo_ids: promoIds,
    p_break_mins: breakMins,
  })) as { ok: boolean; ids: number[] };
}
/** Staff: this night's break between rounds, in minutes (null = back to the shared setting). */
export async function dcSetBreak(night: number, mins: number | null) {
  return unwrap(await supabase.rpc('dc_set_break', { p_night: night, p_mins: mins })) as { ok: boolean; reason?: string; break_secs?: number };
}
export async function dcStaff(fn: 'dc_cancel_night' | 'dc_start_now' | 'dc_pause' | 'dc_resume', night: number) {
  return unwrap(await supabase.rpc(fn, { p_night: night })) as { ok: boolean; reason?: string; need?: number };
}
export async function dcHideFake(id: string) {
  return unwrap(await supabase.rpc('dc_hide_fake', { p_fake: id })) as { ok: boolean; reason?: string };
}
export async function dcAdminQuestions(status: string | null = null) {
  return unwrap(await supabase.rpc('dc_admin_questions', { p_status: status, p_kind: null })) as {
    questions: DcQuestion[]; counts: { kind: string; venue: string | null; market: string | null; approved: number; draft: number }[];
  };
}
export async function dcSaveQuestion(q: Partial<DcQuestion>) {
  return unwrap(await supabase.rpc('dc_admin_save_question', { p: q })) as number;
}
export async function dcImportQuestions(rows: Partial<DcQuestion>[]) {
  return unwrap(await supabase.rpc('dc_admin_import_questions', { p_rows: rows })) as { imported: number; failed: { question: string; error: string }[] };
}
export async function dcSetQuestionStatus(id: number, status: DcQuestion['status']) {
  unwrap(await supabase.rpc('dc_admin_set_question_status', { p_id: id, p_status: status }));
}
export async function dcAdminLists() {
  return unwrap(await supabase.rpc('dc_admin_lists')) as {
    prompts: { id: number; prompt: string; house_lies: string[]; active: boolean }[];
    words: { word: string; list: 'always' | 'family' }[];
    settings: { key: string; value: string }[];
  };
}
export async function dcSavePrompt(id: number | null, prompt: string, lies: string[], active: boolean) {
  return unwrap(await supabase.rpc('dc_admin_save_prompt', { p_id: id, p_prompt: prompt, p_lies: lies, p_active: active })) as number;
}
export async function dcSetWord(word: string, list: 'always' | 'family', on: boolean) {
  unwrap(await supabase.rpc('dc_admin_set_word', { p_word: word, p_list: list, p_on: on }));
}
export async function dcSetSetting(key: string, value: string) {
  unwrap(await supabase.rpc('dc_admin_set_setting', { p_key: key, p_value: value }));
}

/** CSV with a header row: question, answer, lie1, lie2, lie3, kind, venue_id, market_id, source_url, family_safe.
 * Handles quoted fields with commas and doubled quotes. */
export function parseQuestionCsv(text: string): Partial<DcQuestion>[] {
  const rows: string[][] = [];
  let row: string[] = []; let cell = ''; let q = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (q) {
      if (c === '"' && text[i + 1] === '"') { cell += '"'; i++; } else if (c === '"') q = false; else cell += c;
    } else if (c === '"') q = true;
    else if (c === ',' || c === '\t') { row.push(cell); cell = ''; }
    else if (c === '\n' || c === '\r') {
      if (c === '\r' && text[i + 1] === '\n') i++;
      row.push(cell); cell = ''; if (row.some((x) => x.trim())) rows.push(row); row = [];
    } else cell += c;
  }
  row.push(cell); if (row.some((x) => x.trim())) rows.push(row);
  if (!rows.length) return [];
  const head = rows[0].map((h) => h.trim().toLowerCase().replace(/[^a-z0-9]+/g, '_'));
  const col = (r: string[], ...names: string[]) => {
    for (const n of names) { const i = head.indexOf(n); if (i >= 0) return (r[i] ?? '').trim(); }
    return '';
  };
  return rows.slice(1).map((r) => ({
    question: col(r, 'question'), answer: col(r, 'answer'),
    house_lies: [col(r, 'lie1', 'house_lie_1', 'lie_1'), col(r, 'lie2', 'house_lie_2', 'lie_2'), col(r, 'lie3', 'house_lie_3', 'lie_3')].filter(Boolean),
    kind: (col(r, 'kind') || 'general') as DcQuestion['kind'],
    venue_id: col(r, 'venue_id', 'venue') || null, market_id: col(r, 'market_id', 'market') || null,
    source_url: col(r, 'source_url', 'source') || null,
    family_safe: !/^(n|no|false|0)$/i.test(col(r, 'family_safe', 'family')),
    status: 'draft' as const,
  })).filter((x) => x.question && x.answer);
}

// City league ------------------------------------------------------------------------------------
export type DcLeagueMarket = { id: string; name: string; months: string[] };
export type DcLeague = {
  market: string; month: string; shown: boolean; final?: boolean; need: number; have?: number; min_nights?: number;
  breweries?: { venue_id: string; name: string; score: number; rank: number | null; nights: number; champion: boolean }[];
  players?: { name: string; score: number; rank: number; nights: number; champion: boolean; me: boolean }[];
  me?: { rank: number; score: number; nights: number; of: number } | null;
  nights?: {
    night_id: number; venue: string; date: string; eligible: number | null; questions: number | null; score: number | null;
    counted: boolean | null; why_not: string | null; top: { name: string; score: number; per_q: number }[] | null;
  }[] | null;
};
export async function dcLeagueMarkets() {
  return (unwrap(await supabase.rpc('dc_league_markets')) ?? []) as DcLeagueMarket[];
}
export async function dcLeagueStandings(market: string, month: string | null) {
  return unwrap(await supabase.rpc('dc_league_standings', { p_market: market, p_month: month })) as DcLeague;
}
