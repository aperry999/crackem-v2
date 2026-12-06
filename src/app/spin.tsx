import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useState } from 'react';
import { ActivityIndicator, Alert, View } from 'react-native';
import Animated, { Easing, FadeInDown, ZoomIn, runOnJS, useSharedValue, withTiming } from 'react-native-reanimated';

import { SpinWheel } from '@/components/spin-wheel';
import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Screen, Title } from '@/components/ui';
import { isAdmin, redeemSpin, resetMySpin, spinStatus, spinWheel, type SpinResult, type SpinStatus } from '@/lib/api';
import { feedback, startTicks } from '@/lib/feedback';
import { currentFix } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

const timeFmt = new Intl.DateTimeFormat('en-US', { hour: 'numeric', minute: '2-digit', second: '2-digit' });
const dateFmt = new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric' });

const FAIL: Record<string, [string, string]> = {
  too_far: ['You need to be there', 'Spin at the brewery. Try again when you’re inside.'],
  mock_location: ['Location looks off', 'Turn off any location-faking apps and try again.'],
  not_today: ['Not today', 'Come back on spin day.'],
  already_spun: ['Already spun', 'One spin per visit day.'],
  off: ['Not available', 'This brewery isn’t running Spin Day right now.'],
};

/** Spin Day: one free spin on the brewery's day; a win is shown to the bartender, who taps Redeem. */
export default function SpinScreen() {
  const { venueId, venue } = useLocalSearchParams<{ venueId: string; venue: string }>();
  const theme = useTheme();
  const [st, setSt] = useState<SpinStatus | null | undefined>(undefined);
  const [result, setResult] = useState<SpinResult | null>(null);
  const [spinning, setSpinning] = useState(false);
  const [showBar, setShowBar] = useState(false);
  const [busy, setBusy] = useState(false);
  const [now, setNow] = useState(new Date());
  const [admin, setAdmin] = useState(false);
  const rotation = useSharedValue(0);

  function load() {
    spinStatus(venueId).then((s) => {
      setSt(s);
      setResult(s?.result ?? null);
      if (s?.result) rotation.value = -s.result.prize_index * (360 / s.prizes.length);
    }).catch(() => setSt(null));
  }
  useEffect(load, [venueId]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => { isAdmin().then(setAdmin); }, []);

  // Staff demo: wipe today's spin and start over.
  async function reset() {
    setBusy(true);
    try {
      await resetMySpin(venueId);
      setShowBar(false);
      rotation.value = 0;
      load();
    } catch (e) {
      Alert.alert('Couldn’t reset', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }
  const resetButton = admin && result && !spinning
    ? <Button kind="quiet" label="Reset spin (staff demo)" onPress={reset} disabled={busy} />
    : null;
  useEffect(() => { const t = setInterval(() => setNow(new Date()), 1000); return () => clearInterval(t); }, []);

  function landed(r: SpinResult) {
    setSpinning(false);
    setResult(r);
    feedback(r.is_prize ? 'win' : 'tap');
  }

  async function spin() {
    if (!st) return;
    setSpinning(true);
    try {
      const r = await spinWheel(venueId, await currentFix());
      if (!r.ok) {
        setSpinning(false);
        const [t, b] = FAIL[r.reason] ?? FAIL.off;
        return Alert.alert(t, r.reason === 'not_today' ? `Spin Day here is ${st.days}.` : b);
      }
      // Six turns, then stop with the winning slice under the pointer.
      const step = 360 / st.prizes.length;
      const wobble = (Math.random() - 0.5) * step * 0.6;
      const target = 360 * 6 - r.prize_index * step + wobble;
      feedback('tap');
      // A click each time a slice edge passes the pointer. The wheel follows easeOutCubic,
      // angle = target * (1 - (1 - t)^3), so edge k passes at t = 1 - (1 - a/target)^(1/3).
      const from = rotation.value, span = target - from, ticks: number[] = [];
      for (let a = step / 2 - (from % step); a < span; a += step) {
        if (a > 0) ticks.push(4200 * (1 - Math.cbrt(1 - a / span)));
      }
      startTicks(ticks);
      rotation.value = withTiming(target, { duration: 4200, easing: Easing.out(Easing.cubic) }, (done) => {
        if (done) runOnJS(landed)(r);
      });
    } catch (e) {
      setSpinning(false);
      Alert.alert('Couldn’t spin', e instanceof Error ? e.message : String(e));
    }
  }

  async function redeem() {
    if (!result) return;
    setBusy(true);
    try {
      const r = await redeemSpin(result.id);
      if (!r.ok) {
        return Alert.alert(r.reason === 'used' ? 'Already redeemed' : 'Can’t redeem',
          r.reason === 'expired' ? 'Spin Day prizes are good for that day only.' : r.reason === 'used' ? 'This prize was already used.' : 'This prize isn’t available.');
      }
      feedback('redeem');
      setResult({ ...result, redeemed_at: r.redeemed_at ?? new Date().toISOString() });
    } finally {
      setBusy(false);
    }
  }

  if (st === undefined) return <Screen tabs={false}><ActivityIndicator color={theme.amber} /></Screen>;
  if (!st) {
    return (
      <Screen tabs={false}>
        <ThemedText>Spin Day isn’t running here right now.</ThemedText>
        <Button kind="quiet" label="Back" onPress={() => router.back()} />
      </Screen>
    );
  }

  // The bartender's view: big, live clock so a screenshot can't pass for it.
  if (showBar && result?.is_prize) {
    const done = !!result.redeemed_at;
    return (
      <Screen tabs={false}>
        <Eyebrow>{done ? 'REDEEMED' : 'SHOW THIS TO YOUR BARTENDER'}</Eyebrow>
        <Animated.View key={done ? 'done' : 'live'} entering={done ? ZoomIn.springify().damping(12) : undefined}
          style={{ backgroundColor: done ? theme.closed : theme.open, borderRadius: 20, padding: 24, gap: 10, alignItems: 'center' }}>
          <ThemedText style={{ color: '#fff', fontSize: 15, fontWeight: 700 }}>{venue} · Spin Day</ThemedText>
          <ThemedText style={{ color: '#fff', fontSize: 30, lineHeight: 36, fontWeight: 800, textAlign: 'center' }}>🎡 {result.label}</ThemedText>
          {result.details ? <ThemedText style={{ color: '#fff', textAlign: 'center' }}>{result.details}</ThemedText> : null}
          <ThemedText style={{ color: '#fff', fontSize: 22, fontWeight: 700, fontVariant: ['tabular-nums'] }}>
            {done ? `✓ ${timeFmt.format(new Date(result.redeemed_at!))}` : timeFmt.format(now)}
          </ThemedText>
          <ThemedText style={{ color: '#fff' }}>{dateFmt.format(done ? new Date(result.redeemed_at!) : now)}</ThemedText>
        </Animated.View>
        {done ? (
          <>
            <Button label="Done" onPress={() => router.back()} />
            {resetButton}
          </>
        ) : (
          <>
            <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>Bartender: tap Redeem when you’ve given it. It can’t be undone.</ThemedText>
            <Button label={busy ? 'Redeeming…' : 'Redeem'} onPress={redeem} disabled={busy} />
            <Button kind="quiet" label="Not now" onPress={() => setShowBar(false)} />
          </>
        )}
      </Screen>
    );
  }

  return (
    <Screen tabs={false}>
      <View style={{ alignItems: 'center', gap: 4 }}>
        <Eyebrow>{st.day_name.toUpperCase()} SPIN DAY</Eyebrow>
        <Title>{venue}</Title>
      </View>
      <View style={{ alignItems: 'center' }}>
        <SpinWheel labels={st.prizes} rotation={rotation} />
      </View>
      {result && !spinning ? (
        <Animated.View entering={FadeInDown} style={{ gap: 10 }}>
          <ThemedText style={{ textAlign: 'center', fontSize: 26, lineHeight: 32, fontWeight: 800 }}>
            {result.is_prize ? `You won: ${result.label}` : result.label}
          </ThemedText>
          {result.is_prize ? (
            result.redeemed_at
              ? <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>Redeemed at {timeFmt.format(new Date(result.redeemed_at))}.</ThemedText>
              : <>
                  <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>Good today only. Show it to the bartender when you’re ready.</ThemedText>
                  <Button label="Show the bartender" onPress={() => setShowBar(true)} />
                </>
          ) : (
            <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>No prize this time. Come back next Spin Day ({st.days}).</ThemedText>
          )}
        </Animated.View>
      ) : (
        <>
          <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>
            One free spin per Spin Day at the brewery ({st.days}). Prizes are set by {venue}.
          </ThemedText>
          <Button label={spinning ? 'Spinning…' : 'Spin the wheel'} onPress={spin} disabled={spinning || !st.can_spin} />
          {!st.can_spin && !st.result && <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>Spin Day here is {st.days}.</ThemedText>}
        </>
      )}
      {resetButton}
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}
