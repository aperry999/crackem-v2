// Don't Crack join selfies. Optional: a player who skips plays exactly the same and shows as
// initials. The phone takes the photo with the front camera, crops it square and shrinks it to
// 640 px before upload, so the stored file is small and the frame is drawn by each screen.
//
// Files go to the private dc-photos bucket as <night>/<user>.jpg. Screens never see paths: the
// game state carries an opaque key per player, and the dc-photos Edge Function trades keys for
// links that expire after 10 minutes.
import { requireOptionalNativeModule } from 'expo';
import { useEffect, useRef, useState } from 'react';

import { supabase } from '@/lib/supabase';

/** False on app builds made before the camera was added: the selfie step is simply not offered. */
export const canTakeSelfie = !!requireOptionalNativeModule('ExponentImagePicker') && !!requireOptionalNativeModule('ExpoImageManipulator');

/** Front camera, then a centred square at 640 px. Null if the player cancels or says no to the camera. */
export async function takeSelfie(): Promise<{ uri: string } | { denied: true } | null> {
  if (!canTakeSelfie) return null;
  // Loaded only here: importing these on an older build (no native module) would crash.
  const Picker = await import('expo-image-picker');
  const Manip = await import('expo-image-manipulator');
  const perm = await Picker.requestCameraPermissionsAsync();
  if (!perm.granted) return { denied: true };
  const r = await Picker.launchCameraAsync({ cameraType: Picker.CameraType.front, mediaTypes: ['images'], quality: 0.9, exif: false });
  if (r.canceled || !r.assets?.[0]) return null;
  const a = r.assets[0];
  const side = Math.min(a.width, a.height);
  const out = await Manip.manipulateAsync(a.uri, [
    { crop: { originX: Math.round((a.width - side) / 2), originY: Math.round((a.height - side) / 2), width: side, height: side } },
    { resize: { width: 640, height: 640 } },
  ], { compress: 0.72, format: Manip.SaveFormat.JPEG });
  return { uri: out.uri };
}

/** Upload after joining (the storage rules only let players of an open night write their own file),
 * then record it. Says which step failed; recording is retried once. */
export async function uploadSelfie(night: number, uri: string): Promise<{ ok: true } | { ok: false; step: 'upload' | 'save' }> {
  const { data: { session } } = await supabase.auth.getSession();
  const uid = session?.user.id;
  if (!uid) return { ok: false, step: 'upload' };
  try {
    const body = await (await fetch(uri)).arrayBuffer();
    const { error } = await supabase.storage.from('dc-photos')
      .upload(`${night}/${uid}.jpg`, body, { contentType: 'image/jpeg', upsert: true });
    if (error) return { ok: false, step: 'upload' };
  } catch { return { ok: false, step: 'upload' }; }
  for (let attempt = 0; attempt < 2; attempt++) {
    const { data, error } = await supabase.rpc('dc_set_photo', { p_night: night, p_on: true });
    if (!error && (data as { ok: boolean } | null)?.ok) return { ok: true };
    if (attempt === 0) await new Promise((r) => setTimeout(r, 800));
  }
  return { ok: false, step: 'save' };
}

export const SELFIE_ERROR = {
  upload: 'Couldn’t upload the photo. You’re still in the game.',
  save: 'The photo uploaded but couldn’t be added to the game. You’re still in.',
};

/** Leave a night. Deletes the player's photo file first (only allowed while still in), then leaves. */
export async function dcLeave(night: number) {
  const { data: { session } } = await supabase.auth.getSession();
  const uid = session?.user.id;
  if (uid) await supabase.storage.from('dc-photos').remove([`${night}/${uid}.jpg`]).catch(() => {});
  const { data, error } = await supabase.rpc('dc_leave', { p_night: night });
  if (error) throw new Error(error.message);
  return data as { ok: boolean; reason?: string };
}

export async function removeSelfie(night: number) {
  await supabase.rpc('dc_set_photo', { p_night: night, p_on: false });
}

export async function dcHidePhoto(night: number, key: string, hidden: boolean) {
  const { data, error } = await supabase.rpc('dc_hide_photo', { p_night: night, p_key: key, p_hidden: hidden });
  if (error) throw new Error(error.message);
  return data as { ok: boolean; reason?: string };
}

/** Signed links for the photo keys on screen. Fetches again when a new key shows up and before the
 * links expire. A key that disappears (hidden by staff) simply stops being drawn. */
export function usePhotoUrls(night: number | null, keys: (string | null | undefined)[]) {
  const [urls, setUrls] = useState<Record<string, string>>({});
  const [tick, setTick] = useState(0);
  const fetchedAt = useRef(0);
  const busy = useRef(false);
  const want = keys.filter((k): k is string => !!k);
  const missing = want.some((k) => !urls[k]);
  const sig = want.slice().sort().join(',');
  useEffect(() => {
    if (!night || !want.length || busy.current) return;
    if (!missing && Date.now() - fetchedAt.current < 8 * 60_000) return;
    busy.current = true;
    supabase.functions.invoke('dc-photos', { body: { night } })
      .then(({ data }) => {
        const d = data as { ok: boolean; urls?: Record<string, string> } | null;
        if (d?.ok && d.urls) { setUrls(d.urls); fetchedAt.current = Date.now(); }
      })
      .catch(() => {})
      .finally(() => { busy.current = false; });
  }, [night, sig, missing, tick]); // eslint-disable-line react-hooks/exhaustive-deps
  // Refresh before the 10-minute links run out on a long reveal or break.
  useEffect(() => {
    const t = setInterval(() => setTick((n) => n + 1), 60_000);
    return () => clearInterval(t);
  }, []);
  return (key: string | null | undefined) => (key ? urls[key] ?? null : null);
}
