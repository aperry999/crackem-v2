import { useEffect, useState } from 'react';
import { View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Card, Eyebrow, Screen, Title } from '@/components/ui';
import { breweriesSupported, cityProgress, myCity } from '@/lib/api';
import { useLocation } from '@/lib/use-location';
import { useSession } from '@/lib/use-session';
import { useTheme } from '@/hooks/use-theme';

// The city guide you're in (Orlando, Charlotte), from your location. Outside them there's
// no city list to work through, so the tab says so and shows breweries supported instead.
export default function City() {
  const { session } = useSession();
  const { coords } = useLocation();
  const theme = useTheme();
  const [city, setCity] = useState<{ id: string; name: string } | null | undefined>(undefined);
  const [p, setP] = useState<{ visited: number; total: number } | null>(null);
  const [supported, setSupported] = useState<number | null>(null);
  useEffect(() => {
    if (coords) myCity(coords.lat, coords.lon).then(setCity).catch(() => setCity({ id: 'orlando', name: 'Orlando' }));
  }, [coords]);
  useEffect(() => {
    if (session && city) cityProgress(city.id).then(setP).catch(() => {});
    if (session && city === null) breweriesSupported().then(setSupported).catch(() => {});
  }, [session, city]);
  const MARKET = city ?? { id: '', name: city === null ? 'Your area' : '' };

  return (
    <Screen>
      <View style={{ gap: 4 }}>
        <Eyebrow>MY CITY</Eyebrow>
        <Title>{MARKET.name}</Title>
      </View>
      {city === null && (
        <ThemedText themeColor="textSecondary">
          Crackem’s city guides, with tonight’s events and a list to work through, cover Orlando and Charlotte so far.
          Every brewery you check into here still counts toward your breweries supported.
        </ThemedText>
      )}
      {city === null && session && supported !== null && (
        <Card style={{ flexDirection: 'column', alignItems: 'flex-start' }}>
          <ThemedText style={{ fontSize: 28, lineHeight: 34, fontWeight: 800 }}>{supported}</ThemedText>
          <ThemedText>{supported === 1 ? 'brewery supported' : 'breweries supported'}</ThemedText>
        </Card>
      )}
      {!session && <ThemedText themeColor="textSecondary">Sign in on the You tab to track the breweries you’ve visited.</ThemedText>}
      {city && p && (
        <Card style={{ flexDirection: 'column' }}>
          <ThemedText style={{ fontSize: 28, lineHeight: 34, fontWeight: 800 }}>
            {p.visited} <ThemedText themeColor="textSecondary">of {p.total}</ThemedText>
          </ThemedText>
          <ThemedText>{MARKET.name} breweries visited</ThemedText>
          <View style={{ height: 10, borderRadius: 5, backgroundColor: theme.backgroundSelected, overflow: 'hidden' }}>
            <View style={{ width: `${p.total ? (p.visited / p.total) * 100 : 0}%`, height: '100%', backgroundColor: theme.amber }} />
          </View>
        </Card>
      )}
    </Screen>
  );
}
