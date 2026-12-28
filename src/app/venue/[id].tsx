import { router, useFocusEffect, useLocalSearchParams } from 'expo-router';
import { useCallback, useEffect, useState } from 'react';
import { ActivityIndicator, Alert, Linking, Platform, Pressable, RefreshControl, View } from 'react-native';
import * as WebBrowser from 'expo-web-browser';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, TierBadge, Title, VenueLogo } from '@/components/ui';
import { ASKABLE, checkIn, incentiveStatus, isAdmin, spinStatus, type SpinStatus, crackitStatus, type CrackitStatus, triviaHere, triviaStatus, type TriviaStatus, type Incentive, venueProgress, getVenue, myCheckins, venueEvents, venueStatus, requestVenueRead, eventReadStatus, type Venue, type VenueEvent } from '@/lib/api';
import { checkedInLabel, OpenDot } from '@/components/places-home';
import { clock, weekHours } from '@/lib/format';
import { drinkBadges, foodSummary, groupLabels, seatingBadges, type FoodTonight } from '@/lib/group-fit';
import { currentFix, quickFix } from '@/lib/use-location';
import { CHECKIN_FAIL, offerPinReport } from '@/lib/checkin';
import { IncentiveButton } from '@/components/incentive';
import { TriviaCard } from '@/components/trivia-card';
import { CrackitCard } from '@/components/crackit-card';
import { DontCrackCard } from '@/components/dontcrack-card';
import { dcVenueNights, type DcVenueNight } from '@/lib/dontcrack';
import { remindAt } from '@/lib/reminders';
import { useSession } from '@/lib/use-session';
import { useTheme } from '@/hooks/use-theme';

const TIER_LINE = {
  listed: 'Events come from their public posts, checked every night.',
  connected: 'Events come from their website and Instagram, checked every night.',
  verified: 'Run by the brewery. Updates come straight from the taproom.',
} as const;

const HOURS_LINE = {
  website: 'Hours from their website',
  instagram: 'Hours from their Instagram bio',
  brewery: 'Hours set by the brewery',
  crackem: 'Hours confirmed by Crackem',
} as const;

function localDate(d = new Date()) {
  return new Date(d.getTime() - d.getTimezoneOffset() * 60e3).toISOString().slice(0, 10);
}

export default function VenueScreen() {
  const { id } = useLocalSearchParams<{ id: string }>();
  const { session } = useSession();
  const [venue, setVenue] = useState<Venue | null>(null);
  const [events, setEvents] = useState<VenueEvent[]>([]);
  const [progress, setProgress] = useState<{ visited: number; total: number; scope: 'city' | 'nearby' } | null>(null);
  const [busy, setBusy] = useState(false);
  const [status, setStatus] = useState<{ open_now: boolean | null; closes_at: string | null } | null>(null);

  const [loadError, setLoadError] = useState<string | null>(null);
  const [mine, setMine] = useState<string[]>([]);
  const [admin, setAdmin] = useState(false);
  const [incentive, setIncentive] = useState<Incentive | null>(null);
  const [spin, setSpin] = useState<SpinStatus | null>(null);
  const [trivia, setTrivia] = useState<TriviaStatus | null>(null);
  const [here, setHere] = useState<boolean | null>(null);
  const [crackit, setCrackit] = useState<CrackitStatus | null>(null);
  const [dcNights, setDcNights] = useState<DcVenueNight[]>([]);
  const [pull, setPull] = useState(0);   // pull to refresh: reload and read location fresh
  const [reading, setReading] = useState(false);   // this brewery's events are being read right now
  // On focus, so the page shows staff edits after Edit listing.
  useFocusEffect(useCallback(() => {
    setLoadError(null);
    getVenue(id).then((v) => {
      setVenue(v);
      if (session) venueProgress(v.id).then(setProgress).catch(() => {});
    }).catch((e) => setLoadError(e instanceof Error ? e.message : String(e)));
    venueEvents(id, localDate()).then(setEvents).catch(() => {});
    venueStatus(id).then(setStatus).catch(() => {});
    if (session) myCheckins(id).then(setMine).catch(() => {});
    if (session) isAdmin().then(setAdmin);
    incentiveStatus([id]).then((m) => setIncentive(m.get(id) ?? null)).catch(() => {});
    spinStatus(id).then(setSpin).catch(() => setSpin(null));
    crackitStatus(id).then(setCrackit).catch(() => setCrackit(null));
    dcVenueNights(id).then(setDcNights).catch(() => setDcNights([]));
    triviaStatus(id).then((t) => {
      setTrivia(t);
      // Only matters when Play could show: checked in here and rounds left today.
      if (t && t.checked_in && !t.played_today) {
        quickFix(pull > 0).then((at) => (at ? triviaHere(id, at) : null)).then(setHere).catch(() => setHere(null));
      }
    }).catch(() => setTrivia(null));
  }, [id, session, pull]));

  // Opening the page reads this brewery's posts for events if they're stale (on-demand markets,
  // behind the on_demand_events switch); the list refreshes when the read finishes.
  const signedIn = !!session;
  useEffect(() => {
    if (!signedIn) return;
    let stop = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    requestVenueRead(id).then((on) => {
      if (stop || !on) return;
      setReading(true);
      let tries = 0;
      const poll = async () => {
        if (stop) return;
        tries += 1;
        try {
          const [st] = await eventReadStatus([id]);
          if (st?.done) {
            const [ev, v] = await Promise.all([venueEvents(id, localDate()), getVenue(id)]);
            if (!stop) { setEvents(ev); setVenue(v); setReading(false); }
            return;
          }
        } catch { /* try again next tick */ }
        if (tries < 45) timer = setTimeout(poll, 4000);
        else if (!stop) setReading(false);
      };
      timer = setTimeout(poll, 3000);
    }).catch(() => {});
    return () => { stop = true; if (timer) clearTimeout(timer); };
  }, [id, signedIn]);

  async function onCheckIn() {
    if (!session) {
      router.push('/you');
      return;
    }
    setBusy(true);
    try {
      const fix = await currentFix();
      const r = await checkIn(id, fix);
      if (!r.ok) {
        if (r.reason === 'too_far' && offerPinReport(id, venue?.name ?? r.venue_name, r.distance_m, fix)) return;
        const [title, body] = CHECKIN_FAIL[r.reason as keyof typeof CHECKIN_FAIL] ?? CHECKIN_FAIL.too_far;
        Alert.alert(title, body);
        return;
      }
      if (r.pending) {
        await remindAt(new Date(r.ready_at), r.checkin_id, venue?.name ?? '', id);
        router.push({ pathname: '/checking-in', params: { checkin: String(r.checkin_id), venue: venue?.name ?? '', venueId: id, ready: r.ready_at } });
        return;
      }
      const ask = ASKABLE.find(([k]) => (venue?.group_fit[k]?.value ?? 'unknown') === 'unknown');
      router.push({
        pathname: '/checked-in',
        params: {
          venue: venue?.name ?? '', venueId: id, checkin: r.checkin_id, visited: r.visited, total: r.total,
          first: r.first_visit ? '1' : '', grant: r.reward_grant_id ?? '', ask: ask?.[0] ?? '',
        },
      });
    } catch (e) {
      Alert.alert('Check-in failed', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  if (!venue) {
    return (
      <Screen tabs={false}>
        <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
          <ThemedText themeColor="amberInk">‹ Back</ThemedText>
        </Pressable>
        {loadError ? (
          <ThemedText themeColor="warn">Couldn’t load this brewery: {loadError}</ThemedText>
        ) : (
          <ThemedText themeColor="textSecondary">Loading…</ThemedText>
        )}
      </Screen>
    );
  }
  const today = localDate();
  // One check-in per brewery every 4 hours (server rule), so the button rests until then.
  const checkedInRecently = mine.length > 0 && Date.now() - new Date(mine[0]).getTime() < 4 * 3600e3;
  const tonight = events.filter((e) => e.event_date === today);
  const week = events.filter((e) => e.event_date !== today);

  return (
    <Screen tabs={false} refreshControl={<RefreshControl refreshing={false} onRefresh={() => setPull((n) => n + 1)} />}>
      <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
        <ThemedText themeColor="amberInk">‹ Back</ThemedText>
      </Pressable>
      <View style={{ gap: 6 }}>
        <VenueLogo id={venue.id} name={venue.name} size={72} />
        {venue.town && <Eyebrow>{venue.town.toUpperCase()}</Eyebrow>}
        <Title>{venue.name}</Title>
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8 }}>
          <OpenDot open={status?.open_now} />
          <ThemedText type="small" themeColor={status?.open_now ? 'open' : status?.open_now === false ? 'closed' : 'textSecondary'} style={{ flex: 1 }}>
            {status?.open_now === true ? `Open till ${clock(status.closes_at)} · ` : status?.open_now === false ? 'Closed now · ' : ''}
            {venue.hours_source ? HOURS_LINE[venue.hours_source] : 'Hours not published'}
          </ThemedText>
        </View>
        {mine.length > 0 && (
          <ThemedText type="small" themeColor="open" style={{ fontWeight: 600 }}>
            ✓ {checkedInLabel(mine[0])}{mine.length > 1 ? ` · ${mine.length} visits` : ''}
          </ThemedText>
        )}
      </View>
      {incentive && <IncentiveButton inc={incentive} venueName={venue.name} signedIn={!!session} />}
      {spin && (
        <Button
          kind={spin.can_spin ? 'primary' : 'quiet'}
          label={spin.result
            ? (spin.result.is_prize ? `🎡 You won ${spin.result.label}` : '🎡 You spun today')
            : spin.is_day ? `🎡 ${spin.day_name} Spin Day: spin the wheel` : `🎡 Spin Day (${spin.days}): staff preview`}
          onPress={() => router.push({ pathname: '/spin', params: { venueId: id, venue: venue.name } })} />
      )}
      {dcNights.length > 0 && <DontCrackCard nights={dcNights} signedIn={!!session} />}
      {crackit && <CrackitCard c={crackit} venueId={id} venueName={venue.name} signedIn={!!session} here={here} />}
      {trivia && <TriviaCard t={trivia} venueId={id} venueName={venue.name} signedIn={!!session} here={here} />}
      {(venue.menu_url || venue.taps_url) && (
        <View style={{ flexDirection: 'row', gap: 10, flexWrap: 'wrap' }}>
          {venue.taps_url && <LinkChip label="What’s on tap" url={venue.taps_url} />}
          {venue.menu_url && <LinkChip label="Food menu" url={venue.menu_url} />}
        </View>
      )}
      <HoursAndAddress venue={venue} />
      {venue.tier === 'verified' && (
        <Card style={{ alignItems: 'flex-start' }}>
          <TierBadge tier={venue.tier} />
          <ThemedText type="small" style={{ flex: 1 }}>{TIER_LINE.verified}</ThemedText>
        </Card>
      )}

      <WhatsHere venue={venue} food={tonight.find((e) => e.category?.startsWith('food_truck') && (!e.ends_at || new Date(e.ends_at) > new Date())) ?? null} />

      <View style={{ gap: 8 }}>
        <Heading>Today</Heading>
        {reading && (
          <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8 }}>
            <ActivityIndicator size="small" />
            <ThemedText type="small" themeColor="textSecondary">Checking their latest posts for events…</ThemedText>
          </View>
        )}
        {tonight.length === 0 && !reading && (
          <ThemedText themeColor="textSecondary">
            {events.length === 0 && venue.events_read_at ? 'No events found online.' : 'Nothing posted for today.'}
          </ThemedText>
        )}
        {tonight.map((e) => <EventLine key={e.id} e={e} />)}
      </View>
      {week.length > 0 && (
        <View style={{ gap: 8 }}>
          <Heading>This week</Heading>
          {week.map((e) => <EventLine key={e.id} e={e} day />)}
        </View>
      )}
      {progress && progress.total > 0 && (
        <Card>
          <ThemedText type="small">You’ve been to {progress.visited} of {progress.total} breweries {progress.scope === 'nearby' ? 'within 25 miles' : 'in this city'}.</ThemedText>
        </Card>
      )}
      {checkedInRecently
        ? <Button label="Checked in ✓" onPress={() => {}} disabled />
        : <Button label={busy ? 'Checking in…' : 'I’m here: check in'} onPress={onCheckIn} disabled={busy} />}
      <Button kind="quiet" label="Suggest an update"
        onPress={() => router.push({ pathname: '/suggest/[id]', params: { id, name: venue.name, hasHours: venue.hours ? '1' : '' } })} />
      {admin && <Button kind="quiet" label="Edit listing" onPress={() => router.push({ pathname: '/edit/[id]', params: { id } })} />}
    </Screen>
  );
}

const dayFmt = new Intl.DateTimeFormat('en-US', { weekday: 'short', timeZone: 'UTC' });

function EventLine({ e, day }: { e: VenueEvent; day?: boolean }) {
  const when = [day ? dayFmt.format(new Date(e.event_date)) : '', e.starts_at ? clock(e.starts_at) : day ? '' : 'All night']
    .filter(Boolean).join(' ');
  return (
    <View style={{ flexDirection: 'row', gap: 12, paddingVertical: 8 }}>
      <ThemedText type="code" themeColor="amberInk" style={{ width: 72 }}>{when}</ThemedText>
      <ThemedText style={{ flex: 1 }}>{e.title}</ThemedText>
    </View>
  );
}

/** The decision points in the doc's order: food, non-beer drinks, NA, seating, kids and dogs. */
function WhatsHere({ venue, food }: { venue: Venue; food: FoodTonight }) {
  const gf = venue.group_fit ?? {};
  const rows: [string, string | null][] = [
    ['Food', (({ text, has }) => (has === null && text === 'Food unconfirmed' ? null : text))(foodSummary(gf, food))],
    ['Drinks', drinkBadges(gf).join(' · ') || null],
    ['Seating', seatingBadges(gf).join(' · ') || null],
    ['Kids and dogs', groupLabels(gf).join(' · ') || null],
  ];
  return (
    <View style={{ gap: 8 }}>
      <Heading>What’s here</Heading>
      {rows.map(([label, value]) => (
        <View key={label} style={{ flexDirection: 'row', gap: 12 }}>
          <ThemedText type="smallBold" style={{ width: 104 }}>{label}</ThemedText>
          <ThemedText type="small" themeColor={value ? 'text' : 'textSecondary'} style={{ flex: 1 }}>{value ?? 'Unconfirmed'}</ThemedText>
        </View>
      ))}
    </View>
  );
}

function LinkChip({ label, url }: { label: string; url: string }) {
  const theme = useTheme();
  return (
    <Pressable
      accessibilityRole="link"
      onPress={() => WebBrowser.openBrowserAsync(url).catch(() => {})}
      style={({ pressed }) => ({
        minHeight: 44, paddingHorizontal: 16, borderRadius: 22, justifyContent: 'center',
        backgroundColor: theme.backgroundSelected, opacity: pressed ? 0.7 : 1,
      })}>
      <ThemedText type="smallBold" themeColor="amberInk">{label} ›</ThemedText>
    </Pressable>
  );
}

const TODAY_KEY = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'];

/** Directions in the phone's maps app: Apple Maps on iOS, Google Maps elsewhere. */
function openDirections(venue: Venue) {
  const dest = [venue.name, venue.address].filter(Boolean).join(', ');
  const q = encodeURIComponent(dest);
  const url = Platform.OS === 'ios'
    ? `https://maps.apple.com/?daddr=${q}&dirflg=d`
    : `https://www.google.com/maps/dir/?api=1&destination=${q}&travelmode=driving`
      + (venue.google_place_id ? `&destination_place_id=${encodeURIComponent(venue.google_place_id)}` : '');
  Linking.openURL(url).catch(() => Alert.alert('Couldn’t open maps', dest));
}

function HoursAndAddress({ venue }: { venue: Venue }) {
  const week = weekHours(venue.hours);
  const today = TODAY_KEY[new Date().getDay()];
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 10 }}>
      {venue.address ? (
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 12 }}>
          <ThemedText style={{ flex: 1 }}>{venue.address}</ThemedText>
          <Button label="Directions" onPress={() => openDirections(venue)} />
        </View>
      ) : (
        <ThemedText themeColor="textSecondary">Address not confirmed yet.</ThemedText>
      )}
      <View style={{ gap: 2 }}>
        <ThemedText type="smallBold">Hours</ThemedText>
        {week ? week.map((d) => (
          <View key={d.key} style={{ flexDirection: 'row', gap: 12, minHeight: 24, alignItems: 'center' }}>
            <ThemedText type="small" style={{ width: 44, fontWeight: d.key === today ? 700 : 400 }}>{d.day}</ThemedText>
            <ThemedText type="small" themeColor={d.text === 'Closed' ? 'textSecondary' : 'text'}
              style={{ flex: 1, fontWeight: d.key === today ? 700 : 400 }}>{d.text}</ThemedText>
          </View>
        )) : <ThemedText type="small" themeColor="textSecondary">Not published. Check their website or Instagram.</ThemedText>}
        {week && <HoursNote venue={venue} />}
      </View>
    </Card>
  );
}

const shortDate = (iso: string) => new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric' });

/** What visitors told us about these hours, newest first. */
function HoursNote({ venue }: { venue: Venue }) {
  const ok = venue.hours_confirmed_at, bad = venue.hours_disputed_at;
  if (bad && (!ok || bad > ok)) {
    return <ThemedText type="small" themeColor="warn">A visitor says these hours may be off ({shortDate(bad)}). We’re checking.</ThemedText>;
  }
  if (ok) return <ThemedText type="small" themeColor="open">✓ Confirmed by a visitor {shortDate(ok)}</ThemedText>;
  return null;
}
