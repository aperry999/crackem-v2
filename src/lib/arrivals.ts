// Automatic check-ins (opt-in): the phone watches the 19 breweries nearest the person and
// tells the server when they walk in or leave. 15 minutes after walking in, it takes one
// fresh location reading per minute until the server confirms they're still there, checks
// them in and shows a notification. Leaving after 15+ minutes also checks them in (server
// side), in case the phone couldn't run the 15-minute check. Needs "Always" location.
// No tracking: only enter/exit of those 20 circles, plus readings while at a brewery.
// Android also gets a coarse "you've moved" reading every so often (MOVE_TASK): its exit events
// for the big area circle were sometimes missed, which left the phone watching breweries near
// home while the person sat at Rockpit for an hour (Dec 13).
// Off by default; turned on from the You tab.
// Re-registration (Dec 21): a phone restart or Android stopping the app drops the geofences, and
// nothing rebuilt them until the app was opened (silent for ~6 hours before Tactical, Dec 18). A
// periodic background task (BG_TASK) now rebuilds the list every hour or so, even after a restart,
// and a rebuild on app open or from that task always re-registers, even if the list is unchanged.
// Every rebuild, background run and geofence event goes into the geofence diary (geoLog).
import AsyncStorage from '@react-native-async-storage/async-storage';
import * as BackgroundTask from 'expo-background-task';
import * as Location from 'expo-location';
import * as Notifications from 'expo-notifications';
import * as TaskManager from 'expo-task-manager';
import { AppState, Platform } from 'react-native';

import { flushGeoLog, geoLog } from './geoLog';
import { cancelReminder, notifyCheckedIn, notifyIncentiveHere, type AutoCheckIn } from './reminders';
import { supabase } from './supabase';

export const ARRIVAL_TASK = 'crackem-arrivals';
export const DWELL_TASK = 'crackem-dwell';
export const MOVE_TASK = 'crackem-moves';
export const BG_TASK = 'crackem-geo-refresh';
const BG_INTERVAL_MIN = 60;                      // Android honours this roughly; iOS runs when it chooses
const REGISTERED_AT_KEY = 'crackem.arrivals.registeredAt';
const REREGISTER_AFTER_MS = 10 * 60e3;           // app open: re-register if the last one is older than this
const FIX_TIMEOUT_MS = 30e3;                     // a fresh location request gives up after this
const BG_RUN_LIMIT_MS = 4 * 60e3;                // a background run always ends within this

// Expo schedules the next background run only when the current one finishes, so a run that hangs
// (no location fix, a stalled request) would end the hourly runs until the app is opened.
// Everything a run waits on is bounded.
function withTimeout<T>(p: Promise<T>, ms: number): Promise<T | null> {
  return Promise.race([p, new Promise<null>((resolve) => setTimeout(() => resolve(null), ms))]);
}

/** A fresh reading, or null after FIX_TIMEOUT_MS. */
async function freshFix(): Promise<Location.LocationObject | null> {
  return withTimeout(
    Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced }).catch(() => null),
    FIX_TIMEOUT_MS,
  );
}
const CENTRE_KEY = 'crackem.arrivals.centre';   // where the circles were last centred
const MOVE_REFRESH_M = 500;                      // moved this far from that spot: re-centre
const DWELL_KEY = 'crackem.arrivals.dwell';     // { venue, at } while counting a visit
const DWELL_MS = 15 * 60e3;
const DWELL_GIVE_UP_MS = 3 * 60 * 60e3;
const KEY = 'crackem.arrivals.on';
const INSIDE_KEY = 'crackem.arrivals.inside';   // venues the phone saw us walk into
const WATCHED_KEY = 'crackem.arrivals.watched'; // venue ids currently registered
const RADIUS_M = 120;
// iOS watches at most 20 circles: 19 breweries plus one big "area" circle around them. Leaving
// the area re-centres everything on the new spot. Without it, a missed exit (the OS doesn't
// always send one) left the phone watching the breweries near where you last were.
const AREA_ID = '__area';
const VENUE_COUNT = 19;

async function readSet(key: string) {
  try { return new Set<string>(JSON.parse((await AsyncStorage.getItem(key)) ?? '[]')); } catch { return new Set<string>(); }
}
async function writeSet(key: string, s: Set<string>) {
  await AsyncStorage.setItem(key, JSON.stringify([...s])).catch(() => {});
}

type Region = Location.LocationRegion & { identifier: string };
/** Why the watch list is being rebuilt (goes into the diary). */
type Why = 'open' | 'enable' | 'bg' | 'exit' | 'area_exit' | 'move';
type Dwell = { venue: string; at: number };

async function readDwell(): Promise<Dwell | null> {
  try { return JSON.parse((await AsyncStorage.getItem(DWELL_KEY)) ?? 'null'); } catch { return null; }
}

/** Start the per-minute readings that end in an automatic check-in. */
async function startDwell(venue: string) {
  await AsyncStorage.setItem(DWELL_KEY, JSON.stringify({ venue, at: Date.now() } satisfies Dwell));
  const opts: Location.LocationTaskOptions = {
    accuracy: Location.Accuracy.Balanced, timeInterval: 60e3, distanceInterval: 0,
    pausesUpdatesAutomatically: false, showsBackgroundLocationIndicator: false,
  };
  try {
    // Android: a foreground service keeps the readings coming on time (shows a quiet notification).
    await Location.startLocationUpdatesAsync(DWELL_TASK, {
      ...opts,
      foregroundService: {
        notificationTitle: 'Counting your visit',
        notificationBody: 'You’ll be checked in after 15 minutes here.',
        notificationColor: '#C7801A', killServiceOnDestroy: false,
      },
    });
  } catch {
    // Android may refuse a foreground service from the background: readings still come, just
    // less often, and leaving after 15+ minutes checks them in anyway.
    await Location.startLocationUpdatesAsync(DWELL_TASK, opts).catch(() => {});
  }
}

async function stopDwell() {
  await AsyncStorage.removeItem(DWELL_KEY).catch(() => {});
  if (await Location.hasStartedLocationUpdatesAsync(DWELL_TASK).catch(() => false)) {
    await Location.stopLocationUpdatesAsync(DWELL_TASK).catch(() => {});
  }
}

/** Walked into a brewery's circle: tell the server, then start counting the 15 minutes. */
async function handleEnter(venue: string, at: string, fix?: Location.LocationObject) {
  const inside = await readSet(INSIDE_KEY);
  if (inside.has(venue)) return;  // already counting this one (e.g. Android's own enter event)
  inside.add(venue);
  await writeSet(INSIDE_KEY, inside);
  fix ??= await Location.getLastKnownPositionAsync({ maxAge: 5 * 60e3 })
    ?? await freshFix()
    // Older is still better than nothing: the server checks the distance and refuses a bad one.
    ?? await Location.getLastKnownPositionAsync({}).catch(() => null)
    ?? undefined;
  if (!fix) {
    // No location at all: forget it so the next enter or refresh can try again.
    inside.delete(venue);
    await writeSet(INSIDE_KEY, inside);
    await geoLog('arrival_refused', { venue, reason: 'no_fix' });
    return;
  }
  const { data: arrived } = await supabase.rpc('record_arrival', {
    p_venue: venue, p_lat: fix.coords.latitude, p_lon: fix.coords.longitude,
    p_at: at, p_mocked: Boolean(fix.mocked),
  });
  const reason = (arrived as { reason?: string } | null)?.reason;
  if (reason === 'too_far' || reason === 'stale') {
    // Not counted (the server takes arrivals within 150 m): forget it, so the next refresh or
    // enter can try again once they're really inside, instead of skipping it as "already inside".
    const now = await readSet(INSIDE_KEY);
    if (now.delete(venue)) await writeSet(INSIDE_KEY, now);
    await geoLog('arrival_refused', { venue, reason, accuracy_m: fix.coords.accuracy != null ? Math.round(fix.coords.accuracy) : null });
    return;
  }
  if ((arrived as { ok?: boolean } | null)?.ok) {
    await startDwell(venue);
    // An incentive here that's theirs to use: tell them (once a day per brewery).
    const { data: inc } = await supabase.rpc('arrival_incentive', { p_venue: venue });
    if (inc) await notifyIncentiveHere(venue, inc as { title: string; venue_name: string });
  }
}

const metres = (a: { latitude: number; longitude: number }, b: { latitude: number; longitude: number }) => {
  const r = Math.PI / 180, x = (b.longitude - a.longitude) * r * Math.cos(((a.latitude + b.latitude) / 2) * r);
  const y = (b.latitude - a.latitude) * r;
  return Math.sqrt(x * x + y * y) * 6371e3;
};

// Must be defined at module scope so the OS can wake the app headless for it.
if (Platform.OS !== 'web') {
  TaskManager.defineTask<{ eventType: Location.GeofencingEventType; region: Region }>(
    ARRIVAL_TASK,
    async ({ data, error }) => {
      if (error || !data) return;
      const { eventType, region } = data;
      const at = new Date().toISOString();
      try {
        const inside = await readSet(INSIDE_KEY);
        if (region.identifier === AREA_ID) {
          // Left the area we were watching: watch the breweries around here instead.
          if (eventType === Location.GeofencingEventType.Exit) {
            await refreshRegions(undefined, 'area_exit');
            await geoLog('area_exit');
          }
          return;
        }
        if (eventType === Location.GeofencingEventType.Enter) {
          // Diary after the real work, so a slow network can't hold up the arrival.
          const counting = inside.has(region.identifier);
          await handleEnter(region.identifier, at);
          await geoLog('enter', { venue: region.identifier, counting });
        } else {
          // Android reports an exit for every circle we're outside of when they're registered.
          // Only a real departure (we saw them walk in) counts, or each re-registration would
          // set off another round of exits.
          if (!inside.has(region.identifier)) return;
          // Double-check before ending a visit (Dec 27): right after the watch list is
          // re-registered, iPhone and Android can report a false exit for a circle we're
          // standing in (Gogo at KP's, Dec 24: the visit closed 4 seconds after it opened and the
          // 15 minutes never counted). A fresh reading inside the circle means it wasn't real.
          // Only a reasonably precise reading (100 m or better) can cancel an exit.
          const check = await freshFix();
          if (check && (check.coords.accuracy ?? Infinity) <= 100
              && region.latitude != null && region.longitude != null) {
            const away = metres({ latitude: region.latitude, longitude: region.longitude }, check.coords);
            if (away <= (region.radius ?? RADIUS_M)) {
              await geoLog('exit_ignored', {
                venue: region.identifier, away_m: Math.round(away),
                accuracy_m: check.coords.accuracy != null ? Math.round(check.coords.accuracy) : null,
              });
              return;
            }
          }
          inside.delete(region.identifier);
          await writeSet(INSIDE_KEY, inside);
          if ((await readDwell())?.venue === region.identifier) await stopDwell();
          const { data: left } = await supabase.rpc('record_departure', { p_venue: region.identifier, p_at: at });
          const r = left as (AutoCheckIn & { checked_in?: boolean }) | null;
          if (r?.checked_in) await notifyCheckedIn(region.identifier, r, true);
          await geoLog('exit', { venue: region.identifier, checked_in: Boolean(r?.checked_in) });
          // Moved on: re-centre the circles on where they are now.
          await refreshRegions(undefined, 'exit');
        }
      } catch {
        // Offline or signed out: the 15-minute timer still works.
      }
    },
  );

  // Android backup: a coarse reading after moving roughly 800 m. If we're far from where the
  // circles were centred, re-centre them (this is what the area exit should have done).
  TaskManager.defineTask<{ locations: Location.LocationObject[] }>(MOVE_TASK, async ({ data, error }) => {
    if (error || !data?.locations?.length) return;
    const fix = data.locations[data.locations.length - 1];
    try {
      const centre = JSON.parse((await AsyncStorage.getItem(CENTRE_KEY)) ?? 'null') as
        { latitude: number; longitude: number } | null;
      if (centre && metres(centre, fix.coords) < MOVE_REFRESH_M) return;
      await refreshRegions(fix, 'move');
      await geoLog('move', { moved_m: centre ? Math.round(metres(centre, fix.coords)) : null });
    } catch {
      // Offline: the next reading tries again.
    }
  });

  // One reading a minute while counting a visit. After 15 minutes, ask the server to check
  // them in; it re-checks the distance and its own arrival record.
  TaskManager.defineTask<{ locations: Location.LocationObject[] }>(DWELL_TASK, async ({ data, error }) => {
    if (error || !data?.locations?.length) return;
    const dwell = await readDwell();
    if (!dwell) { await stopDwell(); return; }
    const elapsed = Date.now() - dwell.at;
    if (elapsed > DWELL_GIVE_UP_MS) { await stopDwell(); return; }
    if (elapsed < DWELL_MS) return;
    const fix = data.locations[data.locations.length - 1];
    try {
      const { data: res, error: rpcError } = await supabase.rpc('auto_check_in', {
        p_venue: dwell.venue, p_lat: fix.coords.latitude, p_lon: fix.coords.longitude,
        p_mocked: Boolean(fix.mocked),
      });
      if (rpcError) {
        // Offline: try again next minute. The server refused (e.g. signed out): stop counting.
        if (rpcError.code) await stopDwell();
        return;
      }
      const r = res as AutoCheckIn & { reason?: string; venue_id?: string; redirected?: boolean };
      if (r.reason !== 'not_yet') {
        await geoLog('auto_result', { venue: dwell.venue, ok: Boolean(r.ok), reason: r.reason ?? null,
                                      went_to: r.venue_id ?? null, redirected: Boolean(r.redirected) });
      }
      if (r.ok) {
        await stopDwell();
        await cancelReminder(Number(r.checkin_id));
        await notifyCheckedIn(dwell.venue, r, false);
      } else if (r.reason !== 'not_yet') {
        // Left, already checked in, or a fake location: nothing more to count.
        await stopDwell();
      }
    } catch {
      // Try again with the next reading.
    }
  });
}

// Periodic rebuild: wakes the app every hour or so (Android: WorkManager, which survives a phone
// restart; iOS: whenever the system allows) and re-registers the watch list from scratch.
if (Platform.OS !== 'web') {
  TaskManager.defineTask(BG_TASK, async () => {
    try {
      if (!(await arrivalsOn())) return BackgroundTask.BackgroundTaskResult.Success;
      const registered = Number((await AsyncStorage.getItem(REGISTERED_AT_KEY)) ?? 0);
      await withTimeout(geoLog('bg_run', {
        geofencing: await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => null),
        mins_since_register: registered ? Math.round((Date.now() - registered) / 60e3) : null,
      }), 30e3);
      const finished = await withTimeout(refreshRegions(undefined, 'bg').then(() => true), BG_RUN_LIMIT_MS);
      if (!finished) await geoLog('bg_timeout', { limit_s: BG_RUN_LIMIT_MS / 1000 });
      await withTimeout(flushGeoLog(), 30e3);
      return BackgroundTask.BackgroundTaskResult.Success;
    } catch {
      return BackgroundTask.BackgroundTaskResult.Failed;
    }
  });
}

async function startBackgroundRefresh() {
  if (Platform.OS === 'web') return;
  if (await TaskManager.isTaskRegisteredAsync(BG_TASK).catch(() => false)) return;
  if ((await BackgroundTask.getStatusAsync().catch(() => null)) !== BackgroundTask.BackgroundTaskStatus.Available) return;
  await BackgroundTask.registerTaskAsync(BG_TASK, { minimumInterval: BG_INTERVAL_MIN }).catch(() => {});
}

async function stopBackgroundRefresh() {
  if (await TaskManager.isTaskRegisteredAsync(BG_TASK).catch(() => false)) {
    await BackgroundTask.unregisterTaskAsync(BG_TASK).catch(() => {});
  }
}

async function startMoveWatch() {
  if (Platform.OS !== 'android') return;
  if (await Location.hasStartedLocationUpdatesAsync(MOVE_TASK).catch(() => false)) return;
  // No foreground service, so no extra notification: Android delivers these a few times an hour
  // at most, which is plenty for noticing a drive across town.
  await Location.startLocationUpdatesAsync(MOVE_TASK, {
    accuracy: Location.Accuracy.Low, distanceInterval: 800, timeInterval: 5 * 60e3,
    deferredUpdatesDistance: 800, deferredUpdatesInterval: 5 * 60e3,
  }).catch(() => {});
}

async function stopMoveWatch() {
  if (await Location.hasStartedLocationUpdatesAsync(MOVE_TASK).catch(() => false)) {
    await Location.stopLocationUpdatesAsync(MOVE_TASK).catch(() => {});
  }
}

export async function arrivalsOn() {
  return (await AsyncStorage.getItem(KEY).catch(() => null)) === '1';
}

/** Ask for Always location and start watching. Returns false if the person said no. */
export async function enableArrivals(): Promise<boolean> {
  if (Platform.OS === 'web') return false;
  const fg = await Location.requestForegroundPermissionsAsync();
  if (fg.status !== 'granted') return false;
  const bg = await Location.requestBackgroundPermissionsAsync();
  if (bg.status !== 'granted') return false;
  await Notifications.requestPermissionsAsync().catch(() => null);
  await AsyncStorage.setItem(KEY, '1');
  await refreshRegions(undefined, 'enable');
  return true;
}

export async function disableArrivals() {
  await AsyncStorage.setItem(KEY, '0');
  await AsyncStorage.multiRemove([INSIDE_KEY, WATCHED_KEY, CENTRE_KEY, REGISTERED_AT_KEY]).catch(() => {});
  await stopDwell();
  await stopMoveWatch();
  await stopBackgroundRefresh();
  if (await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false)) {
    await Location.stopGeofencingAsync(ARRIVAL_TASK);
  }
}

let refreshing: Promise<void> | null = null;

/** Point the geofences at the 19 nearest breweries plus the area around them. Called on app
 *  open, after each exit, on leaving the area, (Android) after moving ~800 m, and from the
 *  periodic background task. */
export function refreshRegions(fix?: Location.LocationObject, why: Why = 'open'): Promise<void> {
  // App open and a background wake-up can land together: run one at a time.
  refreshing ??= doRefresh(fix, why).finally(() => { refreshing = null; });
  return refreshing;
}

async function doRefresh(fix: Location.LocationObject | undefined, why: Why) {
  if (Platform.OS === 'web' || !(await arrivalsOn())) return;
  const bg = await Location.getBackgroundPermissionsAsync();
  if (bg.status !== 'granted') return;
  // Turned on before automatic check-ins existed: ask once for notifications while the app is open.
  if (AppState.currentState === 'active' && !(await Notifications.getPermissionsAsync()).granted) {
    await Notifications.requestPermissionsAsync().catch(() => null);
  }
  // A fresh reading: an old cached one (from home, say) would centre everything on the wrong place.
  // A coarse background fix is fine for picking the 19 nearest, but not for "standing inside one".
  const recent = (fix && fix.coords.accuracy != null && fix.coords.accuracy <= 200 ? fix : null)
    ?? await Location.getLastKnownPositionAsync({ maxAge: 2 * 60e3, requiredAccuracy: 200 })
    ?? await freshFix();
  // No fresh reading in 30 s: an older one still picks a sensible list, but is never used to
  // decide they're standing inside a brewery (see the end of this function).
  const fresh = recent != null;
  const here = recent ?? await Location.getLastKnownPositionAsync({}).catch(() => null);
  if (!here) {
    await geoLog('rebuild', { why, n: 0, reason: 'no_fix' });
    return;
  }
  await startMoveWatch();
  await startBackgroundRefresh();
  const { data } = await supabase.rpc('geofence_venues', {
    p_lat: here.coords.latitude, p_lon: here.coords.longitude, p_limit: VENUE_COUNT,
  });
  const venues: Region[] = ((data ?? []) as { venue_id: string; lat: number; lon: number }[]).map((v) => ({
    identifier: v.venue_id, latitude: v.lat, longitude: v.lon, radius: RADIUS_M,
    notifyOnEnter: true, notifyOnExit: true,
  }));
  if (!venues.length) {
    await geoLog('rebuild', { why, n: 0 });
    return;
  }
  await AsyncStorage.setItem(CENTRE_KEY, JSON.stringify({ latitude: here.coords.latitude, longitude: here.coords.longitude })).catch(() => {});
  // The area: out to the farthest watched brewery (1–20 km). Past it, a closer set exists.
  const centre = { latitude: here.coords.latitude, longitude: here.coords.longitude };
  const far = Math.max(...venues.map((v) => metres(centre, v)));
  const area: Region = { identifier: AREA_ID, ...centre, radius: Math.min(20000, Math.max(1000, far)), notifyOnEnter: false, notifyOnExit: true };
  // Same breweries already watched: usually leave them alone (re-registering restarts the OS's
  // tracking and replays enter/exit events, which the inside-set guards absorb). But "started"
  // is Expo's own saved flag, not proof the OS still holds the geofences: after a phone restart
  // or Android stopping the app they can be gone with the flag still set. So the background task
  // always re-registers, and so does app open when the last registration is 10+ minutes old.
  const ids = venues.map((r) => r.identifier).sort().join(',');
  const prev = [...(await readSet(WATCHED_KEY))].sort().join(',');
  const started = await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false);
  const registeredAt = Number((await AsyncStorage.getItem(REGISTERED_AT_KEY).catch(() => null)) ?? 0);
  const stale = Date.now() - registeredAt > REREGISTER_AFTER_MS;
  const force = why === 'bg' || why === 'enable' || (why === 'open' && stale);
  const register = ids !== prev || !started || force;
  if (register) {
    await Location.startGeofencingAsync(ARRIVAL_TASK, [...venues, area]);
    await writeSet(WATCHED_KEY, new Set(venues.map((r) => r.identifier)));
    await AsyncStorage.setItem(REGISTERED_AT_KEY, String(Date.now())).catch(() => {});
  }
  await geoLog('rebuild', {
    why, n: venues.length, area_m: Math.round(area.radius), registered: register,
    reason: !register ? 'unchanged' : ids !== prev ? 'new_list' : !started ? 'not_started' : 'forced',
    // No location: the permission prompt promises Crackem never records where else you go.
    accuracy_m: here.coords.accuracy != null ? Math.round(here.coords.accuracy) : null,
  });
  // Still marked as inside a brewery we're clearly not at (its exit never came, or it's no longer
  // watched): forget it, or the next visit there is skipped as "already inside". No departure is
  // sent: we don't know when they really left, and a late one could credit a visit that was short.
  // Only on a fresh reading: an old one could "move" them out of a brewery they're still in.
  if (!fresh) return;
  const inside = await readSet(INSIDE_KEY);
  const pos = new Map(venues.map((v) => [v.identifier, v]));
  const staleInside = [...inside].filter((id) => {
    const v = pos.get(id);
    return !v || metres(centre, v) > 250 + (here.coords.accuracy ?? 0);
  });
  if (staleInside.length) {
    staleInside.forEach((id) => inside.delete(id));
    await writeSet(INSIDE_KEY, inside);
    const dwell = await readDwell();
    if (dwell && staleInside.includes(dwell.venue)) await stopDwell();
  }
  // Already standing inside one: iPhones send no "enter" for a circle you're in when it's added,
  // so start the visit here (once; handleEnter skips one already counting).
  const at = new Date().toISOString();
  for (const v of venues) {
    if (metres(centre, v) <= RADIUS_M) await handleEnter(v.identifier, at, here).catch(() => {});
  }
}
