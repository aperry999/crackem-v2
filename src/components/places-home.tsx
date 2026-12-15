import { useCallback, useEffect, useState } from 'react';
import { router, useFocusEffect } from 'expo-router';
import { ActivityIndicator, Pressable, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Card, TierBadge, VenueLogo } from '@/components/ui';
import { eventReadStatus, flagOn, homePlaces, incentiveStatus, requestEventReads, type HomePlace, type Incentive } from '@/lib/api';
import { IncentivePill } from '@/components/incentive';
import { clock, isOnNow, miles } from '@/lib/format';
import { drinkBadges, foodSummary, groupLabels } from '@/lib/group-fit';
import type { Coords } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

/** Location-based home (everyone's default): breweries near you, closest first, open or not. */
export function PlacesHome({ coords, reload }: { coords: Coords; reload: number }) {
  const theme = useTheme();
  const [places, setPlaces] = useState<HomePlace[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [foodOnly, setFoodOnly] = useState(false);
  const [incentives, setIncentives] = useState<Map<string, Incentive>>(new Map());

  useEffect(() => {
    // No kids/dog filter: "Usually with" was removed from the You tab (Aubrey, Dec 5), so old saved
    // choices must not keep hiding places. Cards still show kids/dogs labels.
    homePlaces(coords.lat, coords.lon, { kids: false, dog: false })
      .then((p) => {
        setPlaces(p);
        setError(null);
        incentiveStatus(p.map((x) => x.venue_id)).then(setIncentives).catch(() => {});
      })
      .catch((e) => setError(e instanceof Error ? e.message : String(e)));
  }, [coords, reload]);

  // On-demand events (flag on_demand_events): once the list is on screen, ask for reads of the
  // nearest breweries with no recent read, mark those cards "Checking for events", and poll
  // until each read finishes (up to 3 minutes), reloading the list when one finds events.
  const [reading, setReading] = useState<Set<string>>(new Set());
  const [found, setFound] = useState<Map<string, number>>(new Map());
  const listed = places !== null;
  useEffect(() => {
    if (!listed) return;
    let stop = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    (async () => {
      try {
        if (!(await flagOn('on_demand_events'))) return;
        const ids = await requestEventReads(coords.lat, coords.lon);
        if (stop || ids.length === 0) return;
        let left = new Set(ids);
        setReading(new Set(left));
        let tries = 0;
        const poll = async () => {
          if (stop) return;
          tries += 1;
          try {
            const st = await eventReadStatus([...left]);
            const done = st.filter((x) => x.done);
            if (done.length) {
              setFound((m) => { const n = new Map(m); done.forEach((x) => n.set(x.venue_id, x.found ?? 0)); return n; });
              done.forEach((x) => left.delete(x.venue_id));
              left = new Set(left);
              setReading(new Set(left));
              if (done.some((x) => (x.found ?? 0) > 0)) {
                homePlaces(coords.lat, coords.lon, { kids: false, dog: false }).then((p) => { if (!stop) setPlaces(p); }).catch(() => {});
              }
            }
          } catch { /* try again next tick */ }
          if (left.size && tries < 36) timer = setTimeout(poll, 5000);
          else setReading(new Set());
        };
        timer = setTimeout(poll, 4000);
      } catch { /* the list already shows; reads are extra */ }
    })();
    return () => { stop = true; if (timer) clearTimeout(timer); };
  }, [listed, coords, reload]);

  // Back from redeeming: the card turns red without a full reload.
  useFocusEffect(useCallback(() => {
    if (places?.length) incentiveStatus(places.map((x) => x.venue_id)).then(setIncentives).catch(() => {});
  }, [places]));

  if (error) return <ThemedText themeColor="warn">{error}</ThemedText>;
  if (!places) return <ActivityIndicator color={theme.amber} />;
  if (places.length === 0) {
    return (
      <View style={{ gap: 10 }}>
        <ThemedText themeColor="textSecondary">No breweries near you yet.</ThemedText>
        <AddBreweryLink />
      </View>
    );
  }

  const now = new Date();
  const rows = places.map((p) => ({ p, food: foodSummary(p.group_fit, foodOf(p), now) }));
  const shown = foodOnly ? rows.filter((r) => r.food.has) : rows;
  return (
    <View style={{ gap: 10 }}>
      <View style={{ flexDirection: 'row' }}>
        <Pressable
          accessibilityRole="switch"
          accessibilityState={{ checked: foodOnly }}
          onPress={() => setFoodOnly(!foodOnly)}
          style={{
            minHeight: 36, paddingHorizontal: 14, borderRadius: 18, justifyContent: 'center',
            backgroundColor: foodOnly ? theme.amber : theme.backgroundSelected,
          }}>
          <ThemedText type="smallBold">Food today</ThemedText>
        </Pressable>
      </View>
      {shown.length === 0 && <ThemedText themeColor="textSecondary">No food posted nearby yet today.</ThemedText>}
      {shown.map(({ p, food }, i) => (
        <PlaceCard key={p.venue_id} p={p} food={food} now={now} alt={i % 2 === 1} inc={incentives.get(p.venue_id)}
          reading={reading.has(p.venue_id)} found={found.get(p.venue_id)} />
      ))}
      <AddBreweryLink />
    </View>
  );
}

const foodOf = (p: HomePlace) =>
  p.food_title ? { title: p.food_title, starts_at: p.food_starts_at, ends_at: p.food_ends_at } : null;

function PlaceCard({ p, food, now, alt, inc, reading, found }: {
  p: HomePlace; food: ReturnType<typeof foodSummary>; now: Date; alt: boolean; inc?: Incentive; reading?: boolean; found?: number;
}) {
  const drinks = drinkBadges(p.group_fit);
  const labels = groupLabels(p.group_fit, now);
  const closingSoon = p.closes_at && new Date(p.closes_at).getTime() - now.getTime() < 45 * 60e3;
  const hours = p.open_now ? `Open till ${clock(p.closes_at)}`
    : p.open_now === false ? (p.opens_at ? `Closed · opens ${clock(p.opens_at)}` : 'Closed')
    : 'Hours unconfirmed';
  const visited = checkedInLabel(p.last_checkin, now);
  const eventOn = p.event_starts_at ? isOnNow({ starts_at: p.event_starts_at, ends_at: null }, now) || p.event_on_now : false;

  return (
    <Card href={`/venue/${p.venue_id}`} alt={alt} style={{ flexDirection: 'column', gap: 6 }}>
      <View style={{ flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', gap: 12 }}>
        <VenueLogo id={p.venue_id} name={p.name} />
        <View style={{ flex: 1, gap: 2 }}>
          <ThemedText style={{ fontWeight: 700 }}>{p.name}</ThemedText>
          {visited && <ThemedText type="small" themeColor="open" style={{ fontWeight: 600 }}>✓ {visited}</ThemedText>}
        </View>
        <ThemedText type="small" themeColor="textSecondary">{miles(p.miles)}</ThemedText>
      </View>
      <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8, flexWrap: 'wrap' }}>
        <OpenDot open={p.open_now} />
        <ThemedText type="small" themeColor={p.open_now ? (closingSoon ? 'warn' : 'open') : p.open_now === false ? 'closed' : 'textSecondary'}>
          {p.open_now && closingSoon ? `Closes ${clock(p.closes_at)}` : hours}
        </ThemedText>
        <TierBadge tier={p.tier} />
      </View>
      <ThemedText type="small" themeColor={food.has ? 'text' : 'textSecondary'} style={food.has ? { fontWeight: 600 } : undefined}>
        {food.text}
      </ThemedText>
      {inc && <IncentivePill inc={inc} />}
      {p.event_title && (
        <ThemedText type="small" themeColor="amberInk">
          {eventOn ? 'On now: ' : p.event_starts_at ? `${clock(p.event_starts_at)}: ` : 'Today: '}{p.event_title}
        </ThemedText>
      )}
      {!p.event_title && reading && (
        <ThemedText type="small" themeColor="textSecondary">Checking for events…</ThemedText>
      )}
      {!p.event_title && !reading && found !== undefined && (
        <ThemedText type="small" themeColor={found > 0 ? 'amberInk' : 'textSecondary'}>
          {found > 0 ? `${found} upcoming ${found === 1 ? 'event' : 'events'} found` : 'No events found online'}
        </ThemedText>
      )}
      {drinks.length > 0 && <ThemedText type="small" themeColor="textSecondary">{drinks.join(' · ')}</ThemedText>}
      {(labels.length > 0 || p.fits === null) && (
        <ThemedText type="small" themeColor="textSecondary">
          {[...labels, p.fits === null ? 'Kids/dogs unconfirmed' : null].filter(Boolean).join(' · ')}
        </ThemedText>
      )}
    </Card>
  );
}

/** Green = open, red = closed, grey = hours unknown. */
export function OpenDot({ open }: { open: boolean | null | undefined }) {
  const theme = useTheme();
  const color = open ? theme.open : open === false ? theme.closed : theme.line;
  return <View accessible={false} style={{ width: 10, height: 10, borderRadius: 5, backgroundColor: color }} />;
}

/** "Checked in today" / "Checked in Nov 28", or null if never. */
export function checkedInLabel(at: string | null | undefined, now = new Date()) {
  if (!at) return null;
  const d = new Date(at);
  if (d.toDateString() === now.toDateString()) return 'Checked in today';
  return `Checked in ${d.toLocaleDateString('en-US', { month: 'short', day: 'numeric' })}`;
}

/** "Missing a brewery?" at the foot of the list. */
export function AddBreweryLink() {
  return (
    <Pressable accessibilityRole="button" onPress={() => router.push('/add-venue')}
      style={({ pressed }) => ({ minHeight: 48, justifyContent: 'center', alignItems: 'center', opacity: pressed ? 0.6 : 1 })}>
      <ThemedText type="smallBold" themeColor="amberInk">Missing a brewery? Add it ›</ThemedText>
    </Pressable>
  );
}
