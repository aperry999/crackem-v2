// Liebation promo images for one brewery (Aubrey, Dec 15): the TV shows them full screen in the
// lobby and breaks. Staff upload, preview, reorder, date, switch on/off and delete them here.
// Files go to the public dc-promos bucket as <venue>/<uuid>.<ext>, shrunk to 1920 px on the long side.
import { requireOptionalNativeModule } from 'expo';
import { Image } from 'expo-image';
import { useCallback, useEffect, useState } from 'react';
import { Alert, Pressable, Switch, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { searchVenues, type SearchHit } from '@/lib/api';
import { dcPromoAdd, dcPromoDelete, dcPromoReorder, dcPromosList, dcPromoUpdate, promoUrl, type DcPromo } from '@/lib/dontcrack';
import { supabase } from '@/lib/supabase';
import { useTheme } from '@/hooks/use-theme';

const canPick = !!requireOptionalNativeModule('ExponentImagePicker') && !!requireOptionalNativeModule('ExpoImageManipulator');
const MAX_BYTES = 5 * 1024 * 1024;
const DATE = /^\d{4}-\d{2}-\d{2}$/;

async function pickAndUpload(venue: string): Promise<{ path: string; width: number; height: number } | string | null> {
  const Picker = await import('expo-image-picker');
  const Manip = await import('expo-image-manipulator');
  const r = await Picker.launchImageLibraryAsync({ mediaTypes: ['images'], quality: 1, exif: false });
  if (r.canceled || !r.assets?.[0]) return null;
  const a = r.assets[0];
  const mime = (a.mimeType ?? '').toLowerCase();
  const ext = mime.includes('png') ? 'png' : mime.includes('webp') ? 'webp' : 'jpg';
  const fmt = ext === 'png' ? Manip.SaveFormat.PNG : ext === 'webp' ? Manip.SaveFormat.WEBP : Manip.SaveFormat.JPEG;
  const scale = Math.min(1, 1920 / Math.max(a.width, a.height));
  const out = await Manip.manipulateAsync(a.uri, scale < 1 ? [{ resize: { width: Math.round(a.width * scale), height: Math.round(a.height * scale) } }] : [],
    { compress: 0.85, format: fmt });
  const body = await (await fetch(out.uri)).arrayBuffer();
  if (body.byteLength > MAX_BYTES) return 'That image is over 5 MB even after shrinking it. Try a smaller one.';
  const path = `${venue}/${Math.random().toString(36).slice(2)}${Date.now().toString(36)}.${ext}`;
  const { error } = await supabase.storage.from('dc-promos')
    .upload(path, body, { contentType: ext === 'jpg' ? 'image/jpeg' : `image/${ext}` });
  if (error) return 'The upload failed. Check your connection and try again.';
  return { path, width: out.width, height: out.height };
}

function Row({ p, first, last, onMove, onChange, onDelete }: {
  p: DcPromo; first: boolean; last: boolean; onMove: (d: -1 | 1) => void; onChange: () => void; onDelete: () => void;
}) {
  const theme = useTheme();
  const [starts, setStarts] = useState(p.starts_on ?? '');
  const [ends, setEnds] = useState(p.ends_on ?? '');
  const input = { flex: 1, borderWidth: 1, borderColor: theme.line, borderRadius: 10, padding: 10, fontSize: 15, color: theme.text, backgroundColor: theme.background };
  async function save(active: boolean, s = starts, e = ends) {
    if ((s && !DATE.test(s)) || (e && !DATE.test(e))) { Alert.alert('Dates', 'Use the form 2027-01-14, or leave it blank.'); return; }
    const r = await dcPromoUpdate(p.id, active, s || null, e || null).catch((x) => ({ ok: false, reason: String(x) }));
    if (!r.ok) Alert.alert('Not saved', r.reason === 'max' ? 'This brewery already has the most promos switched on. Switch one off first.'
      : r.reason === 'dates' ? 'The end date is before the start date.' : String(r.reason));
    onChange();
  }
  const ratio = p.width && p.height ? p.width / p.height : 1.5;
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8, opacity: p.active ? 1 : 0.6 }}>
      <Image source={{ uri: promoUrl(p.path) }} contentFit="contain" accessibilityLabel="Promo image"
        style={{ width: '100%', aspectRatio: Math.max(0.8, ratio), borderRadius: 8, backgroundColor: '#000' }} />
      <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', minHeight: 44 }}>
        <ThemedText nativeID={`on-${p.id}`}>Show on the TV</ThemedText>
        <Switch accessibilityLabelledBy={`on-${p.id}`} value={p.active} onValueChange={(v) => save(v)} trackColor={{ true: theme.amber }} />
      </View>
      <ThemedText type="smallBold">Dates (optional, the brewery’s local date)</ThemedText>
      <View style={{ flexDirection: 'row', gap: 8 }}>
        <TextInput accessibilityLabel="Start date" style={input} value={starts} onChangeText={setStarts} placeholder="From" placeholderTextColor={theme.textSecondary} />
        <TextInput accessibilityLabel="End date" style={input} value={ends} onChangeText={setEnds} placeholder="Until" placeholderTextColor={theme.textSecondary} />
      </View>
      {(starts !== (p.starts_on ?? '') || ends !== (p.ends_on ?? '')) ? <Button label="Save dates" onPress={() => save(p.active)} /> : null}
      <View style={{ flexDirection: 'row', gap: 8, flexWrap: 'wrap' }}>
        <Button kind="quiet" label="↑ Earlier" disabled={first} onPress={() => onMove(-1)} />
        <Button kind="quiet" label="↓ Later" disabled={last} onPress={() => onMove(1)} />
        <Button kind="quiet" label="Delete" onPress={() => Alert.alert('Delete this promo?', 'The image file is deleted too.', [
          { text: 'Cancel', style: 'cancel' }, { text: 'Delete', style: 'destructive', onPress: onDelete }])} />
      </View>
    </Card>
  );
}

export default function DcPromos() {
  const theme = useTheme();
  const [venue, setVenue] = useState<SearchHit | null>(null);
  const [q, setQ] = useState('');
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [d, setD] = useState<Awaited<ReturnType<typeof dcPromosList>> | null>(null);
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    if (q.trim().length < 2) return;
    const t = setTimeout(() => { searchVenues(q.trim()).then((h) => setHits(h.slice(0, 8))).catch(() => {}); }, 250);
    return () => clearTimeout(t);
  }, [q]);
  const load = useCallback(() => { if (venue) dcPromosList(venue.venue_id).then(setD).catch(() => setD(null)); }, [venue]);
  useEffect(load, [load]);
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 16, color: theme.text, backgroundColor: theme.background };
  async function add() {
    if (!venue) return;
    setBusy(true);
    try {
      const r = await pickAndUpload(venue.venue_id);
      if (typeof r === 'string') Alert.alert('Not added', r);
      else if (r) {
        const s = await dcPromoAdd(venue.venue_id, r.path, r.width, r.height);
        if (!s.ok) Alert.alert('Not added', 'The upload didn’t arrive. Try again.');
        else if (!s.active) Alert.alert('Added, switched off', `The TV shows at most ${d?.max ?? 5} promos for a brewery. Switch another off to show this one.`);
      }
    } catch (e) { Alert.alert('Not added', e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); load(); }
  }
  async function move(i: number, dir: -1 | 1) {
    if (!d || !venue) return;
    const ids = d.promos.map((p) => p.id);
    [ids[i], ids[i + dir]] = [ids[i + dir], ids[i]];
    await dcPromoReorder(venue.venue_id, ids).catch(() => {});
    load();
  }
  const on = d?.promos.filter((p) => p.active).length ?? 0;
  return (
    <Screen tabs={false}>
      <Eyebrow>Liebation</Eyebrow>
      <Title>Promo images</Title>
      <ThemedText style={{ color: theme.textSecondary }}>
        The TV shows these full screen during the lobby and breaks, one at a time, in this order. Each brewery can have {d?.max ?? 5} switched on.
      </ThemedText>
      {!venue ? (
        <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
          <ThemedText type="smallBold" nativeID="lbl-pv">Brewery</ThemedText>
          <TextInput accessibilityLabelledBy="lbl-pv" style={input} value={q} onChangeText={setQ} placeholder="Search by name" placeholderTextColor={theme.textSecondary} />
          {(q.trim().length >= 2 ? hits : []).map((h) => (
            <Pressable key={h.venue_id} accessibilityRole="button" onPress={() => { setVenue(h); setQ(''); }} style={{ minHeight: 40, justifyContent: 'center' }}>
              <ThemedText>{h.name}{h.town ? `, ${h.town}` : ''}</ThemedText>
            </Pressable>
          ))}
        </Card>
      ) : (
        <>
          <Pressable accessibilityRole="button" accessibilityLabel={`Change brewery, now ${venue.name}`} onPress={() => { setVenue(null); setD(null); }} style={{ minHeight: 40, justifyContent: 'center' }}>
            <ThemedText style={{ fontWeight: 800 }}>{venue.name}{venue.town ? `, ${venue.town}` : ''}  · change</ThemedText>
          </Pressable>
          <ThemedText>{on} of {d?.max ?? 5} switched on.</ThemedText>
          {canPick
            ? <Button label={busy ? 'Uploading…' : 'Add an image'} disabled={busy} onPress={add} />
            : <ThemedText style={{ color: theme.textSecondary }}>Adding images needs the newest test build of the app (the one with the selfie camera).</ThemedText>}
          {d?.promos.map((p, i) => (
            <Row key={`${p.id}-${p.starts_on}-${p.ends_on}`} p={p} first={i === 0} last={i === d.promos.length - 1}
              onMove={(dir) => move(i, dir)} onChange={load}
              onDelete={async () => { await dcPromoDelete(p.id).catch((e) => Alert.alert('Not deleted', String(e))); load(); }} />
          ))}
          {d && !d.promos.length ? <ThemedText style={{ color: theme.textSecondary }}>No promo images yet. Lobby and breaks look as they do now.</ThemedText> : null}
        </>
      )}
    </Screen>
  );
}
