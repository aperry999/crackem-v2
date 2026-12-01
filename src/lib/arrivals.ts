// Arrival detection (opt-in): the phone watches the 20 breweries nearest the person and
// tells the server when they walk in or leave, so time spent before opening the app counts
// toward the 15-minute check-in. Needs "Always" location. No tracking: only enter/exit of
// those 20 circles is reported. Off by default; turned on from the You tab.
import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Location from 'expo-location';
import * as TaskManager from 'expo-task-manager';
import { Platform } from 'react-native';

import { supabase } from './supabase';

export const ARRIVAL_TASK = 'crackem-arrivals';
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
          await supabase.rpc('record_arrival', {
            p_venue: region.identifier, p_lat: fix.coords.latitude, p_lon: fix.coords.longitude,
            p_at: at, p_mocked: Boolean(fix.mocked),
          });
        } else {
          // Android reports an exit for every circle we're outside of when they're registered.
          // Only a real departure (we saw them walk in) counts, or each re-registration would
          // set off another round of exits.
          if (!inside.delete(region.identifier)) return;
          await writeSet(INSIDE_KEY, inside);
          await supabase.rpc('record_departure', { p_venue: region.identifier, p_at: at });
          // Moved on: re-centre the 20 circles on where they are now.
          await refreshRegions();
        }
      } catch {
        // Offline or signed out: the 15-minute timer still works.
      }
    },
  );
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
  await AsyncStorage.setItem(KEY, '1');
  await refreshRegions();
  return true;
}

export async function disableArrivals() {
  await AsyncStorage.setItem(KEY, '0');
  await AsyncStorage.multiRemove([INSIDE_KEY, WATCHED_KEY]).catch(() => {});
  if (await Location.hasStartedGeofencingAsync(ARRIVAL_TASK).catch(() => false)) {
    await Location.stopGeofencingAsync(ARRIVAL_TASK);
  }
}

/** Point the geofences at the 20 nearest breweries. Called on app open and after each exit. */
export async function refreshRegions() {
  if (Platform.OS === 'web' || !(await arrivalsOn())) return;
  const bg = await Location.getBackgroundPermissionsAsync();
  if (bg.status !== 'granted') return;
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
