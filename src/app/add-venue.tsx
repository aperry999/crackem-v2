import { router } from 'expo-router';
import { useState } from 'react';
import { ActivityIndicator, Alert, Pressable, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { addVenue, findVenues, type FoundVenue } from '@/lib/api';
import { addressAt, geocodeAddress, searchPlaces, type OsmPlace } from '@/lib/osm';
import { currentFix, useLocation } from '@/lib/use-location';
import { useSession } from '@/lib/use-session';
import { useTheme } from '@/hooks/use-theme';

type Pick = { name: string; lat: number; lon: number; address: string | null; town: string | null; website: string | null; osm: string | null; here?: boolean };

/**
 * Add a brewery: first what Crackem already has, then places it knows of but doesn't list
 * (Overture beer bars and bottle shops, any distance), then the map (OpenStreetMap), then
 * "I'm here now". The person confirms the place; it's live at once so they can check in, and
 * the nightly run fills in its website, hours and logo.
 */
export default function AddVenueScreen() {
  const { session } = useSession();
  const { coords } = useLocation();
  const theme = useTheme();
  const [name, setName] = useState('');
  const [searching, setSearching] = useState(false);
  const [ours, setOurs] = useState<FoundVenue[] | null>(null);
  const [map, setMap] = useState<OsmPlace[] | null>(null);
  const [mapError, setMapError] = useState(false);
  const [pick, setPick] = useState<Pick | null>(null);
  const [busy, setBusy] = useState(false);
  const [addr, setAddr] = useState('');
  const [addrHits, setAddrHits] = useState<OsmPlace[] | null>(null);

  async function search() {
    const q = name.trim();
    if (q.length < 2) return;
    setSearching(true);
    setPick(null);
    setMapError(false);
    try {
      const [a, b] = await Promise.all([
        findVenues(q, coords).catch(() => [] as FoundVenue[]),
        coords ? searchPlaces(q, coords).catch(() => { setMapError(true); return [] as OsmPlace[]; }) : Promise.resolve([] as OsmPlace[]),
      ]);
      setOurs(a);
      setMap(b);
    } finally {
      setSearching(false);
    }
  }

  async function findAddress() {
    setBusy(true);
    try {
      setAddrHits(await geocodeAddress(addr.trim(), coords));
    } catch {
      setAddrHits([]);
    } finally {
      setBusy(false);
    }
  }

  /** One we have but keep off the list: adding it makes it visible. */
  function pickOurs(v: FoundVenue) {
    if (!v.hidden || v.lat == null || v.lon == null) {
      router.replace({ pathname: '/venue/[id]', params: { id: v.id } });
      return;
    }
    setPick({ name: v.name, lat: v.lat, lon: v.lon, address: v.address, town: v.town, website: null, osm: null });
  }

  async function imHere() {
    setBusy(true);
    try {
      const fix = await currentFix();
      const a = await addressAt(fix.lat, fix.lon);
      setPick({ name: name.trim(), lat: fix.lat, lon: fix.lon, address: a.address, town: a.town, website: null, osm: null, here: true });
    } catch {
      Alert.alert('Couldn’t find you', 'Turn on location for Crackem and try again.');
    } finally {
      setBusy(false);
    }
  }

  async function confirm() {
    if (!pick) return;
    setBusy(true);
    try {
      const r = await addVenue({ ...pick, name: pick.here ? pick.name : pick.name || name.trim() });
      if (!r.ok) {
        Alert.alert(r.reason === 'outside_area' ? 'Not in our area yet' : 'That’s a lot of breweries',
          r.reason === 'outside_area' ? 'Crackem covers the US for now.' : 'You’ve added three today. Try again tomorrow.');
        return;
      }
      if (r.existing && r.name !== pick.name) Alert.alert('Already on Crackem', `${r.name} is already here. Opening it now.`);
      router.replace({ pathname: '/venue/[id]', params: { id: r.venue_id } });
    } catch (e) {
      Alert.alert('Couldn’t add it', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  const back = (
    <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
      <ThemedText themeColor="amberInk">‹ Back</ThemedText>
    </Pressable>
  );
  if (!session) {
    return (
      <Screen tabs={false}>
        {back}
        <Title>Add a brewery</Title>
        <ThemedText>Sign in on the You tab to add a brewery.</ThemedText>
        <Button label="Go to sign in" onPress={() => router.push('/you')} />
      </Screen>
    );
  }

  const where = (v: FoundVenue) =>
    [v.address ?? v.town, v.miles != null ? `${v.miles < 100 ? v.miles.toFixed(1) : Math.round(v.miles)} mi` : null].filter(Boolean).join(' · ') || null;
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 14, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement };
  const row = (key: string, title: string, sub: string | null, onPress: () => void) => (
    <Pressable key={key} accessibilityRole="button" onPress={onPress}
      style={({ pressed }) => ({ minHeight: 56, paddingVertical: 10, paddingHorizontal: 14, borderRadius: 14, borderWidth: 1, borderColor: theme.line, opacity: pressed ? 0.7 : 1 })}>
      <ThemedText style={{ fontWeight: 700 }}>{title}</ThemedText>
      {sub ? <ThemedText type="small" themeColor="textSecondary">{sub}</ThemedText> : null}
    </Pressable>
  );

  if (pick) {
    return (
      <Screen tabs={false}>
        <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => setPick(null)} style={{ minHeight: 44, justifyContent: 'center' }}>
          <ThemedText themeColor="amberInk">‹ Back</ThemedText>
        </Pressable>
        <Eyebrow>ADD A BREWERY</Eyebrow>
        <Title>Is this the right place?</Title>
        <Card style={{ flexDirection: 'column', gap: 4 }}>
          <ThemedText style={{ fontWeight: 700, fontSize: 18 }}>{pick.name || name.trim()}</ThemedText>
          <ThemedText themeColor={pick.address ? 'text' : 'textSecondary'}>
            {pick.address ?? (pick.here ? 'Right where you’re standing' : 'Address not found')}
          </ThemedText>
          {pick.here && <ThemedText type="small" themeColor="textSecondary">We’ll pin it where you are now.</ThemedText>}
        </Card>
        <Button label={busy ? 'Adding…' : 'Yes, add it'} onPress={confirm} disabled={busy} />
        <Button kind="quiet" label="No, go back" onPress={() => setPick(null)} />
      </Screen>
    );
  }

  return (
    <Screen tabs={false}>
      {back}
      <View style={{ gap: 4 }}>
        <Eyebrow>ADD A BREWERY</Eyebrow>
        <Title>Missing a brewery?</Title>
        <ThemedText themeColor="textSecondary">Add it and you can check in right away. We’ll fill in the hours and details overnight.</ThemedText>
      </View>
      <View style={{ gap: 6 }}>
        <ThemedText nativeID="name-label" type="smallBold">Brewery name</ThemedText>
        <TextInput accessibilityLabelledBy="name-label" style={input} value={name} onChangeText={setName}
          autoCapitalize="words" returnKeyType="search" onSubmitEditing={search} maxLength={80} />
      </View>
      <Button label={searching ? 'Searching…' : 'Search'} onPress={search} disabled={searching || name.trim().length < 2} />
      {searching && <ActivityIndicator color={theme.amber} />}

      {ours && ours.some((v) => !v.hidden) && (
        <View style={{ gap: 8 }}>
          <Heading>Already on Crackem</Heading>
          {ours.filter((v) => !v.hidden).map((v) => row(v.id, v.name, where(v), () => pickOurs(v)))}
        </View>
      )}
      {ours && ours.some((v) => v.hidden) && (
        <View style={{ gap: 8 }}>
          <Heading>Is it one of these?</Heading>
          <ThemedText type="small" themeColor="textSecondary">Tap it, confirm, and it’s on Crackem.</ThemedText>
          {ours.filter((v) => v.hidden).map((v) => row(v.id, v.name, where(v), () => pickOurs(v)))}
        </View>
      )}
      {map && (
        <View style={{ gap: 8 }}>
          <Heading>On the map</Heading>
          {map.length === 0 && <ThemedText type="small" themeColor="textSecondary">{mapError ? 'Map search isn’t answering right now.' : 'No match nearby on the map.'}</ThemedText>}
          {map.map((p) => row(p.osm, p.name, p.address, () => setPick({ ...p })))}
          <ThemedText type="small" themeColor="textSecondary">Map search © OpenStreetMap contributors</ThemedText>
        </View>
      )}
      {ours && (
        <View style={{ gap: 8 }}>
          <Heading>Not there?</Heading>
          <ThemedText type="small" themeColor="textSecondary">If you’re at the brewery now, we’ll pin it where you are.</ThemedText>
          <Button kind="quiet" label={busy ? 'Finding you…' : 'I’m here now'} onPress={imHere} disabled={busy || name.trim().length < 2} />
          <ThemedText nativeID="addr-label" type="small" themeColor="textSecondary">Not there? Type its street address.</ThemedText>
          <TextInput accessibilityLabelledBy="addr-label" style={input} value={addr} onChangeText={setAddr}
            placeholder="790 W Minneola Ave, Clermont FL" placeholderTextColor={theme.textSecondary}
            returnKeyType="search" onSubmitEditing={findAddress} maxLength={160} />
          <Button kind="quiet" label="Find address" onPress={findAddress} disabled={busy || addr.trim().length < 6 || name.trim().length < 2} />
          {addrHits?.length === 0 && <ThemedText type="small" themeColor="textSecondary">Couldn’t find that address. Try adding the city.</ThemedText>}
          {addrHits?.map((p) => row(p.osm, p.address ?? p.name, null,
            () => setPick({ ...p, name: name.trim(), website: null })))}
        </View>
      )}
    </Screen>
  );
}
