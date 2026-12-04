// Small moments of feedback: a buzz and, if turned on, a short chime. Used only for discovery
// moments (a check-in, a brewery that's new to you, an incentive used), never to reward drinking
// more: a repeat visit gets a light tap, no chime.
//
// expo-haptics and expo-audio are native modules. Older app builds don't have them, and this
// code reaches them by over-the-air update, so both load inside try/catch and do nothing if absent.
import AsyncStorage from '@react-native-async-storage/async-storage';
import { useSyncExternalStore } from 'react';

type Kind = 'checkin' | 'new' | 'redeem' | 'repeat' | 'tap' | 'win';

let Haptics: typeof import('expo-haptics') | null = null;
try { Haptics = require('expo-haptics'); } catch { Haptics = null; }
let Audio: typeof import('expo-audio') | null = null;
try { Audio = require('expo-audio'); } catch { Audio = null; }

const SOUNDS = {
  checkin: require('../../assets/sounds/checkin.wav'),
  new: require('../../assets/sounds/new.wav'),
  redeem: require('../../assets/sounds/redeem.wav'),
  win: require('../../assets/sounds/win.wav'),
} as const;

// Sounds: off unless the person turns them on (You tab). Kept on the phone.
const KEY = 'crackem.sounds.v1';
let soundsOn = false;
const listeners = new Set<() => void>();
AsyncStorage.getItem(KEY).then((v) => { soundsOn = v === '1'; listeners.forEach((l) => l()); }).catch(() => {});

export function useSoundsOn() {
  return useSyncExternalStore((l) => { listeners.add(l); return () => listeners.delete(l); }, () => soundsOn);
}
export function setSoundsOn(on: boolean) {
  soundsOn = on;
  listeners.forEach((l) => l());
  AsyncStorage.setItem(KEY, on ? '1' : '0').catch(() => {});
  if (on) feedback('checkin');   // a preview of what it sounds like
}
export const soundsAvailable = () => !!Audio;

let audioReady = false;
function play(kind: keyof typeof SOUNDS) {
  if (!soundsOn || !Audio) return;
  try {
    if (!audioReady) {
      // Respect the silent switch and mix with whatever else is playing (music in the bar).
      Audio.setAudioModeAsync({ playsInSilentMode: false, interruptionMode: 'mixWithOthers' }).catch(() => {});
      audioReady = true;
    }
    const p = Audio.createAudioPlayer(SOUNDS[kind]);
    p.volume = 0.6;
    p.play();
    setTimeout(() => { try { p.remove(); } catch {} }, 3000);
  } catch {}
}

export function feedback(kind: Kind) {
  try {
    if (Haptics) {
      if (kind === 'tap' || kind === 'repeat') Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light).catch(() => {});
      else Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success).catch(() => {});
      if (kind === 'new') setTimeout(() => Haptics?.impactAsync(Haptics.ImpactFeedbackStyle.Medium).catch(() => {}), 180);
    }
  } catch {}
  if (kind === 'checkin' || kind === 'new' || kind === 'redeem' || kind === 'win') play(kind);
}

// Spin Day wheel clicks: one player reused for every tick (dozens in four seconds), plus a light
// buzz. Call startTicks once per spin with the tick times in ms; it returns a cancel function.
let tickPlayer: { seekTo: (s: number) => unknown; play: () => void; remove: () => void; volume: number } | null = null;
export function startTicks(timesMs: number[]) {
  if (soundsOn && Audio && !tickPlayer) {
    try {
      Audio.setAudioModeAsync({ playsInSilentMode: false, interruptionMode: 'mixWithOthers' }).catch(() => {});
      audioReady = true;
      tickPlayer = Audio.createAudioPlayer(require('../../assets/sounds/tick.wav'));
      tickPlayer.volume = 0.5;
    } catch { tickPlayer = null; }
  }
  const timers = timesMs.map((ms) => setTimeout(() => {
    try { Haptics?.selectionAsync().catch(() => {}); } catch {}
    if (soundsOn && tickPlayer) { try { tickPlayer.seekTo(0); tickPlayer.play(); } catch {} }
  }, ms));
  return () => timers.forEach(clearTimeout);
}
