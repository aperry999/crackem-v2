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
import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Location from 'expo-location';
import * as Notifications from 'expo-notifications';
import * as TaskManager from 'expo-task-manager';
import { AppState, Platform } from 'react-native';

import { cancelReminder, notifyCheckedIn, notifyIncentiveHere, type AutoCheckIn } from './reminders';
import { supabase } from './supabase';

export const ARRIVAL_TASK = 'crackem-arrivals';
export const DWELL_TASK = 'crackem-dwell';
export const MOVE_TASK = 'crackem-moves';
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
    ?? await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced });
  const { data: arrived } = await supabase.rpc('record_arrival', {
    p_venue: venue, p_lat: fix.coords.latitude, p_lon: fix.coords.longitude,
    p_at: at, p_mocked: Boolean(fix.mocked),
  });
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
          if (eventType === Location.GeofencingEventType.Exit) await refreshRegions();
          return;
        }
        if (eventType === Location.GeofencingEventType.Enter) {
          await handleEnter(region.identifier, at);
        } else {
          // Android reports an exit for every circle we're outside of when they're registered.
          // Only a real departure (we saw them walk in) counts, or each re-registration would
          // set off another round of exits.
          if (!inside.delete(region.identifier)) return;
          await writeSet(INSIDE_KEY, inside);
          if ((await readDwell())?.venue === region.identifier) await stopDwell();
          const { data: left } = await supabase.rpc('record_departure', { p_venue: region.identifier, p_at: at });
          const r = left as (AutoCheckIn & { checked_in?: boolean }) | null;
          if (r?.checked_in) await notifyCheckedIn(region.identifier, r, true);
          // Moved on: re-centre the circles on where they are now.
          await refreshRegions();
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
      await refreshRegions(fix);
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
      const r = res as AutoCheckIn & { reason?: string };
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
  await refreshRegions();
  return true;
}

export async function disableArrivals() {
  await AsyncStorage.setItem(KEY, '0');
  await AsyncStorage.multiRemove([INSIDE_KEY, WATCHED_KEY, CENTRE_KEY]).catch(() => {});
  await stopDwell();
  await stopMoveWatch();
  if (await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false)) {
    await Location.stopGeofencingAsync(ARRIVAL_TASK);
  }
}

let refreshing: Promise<void> | null = null;

/** Point the geofences at the 19 nearest breweries plus the area around them. Called on app
 *  open, after each exit, on leaving the area, and (Android) after moving ~800 m. */
export function refreshRegions(fix?: Location.LocationObject): Promise<void> {
  // App open and a background wake-up can land together: run one at a time.
  refreshing ??= doRefresh(fix).finally(() => { refreshing = null; });
  return refreshing;
}

async function doRefresh(fix?: Location.LocationObject) {
  if (Platform.OS === 'web' || !(await arrivalsOn())) return;
  const bg = await Location.getBackgroundPermissionsAsync();
  if (bg.status !== 'granted') return;
  // Turned on before automatic check-ins existed: ask once for notifications while the app is open.
  if (AppState.currentState === 'active' && !(await Notifications.getPermissionsAsync()).granted) {
    await Notifications.requestPermissionsAsync().catch(() => null);
  }
  // A fresh reading: an old cached one (from home, say) would centre everything on the wrong place.
  // A coarse background fix is fine for picking the 19 nearest, but not for "standing inside one".
  const here = (fix && fix.coords.accuracy != null && fix.coords.accuracy <= 200 ? fix : null)
    ?? await Location.getLastKnownPositionAsync({ maxAge: 2 * 60e3, requiredAccuracy: 200 })
    ?? await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced });
  await startMoveWatch();
  const { data } = await supabase.rpc('geofence_venues', {
    p_lat: here.coords.latitude, p_lon: here.coords.longitude, p_limit: VENUE_COUNT,
  });
  const venues: Region[] = ((data ?? []) as { venue_id: string; lat: number; lon: number }[]).map((v) => ({
    identifier: v.venue_id, latitude: v.lat, longitude: v.lon, radius: RADIUS_M,
    notifyOnEnter: true, notifyOnExit: true,
  }));
  if (!venues.length) return;
  await AsyncStorage.setItem(CENTRE_KEY, JSON.stringify({ latitude: here.coords.latitude, longitude: here.coords.longitude })).catch(() => {});
  // The area: out to the farthest watched brewery (1–20 km). Past it, a closer set exists.
  const centre = { latitude: here.coords.latitude, longitude: here.coords.longitude };
  const far = Math.max(...venues.map((v) => metres(centre, v)));
  const area: Region = { identifier: AREA_ID, ...centre, radius: Math.min(20000, Math.max(1000, far)), notifyOnEnter: false, notifyOnExit: true };
  // Same breweries already watched: leave them alone (re-registering restarts the OS's
  // tracking and replays enter/exit events).
  const ids = venues.map((r) => r.identifier).sort().join(',');
  const prev = [...(await readSet(WATCHED_KEY))].sort().join(',');
  if (ids !== prev || !(await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false))) {
    await Location.startGeofencingAsync(ARRIVAL_TASK, [...venues, area]);
    await writeSet(WATCHED_KEY, new Set(venues.map((r) => r.identifier)));
  }
  // Still marked as inside a brewery we're clearly not at (its exit never came, or it's no longer
  // watched): forget it, or the next visit there is skipped as "already inside". No departure is
  // sent: we don't know when they really left, and a late one could credit a visit that was short.
  const inside = await readSet(INSIDE_KEY);
  const pos = new Map(venues.map((v) => [v.identifier, v]));
  const stale = [...inside].filter((id) => {
    const v = pos.get(id);
    return !v || metres(centre, v) > 250 + (here.coords.accuracy ?? 0);
  });
  if (stale.length) {
    stale.forEach((id) => inside.delete(id));
    await writeSet(INSIDE_KEY, inside);
    const dwell = await readDwell();
    if (dwell && stale.includes(dwell.venue)) await stopDwell();
  }
  // Already standing inside one: iPhones send no "enter" for a circle you're in when it's added,
  // so start the visit here (once; handleEnter skips one already counting).
  const at = new Date().toISOString();
  for (const v of venues) {
    if (metres(centre, v) <= RADIUS_M) await handleEnter(v.identifier, at, here).catch(() => {});
  }
}
