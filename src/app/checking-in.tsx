import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useState } from 'react';
import { Alert, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title, VenueLogo } from '@/components/ui';
import { ASKABLE, confirmCheckIn, getVenue } from '@/lib/api';
import { clock } from '@/lib/format';
import { cancelReminder } from '@/lib/reminders';
import { currentFix } from '@/lib/use-location';
import { CHECKIN_FAIL, offerPinReport } from '@/lib/checkin';

/** The 15-minute timer: counts down, then confirms with a fresh location reading. */
export default function CheckingIn() {
  const p = useLocalSearchParams<{ checkin: string; venue: string; venueId: string; ready?: string }>();
  const checkin = Number(p.checkin);
  const [ready, setReady] = useState<Date | null>(p.ready ? new Date(p.ready) : null);
  const [now, setNow] = useState(new Date());
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    const t = setInterval(() => setNow(new Date()), 1000);
    return () => clearInterval(t);
  }, []);

  const left = ready ? Math.max(0, ready.getTime() - now.getTime()) : 0;
  const mins = Math.floor(left / 60e3), secs = Math.floor((left % 60e3) / 1000);

  async function confirm() {
    setBusy(true);
    try {
      const fix = await currentFix();
      const r = await confirmCheckIn(checkin, fix);
      if (!r.ok) {
        if (r.reason === 'not_yet' && r.ready_at) { setReady(new Date(r.ready_at)); return; }
        if (r.reason === 'too_far' && offerPinReport(p.venueId, p.venue || r.venue_name, r.distance_m, fix)) return;
        const [title, body] = CHECKIN_FAIL[r.reason as keyof typeof CHECKIN_FAIL] ?? CHECKIN_FAIL.too_far;
        Alert.alert(title, r.reason === 'too_far' ? 'Looks like you’ve left. Check in again next time you’re there.' : body);
        return;
      }
      await cancelReminder(checkin);
      const venue = await getVenue(p.venueId).catch(() => null);
      const ask = ASKABLE.find(([k]) => (venue?.group_fit?.[k]?.value ?? 'unknown') === 'unknown');
      router.replace({
        pathname: '/checked-in',
        params: {
          venue: p.venue, venueId: p.venueId, checkin: r.checkin_id, visited: r.visited, total: r.total,
          first: r.first_visit ? '1' : '', grant: r.reward_grant_id ?? '', ask: ask?.[0] ?? '',
        },
      });
    } catch (e) {
      Alert.alert('Check-in failed', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Screen tabs={false}>
      <View style={{ gap: 8, alignItems: 'center' }}>
        {p.venueId ? <VenueLogo id={p.venueId} name={p.venue} size={72} /> : null}
        <Eyebrow>CHECKING IN</Eyebrow>
        <Title>{p.venue}</Title>
      </View>
      <Card style={{ flexDirection: 'column', alignItems: 'center', gap: 6 }}>
        {ready && left > 0 ? (
          <>
            <ThemedText type="code" style={{ fontSize: 40, lineHeight: 48 }}>
              {mins}:{String(secs).padStart(2, '0')}
            </ThemedText>
            <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>
              Check-ins count after 15 minutes here. We’ll remind you at {clock(ready.toISOString())}.
            </ThemedText>
          </>
        ) : (
          <ThemedText style={{ fontWeight: 700, textAlign: 'center' }}>Time’s up. Confirm you’re still here.</ThemedText>
        )}
      </Card>
      <Button label="Confirm check-in" disabled={busy || (ready !== null && left > 0)} onPress={confirm} />
      <Button kind="quiet" label="Back to today" onPress={() => router.dismissTo('/')} />
    </Screen>
  );
}
