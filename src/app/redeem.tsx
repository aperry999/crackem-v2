import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useState } from 'react';
import { Alert, Pressable, View } from 'react-native';
import Animated, { FadeInDown, ZoomIn } from 'react-native-reanimated';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Screen } from '@/components/ui';
import { backOn, failAlert } from '@/components/incentive';
import { redeemIncentive } from '@/lib/api';
import { feedback } from '@/lib/feedback';
import { cancelReminder, remindIncentiveBack } from '@/lib/reminders';
import { currentFix } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

const timeFmt = new Intl.DateTimeFormat('en-US', { hour: 'numeric', minute: '2-digit', second: '2-digit' });
const dateFmt = new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric' });

/**
 * The screen the customer shows the bartender. A ticking clock shows it's live, not a screenshot.
 * The bartender taps Redeem; after that it reads "Redeemed" with the time, and it's resting
 * for the brewery's redemption days.
 */
export default function Redeem() {
  const { id, title, details, venue, venueId } = useLocalSearchParams<{ id: string; title: string; details?: string; venue: string; venueId: string }>();
  const theme = useTheme();
  const [now, setNow] = useState(new Date());
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState<{ at: string; back: string; checkedIn: boolean } | null>(null);
  useEffect(() => {
    const t = setInterval(() => setNow(new Date()), 1000);
    return () => clearInterval(t);
  }, []);

  async function redeem() {
    setBusy(true);
    try {
      const r = await redeemIncentive(Number(id), await currentFix(), true);
      if (!r.ok) return failAlert(r);
      const back = r.available_at ?? new Date().toISOString();
      // Redeeming checks them in on the spot (no 15-minute wait); drop any check-in timer reminder.
      if (r.checkin?.pending_checkin) cancelReminder(r.checkin.pending_checkin).catch(() => {});
      feedback('redeem');
      setDone({ at: r.redeemed_at ?? new Date().toISOString(), back, checkedIn: !!r.checkin?.ok });
      remindIncentiveBack(new Date(back), venue, venueId, title).catch(() => {});
    } catch (e) {
      Alert.alert('Couldn’t redeem', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  const color = done ? theme.closed : theme.open;
  return (
    <Screen tabs={false}>
      {!done && (
        <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
          <ThemedText themeColor="amberInk">‹ Not now</ThemedText>
        </Pressable>
      )}
      <Eyebrow>{done ? 'REDEEMED' : 'SHOW THIS TO YOUR BARTENDER'}</Eyebrow>
      <Animated.View key={done ? 'done' : 'live'} entering={done ? ZoomIn.springify().damping(12) : undefined}
        style={{ backgroundColor: color, borderRadius: 20, padding: 24, gap: 10, alignItems: 'center' }}>
        <ThemedText style={{ color: '#fff', fontSize: 15, fontWeight: 700 }}>{venue}</ThemedText>
        <ThemedText style={{ color: '#fff', fontSize: 30, lineHeight: 36, fontWeight: 800, textAlign: 'center' }}>🎁 {title}</ThemedText>
        {details ? <ThemedText style={{ color: '#fff', textAlign: 'center' }}>{details}</ThemedText> : null}
        <ThemedText style={{ color: '#fff', fontSize: 22, fontWeight: 700, fontVariant: ['tabular-nums'] }}>
          {done ? `✓ ${timeFmt.format(new Date(done.at))}` : timeFmt.format(now)}
        </ThemedText>
        <ThemedText style={{ color: '#fff' }}>{dateFmt.format(done ? new Date(done.at) : now)}</ThemedText>
      </Animated.View>
      {done ? (
        <>
          {done.checkedIn && (
            <Animated.View entering={FadeInDown.delay(250)}>
              <ThemedText themeColor="open" style={{ textAlign: 'center', fontWeight: 700 }}>✓ You’re checked in at {venue}</ThemedText>
            </Animated.View>
          )}
          <ThemedText style={{ textAlign: 'center' }}>Enjoy! It’s {backOn(done.back).toLowerCase()}, and we’ll let you know.</ThemedText>
          <Button label="Done" onPress={() => router.back()} />
        </>
      ) : (
        <>
          <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>Bartender: tap Redeem when you’ve given it. It can’t be undone.</ThemedText>
          <Button label={busy ? 'Redeeming…' : 'Redeem'} onPress={redeem} disabled={busy} />
        </>
      )}
    </Screen>
  );
}
