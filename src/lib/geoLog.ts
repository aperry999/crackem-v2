// Geofence diary (Aubrey, Dec 21): a small record of what the phone does with automatic check-ins
// (watch list rebuilt, background run, geofence enter/exit), sent to Supabase (geo_log) so a missed
// check-in can be traced: was the list missing, out of date, or there and not fired?
// Events wait in a local queue and go up in batches, so a wake-up with no signal loses nothing.
// Best-effort: a failure here never touches check-ins. Rows are deleted server-side after 30 days.
import AsyncStorage from '@react-native-async-storage/async-storage';
import Constants from 'expo-constants';
import { Platform } from 'react-native';

import { supabase, supabaseConfigured } from './supabase';
import { deviceId } from './usage';

const QUEUE_KEY = 'crackem.geolog.queue';
const MAX_QUEUED = 300;   // offline for days: keep the newest
const BATCH = 200;        // the server takes at most 200 per call

type GeoEvent = { kind: string; at: string; detail: Record<string, unknown> };

async function readQueue(): Promise<GeoEvent[]> {
  try { return JSON.parse((await AsyncStorage.getItem(QUEUE_KEY)) ?? '[]'); } catch { return []; }
}

// One writer at a time: the app and a background wake-up can log in the same moment.
let chain: Promise<unknown> = Promise.resolve();
function serial<T>(fn: () => Promise<T>): Promise<T> {
  const next = chain.then(fn, fn);
  chain = next.catch(() => {});
  return next;
}

/** Note something that happened. Sends right away when it can; otherwise it waits in the queue. */
export function geoLog(kind: string, detail: Record<string, unknown> = {}): Promise<void> {
  if (Platform.OS === 'web') return Promise.resolve();
  const event: GeoEvent = { kind, at: new Date().toISOString(), detail };
  return serial(async () => {
    const q = await readQueue();
    q.push(event);
    await AsyncStorage.setItem(QUEUE_KEY, JSON.stringify(q.slice(-MAX_QUEUED))).catch(() => {});
  }).then(() => flushGeoLog());
}

/** Send whatever is queued. Signed out or offline: it stays queued for next time. */
export function flushGeoLog(): Promise<void> {
  if (Platform.OS === 'web' || !supabaseConfigured) return Promise.resolve();
  return serial(async () => {
    try {
      const q = await readQueue();
      if (!q.length) return;
      const { data: { session } } = await supabase.auth.getSession();
      if (!session) return;
      const batch = q.slice(0, BATCH);
      const { error } = await supabase.rpc('geo_log', {
        p_device: await deviceId(), p_platform: Platform.OS,
        p_version: Constants.expoConfig?.version ?? null, p_events: batch,
      });
      if (error) return;
      // Drop only what was sent: events logged during the call are kept.
      await AsyncStorage.setItem(QUEUE_KEY, JSON.stringify((await readQueue()).slice(batch.length))).catch(() => {});
    } catch {
      // Offline: try again with the next event.
    }
  });
}
