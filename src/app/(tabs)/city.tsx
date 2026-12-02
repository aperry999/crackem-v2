import { useEffect, useState } from 'react';
import { Pressable, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Card, Eyebrow, Screen, Title, VenueLogo } from '@/components/ui';
import { breweriesSupported, cityProgress, myCity, myVisited, type VisitedVenue } from '@/lib/api';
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
  const [visited, setVisited] = useState<VisitedVenue[] | null>(null);
  const [open, setOpen] = useState(false);
  useEffect(() => {
    if (coords) myCity(coords.lat, coords.lon).then(setCity).catch(() => setCity({ id: 'orlando', name: 'Orlando' }));
  }, [coords]);
  useEffect(() => {
    if (session && city) cityProgress(city.id).then(setP).catch(() => {});
    if (session && city === null) breweriesSupported().then(setSupported).catch(() => {});
    setVisited(null);
    setOpen(false);
  }, [session, city]);

  // Tapping the count opens the list of breweries you've checked into.
  function toggle() {
    if (!open && !visited && city !== undefined) myVisited(city?.id ?? null).then(setVisited).catch(() => setVisited([]));
    setOpen((o) => !o);
  }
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
        <Pressable accessibilityRole="button" accessibilityState={{ expanded: open }} onPress={toggle} disabled={!supported}>
          <Card style={{ flexDirection: 'column', alignItems: 'flex-start' }}>
            <ThemedText style={{ fontSize: 28, lineHeight: 34, fontWeight: 800 }}>{supported}</ThemedText>
            <ThemedText>{supported === 1 ? 'brewery supported' : 'breweries supported'}</ThemedText>
            {supported > 0 && <ShowList open={open} />}
          </Card>
        </Pressable>
      )}
      {!session && <ThemedText themeColor="textSecondary">Sign in on the You tab to track the breweries you’ve visited.</ThemedText>}
      {city && p && (
        <Pressable accessibilityRole="button" accessibilityState={{ expanded: open }} onPress={toggle} disabled={!p.visited}>
        <Card style={{ flexDirection: 'column' }}>
          <ThemedText style={{ fontSize: 28, lineHeight: 34, fontWeight: 800 }}>
            {p.visited} <ThemedText themeColor="textSecondary">of {p.total}</ThemedText>
          </ThemedText>
          <ThemedText>{MARKET.name} breweries visited</ThemedText>
          <View style={{ height: 10, borderRadius: 5, backgroundColor: theme.backgroundSelected, overflow: 'hidden' }}>
            <View style={{ width: `${p.total ? (p.visited / p.total) * 100 : 0}%`, height: '100%', backgroundColor: theme.amber }} />
          </View>
          {p.visited > 0 && <ShowList open={open} />}
        </Card>
        </Pressable>
      )}
      {open && visited === null && <ThemedText themeColor="textSecondary">Loading…</ThemedText>}
      {open && visited?.map((v) => <VisitedRow key={v.venue_id} v={v} />)}
    </Screen>
  );
}

function ShowList({ open }: { open: boolean }) {
  return <ThemedText type="smallBold" themeColor="amberInk">{open ? 'Hide the list ▴' : 'See where you’ve been ▾'}</ThemedText>;
}

const dateFmt = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric' });
const dateYearFmt = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', year: 'numeric' });

/** "today", "yesterday", "Nov 28", or "Nov 28, 2025" for an earlier year. */
function lastVisit(at: string, now = new Date()) {
  const d = new Date(at);
  if (d.toDateString() === now.toDateString()) return 'today';
  if (d.toDateString() === new Date(now.getTime() - 864e5).toDateString()) return 'yesterday';
  return (d.getFullYear() === now.getFullYear() ? dateFmt : dateYearFmt).format(d);
}

function VisitedRow({ v }: { v: VisitedVenue }) {
  return (
    <Card href={`/venue/${v.venue_id}`} style={{ flexDirection: 'row', alignItems: 'center', gap: 12 }}>
      <VenueLogo id={v.venue_id} name={v.name} />
      <View style={{ flex: 1, gap: 2 }}>
        <ThemedText style={{ fontWeight: 700 }}>{v.name}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">
          Last visit {lastVisit(v.last_visit)}{v.visits > 1 ? ` · ${v.visits} visits` : ''}{v.town ? ` · ${v.town}` : ''}
        </ThemedText>
      </View>
    </Card>
  );
}
