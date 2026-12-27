import { useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Card, TierBadge, VenueLogo } from '@/components/ui';
import { searchVenues, type SearchHit } from '@/lib/api';
import { miles } from '@/lib/format';
import type { Coords } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

/** The search box on the home screen. While there's a search, its results replace the home list. */
export function BrewerySearch({ q, setQ }: { q: string; setQ: (q: string) => void }) {
  const theme = useTheme();
  return (
    <View style={{ flexDirection: 'row', alignItems: 'center', borderWidth: 1, borderColor: theme.line, borderRadius: 12,
      backgroundColor: theme.backgroundElement, paddingLeft: 14 }}>
      <TextInput
        accessibilityLabel="Search breweries by name or city"
        placeholder="Search breweries or a city"
        placeholderTextColor={theme.textSecondary}
        value={q}
        onChangeText={setQ}
        autoCorrect={false}
        autoCapitalize="none"
        returnKeyType="search"
        clearButtonMode="never"
        maxLength={60}
        style={{ flex: 1, paddingVertical: 12, fontSize: 17, color: theme.text }}
      />
      {q.length > 0 && (
        <Pressable accessibilityRole="button" accessibilityLabel="Clear search" onPress={() => setQ('')}
          hitSlop={8} style={{ paddingHorizontal: 14, paddingVertical: 10 }}>
          <ThemedText themeColor="textSecondary" style={{ fontSize: 18 }}>✕</ThemedText>
        </Pressable>
      )}
    </View>
  );
}

export function SearchResults({ q, coords }: { q: string; coords: Coords | null }) {
  const theme = useTheme();
  const [hits, setHits] = useState<SearchHit[] | null>(null);
  const [error, setError] = useState(false);

  useEffect(() => {
    setHits(null);
    setError(false);
    let live = true;
    const t = setTimeout(() => {
      searchVenues(q, coords)
        .then((h) => live && setHits(h))
        .catch(() => live && setError(true));
    }, 250);
    return () => { live = false; clearTimeout(t); };
  }, [q, coords]);

  if (error) return <ThemedText themeColor="warn">Couldn’t search right now. Try again.</ThemedText>;
  if (!hits) return <ActivityIndicator color={theme.amber} />;
  if (hits.length === 0) return <ThemedText themeColor="textSecondary">No breweries match “{q.trim()}”. Check the spelling, try a city like “Asheville NC”, or add a brewery from the bottom of Near me.</ThemedText>;
  return (
    <View style={{ gap: 10 }}>
      {hits.map((h, i) => (
        <Card key={h.venue_id} href={`/venue/${h.venue_id}`} alt={i % 2 === 1} style={{ alignItems: 'center' }}>
          <VenueLogo id={h.venue_id} name={h.name} />
          <View style={{ flex: 1, gap: 2 }}>
            <ThemedText style={{ fontWeight: 700 }}>{h.name}</ThemedText>
            {(h.town || h.state) && (
              <ThemedText type="small" themeColor="textSecondary">{[h.town, h.state].filter(Boolean).join(', ')}</ThemedText>
            )}
            <TierBadge tier={h.tier} />
          </View>
          {h.miles != null && <ThemedText type="small" themeColor="textSecondary">{miles(h.miles)}</ThemedText>}
        </Card>
      ))}
    </View>
  );
}
