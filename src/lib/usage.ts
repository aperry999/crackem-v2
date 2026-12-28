// First-party usage tracking (Aubrey, 2026-12-14): app opens, time in the app and screens viewed,
// stored in our own database (app_ping) for the weekly KPI email. No third-party SDK.
import AsyncStorage from '@react-native-async-storage/async-storage';
import Constants from 'expo-constants';
import { AppState, Platform } from 'react-native';

import { supabase, supabaseConfigured } from '@/lib/supabase';

const NEW_SESSION_AFTER_MS = 30 * 60 * 1000;
const PING_EVERY_MS = 60 * 1000;
const DEVICE_KEY = 'crk_device_id';

let device: string | null = null;
let session: string | null = null;
let lastActive = 0;
let timer: ReturnType<typeof setInterval> | null = null;
let started = false;

function randomId() {
  const h = '0123456789abcdef';
  let s = '';
  for (let i = 0; i < 32; i++) s += h[Math.floor(Math.random() * 16)];
  return `${s.slice(0, 8)}-${s.slice(8, 12)}-4${s.slice(13, 16)}-${'89ab'[Math.floor(Math.random() * 4)]}${s.slice(17, 20)}-${s.slice(20)}`;
}

export async function deviceId() {
  if (device) return device;
  try {
    device = await AsyncStorage.getItem(DEVICE_KEY);
    if (!device) {
      device = randomId();
      await AsyncStorage.setItem(DEVICE_KEY, device);
    }
  } catch {
    device = device ?? randomId();
  }
  return device;
}

async function ping(screen?: string) {
  if (!supabaseConfigured) return;
  const now = Date.now();
  if (!session || now - lastActive > NEW_SESSION_AFTER_MS) session = randomId();
  lastActive = now;
  try {
    await supabase.rpc('app_ping', {
      p_session: session, p_device: await deviceId(), p_platform: Platform.OS,
      p_version: Constants.expoConfig?.version ?? null, p_screen: screen ?? null,
    });
  } catch {
    // Usage numbers are best-effort; never bother the user about them.
  }
}

function startTimer() {
  if (!timer) timer = setInterval(() => { if (AppState.currentState === 'active') ping(); }, PING_EVERY_MS);
}

function stopTimer() {
  if (timer) clearInterval(timer);
  timer = null;
}

/** Call once at startup. Records the open and keeps the session alive while the app is in front. */
export function startUsageTracking() {
  if (started) return () => {};
  started = true;
  ping();
  startTimer();
  const sub = AppState.addEventListener('change', (s) => {
    if (s === 'active') { ping(); startTimer(); }
    else { if (session) lastActive = Date.now(); stopTimer(); }
  });
  return () => { sub.remove(); stopTimer(); started = false; };
}

/** Records a screen view, e.g. "venue/[id]" (route pattern, never the id itself). */
export function trackScreen(screen: string) {
  if (screen) ping(screen);
}
