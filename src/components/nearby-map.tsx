import { router } from 'expo-router';
import { useCallback, useEffect, useRef, useState } from 'react';
import { Platform, StyleSheet, View } from 'react-native';
import MapView, { Callout, Marker, type Region } from 'react-native-maps';

import { ThemedText } from '@/components/themed-text';
import { mapVenues, type MapVenue } from '@/lib/api';
import { clock } from '@/lib/format';
import type { Coords } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

/** Breweries on a map: green open, red closed, grey hours unknown. Tap a pin, then its name. */
export function NearbyMap({ coords }: { coords: Coords }) {
  const theme = useTheme();
  const [venues, setVenues] = useState<MapVenue[]>([]);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);

  const load = useCallback((r: Pick<Region, 'latitude' | 'longitude' | 'latitudeDelta' | 'longitudeDelta'>) => {
    // Radius that covers the visible area (half the diagonal, in miles), 2–100 miles.
    const h = r.latitudeDelta * 69, w = r.longitudeDelta * 69 * Math.cos((r.latitude * Math.PI) / 180);
    const radius = Math.min(100, Math.max(2, Math.sqrt(h * h + w * w) / 2));
    mapVenues(r.latitude, r.longitude, radius).then(setVenues).catch(() => {});
  }, []);

  const initial = { latitude: coords.lat, longitude: coords.lon, latitudeDelta: 0.25, longitudeDelta: 0.25 };
  useEffect(() => { load(initial); }, [coords.lat, coords.lon]); // eslint-disable-line react-hooks/exhaustive-deps

  const color = (v: MapVenue) => (v.open_now ? theme.open : v.open_now === false ? theme.closed : theme.textSecondary);

  return (
    <View style={[styles.wrap, { borderColor: theme.line }]}>
      <MapView
        style={StyleSheet.absoluteFill}
        initialRegion={initial}
        showsUserLocation
        showsMyLocationButton
        showsPointsOfInterests={false}
        onRegionChangeComplete={(r) => {
          if (timer.current) clearTimeout(timer.current);
          timer.current = setTimeout(() => load(r), 400);
        }}>
        {venues.map((v) => (
          <Marker key={v.venue_id} coordinate={{ latitude: v.lat, longitude: v.lon }} pinColor={color(v)}
            accessibilityLabel={`${v.name}, ${v.open_now ? 'open' : v.open_now === false ? 'closed' : 'hours unknown'}`}>
            <Callout onPress={() => router.push({ pathname: '/venue/[id]', params: { id: v.venue_id } })}>
              <View style={{ maxWidth: 220, gap: 2 }}>
                <ThemedText style={{ fontWeight: 700, color: '#1f1a14' }}>{v.name}</ThemedText>
                <ThemedText type="small" style={{ color: '#5b5247' }}>
                  {v.open_now ? `Open till ${clock(v.closes_at)}` : v.open_now === false ? 'Closed now' : 'Hours unconfirmed'}
                  {` · ${v.miles.toFixed(1)} mi`}
                </ThemedText>
                <ThemedText type="smallBold" style={{ color: '#9a5f0a' }}>See brewery ›</ThemedText>
              </View>
            </Callout>
          </Marker>
        ))}
      </MapView>
      <View pointerEvents="none" style={styles.legend} accessibilityLabel="Pin colors: green open now, red closed now, other hours unknown">
        {([['Open now', theme.open], ['Closed now', theme.closed], ['Hours unknown', UNKNOWN_DOT ?? theme.textSecondary]] as const).map(([label, c]) => (
          <View key={label} style={styles.legendRow}>
            <View style={[styles.dot, { backgroundColor: c }]} />
            <ThemedText type="small" style={{ color: '#1f1a14' }}>{label}</ThemedText>
          </View>
        ))}
      </View>
    </View>
  );
}

// Android map pins only take a hue, so the grey "hours unknown" pin shows there as orange.
// The legend dot matches what the pin really looks like.
const UNKNOWN_DOT = Platform.OS === 'android' ? '#ff9a1f' : null;

const styles = StyleSheet.create({
  wrap: { height: 520, borderRadius: 16, overflow: 'hidden', borderWidth: 1 },
  legend: { position: 'absolute', left: 10, top: 10, backgroundColor: 'rgba(255,255,255,0.92)', borderRadius: 10, paddingVertical: 6, paddingHorizontal: 10, gap: 3 },
  legendRow: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  dot: { width: 10, height: 10, borderRadius: 5 },
});
