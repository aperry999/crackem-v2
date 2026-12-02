// Automatic check-ins (opt-in): the phone watches the 20 breweries nearest the person and
// tells the server when they walk in or leave. 15 minutes after walking in, it takes one
// fresh location reading per minute until the server confirms they're still there, checks
// them in and shows a notification. Leaving after 15+ minutes also checks them in (server
// side), in case the phone couldn't run the 15-minute check. Needs "Always" location.
// No tracking: only enter/exit of those 20 circles, plus readings while at a brewery.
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
const DWELL_KEY = 'crackem.arrivals.dwell';     // { venue, at } while counting a visit
const DWELL_MS = 15 * 60e3;
const DWELL_GIVE_UP_MS = 3 * 60 * 60e3;
const KEY = 'crackem.arrivals.on';
const INSIDE_KEY = 'crackem.arrivals.inside';   // venues the phone saw us walk into
const WATCHED_KEY = 'crackem.arrivals.watched'; // venue ids currently registered
const RADIUS_M = 120;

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
        if (eventType === Location.GeofencingEventType.Enter) {
          inside.add(region.identifier);
          await writeSet(INSIDE_KEY, inside);
          const fix = await Location.getLastKnownPositionAsync({ maxAge: 5 * 60e3 })
            ?? await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced });
          const { data: arrived } = await supabase.rpc('record_arrival', {
            p_venue: region.identifier, p_lat: fix.coords.latitude, p_lon: fix.coords.longitude,
            p_at: at, p_mocked: Boolean(fix.mocked),
          });
          if ((arrived as { ok?: boolean } | null)?.ok) {
            await startDwell(region.identifier);
            // An incentive here that's theirs to use: tell them (once a day per brewery).
            const { data: inc } = await supabase.rpc('arrival_incentive', { p_venue: region.identifier });
            if (inc) await notifyIncentiveHere(region.identifier, inc as { title: string; venue_name: string });
          }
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
          // Moved on: re-centre the 20 circles on where they are now.
          await refreshRegions();
        }
      } catch {
        // Offline or signed out: the 15-minute timer still works.
      }
    },
  );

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
  await AsyncStorage.multiRemove([INSIDE_KEY, WATCHED_KEY]).catch(() => {});
  await stopDwell();
  if (await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false)) {
    await Location.stopGeofencingAsync(ARRIVAL_TASK);
  }
}

/** Point the geofences at the 20 nearest breweries. Called on app open and after each exit. */
export async function refreshRegions() {
  if (Platform.OS === 'web' || !(await arrivalsOn())) return;
  const bg = await Location.getBackgroundPermissionsAsync();
  if (bg.status !== 'granted') return;
  // Turned on before automatic check-ins existed: ask once for notifications while the app is open.
  if (AppState.currentState === 'active' && !(await Notifications.getPermissionsAsync()).granted) {
    await Notifications.requestPermissionsAsync().catch(() => null);
  }
  const here = await Location.getLastKnownPositionAsync()
    ?? await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced });
  const { data } = await supabase.rpc('geofence_venues', {
    p_lat: here.coords.latitude, p_lon: here.coords.longitude, p_limit: 20,
  });
  const regions = ((data ?? []) as { venue_id: string; lat: number; lon: number }[]).map((v) => ({
    identifier: v.venue_id, latitude: v.lat, longitude: v.lon, radius: RADIUS_M,
    notifyOnEnter: true, notifyOnExit: true,
  }));
  if (!regions.length) return;
  // Same 20 breweries already watched: leave them alone (re-registering restarts the OS's
  // tracking and replays enter/exit events).
  const ids = regions.map((r) => r.identifier).sort().join(',');
  const prev = [...(await readSet(WATCHED_KEY))].sort().join(',');
  if (ids === prev && (await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false))) return;
  await Location.startGeofencingAsync(ARRIVAL_TASK, regions);
  await writeSet(WATCHED_KEY, new Set(regions.map((r) => r.identifier)));
}
