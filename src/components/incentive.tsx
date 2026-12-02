import { router } from 'expo-router';
import { Alert, Pressable, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { plusStale, plusStatus, redeemIncentive, refreshPlus, type Incentive } from '@/lib/api';
import { currentFix } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

const dayFmt = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric' });

/** "Back Dec 9" for a resting incentive. */
export function backOn(at: string) {
  return `Back ${dayFmt.format(new Date(at))}`;
}

/** Green pill when yours to use, red while it's resting (the current app's colors). */
export function IncentivePill({ inc, large }: { inc: Incentive; large?: boolean }) {
  const theme = useTheme();
  const ready = !inc.available_at;
  return (
    <View style={{
      flexDirection: 'row', alignItems: 'center', gap: 6, alignSelf: 'flex-start',
      paddingHorizontal: large ? 14 : 10, paddingVertical: large ? 10 : 4, borderRadius: large ? 14 : 12,
      backgroundColor: ready ? theme.open : theme.closed,
    }}>
      <ThemedText type={large ? 'default' : 'smallBold'} style={{ color: '#fff', fontWeight: 700 }}>
        🎁 {inc.title}{ready ? '' : ` · ${backOn(inc.available_at!)}`}
      </ThemedText>
    </View>
  );
}

const FAIL = {
  too_far: ['You need to be there', 'Incentives can only be used at the brewery. Try again when you’re inside.'],
  mock_location: ['Location looks off', 'Turn off any location-faking apps and try again.'],
  gone: ['Not available', 'This brewery isn’t offering it anymore.'],
  off: ['Not available', 'Incentives aren’t switched on yet.'],
  not_yet: ['Already used', 'You’ve used this one recently.'],
  not_plus: ['Crackem Plus', 'Incentives are for Crackem Plus members.'],
} as const;

export function failAlert(r: { reason: keyof typeof FAIL; available_at?: string }) {
  const [title, body] = FAIL[r.reason] ?? FAIL.gone;
  Alert.alert(title, r.reason === 'not_yet' && r.available_at ? `It’s ${backOn(r.available_at).toLowerCase()}.` : body);
}

/**
 * Tap on the incentive: check you're at the brewery and it's available, ask "Redeem now?",
 * then open the screen for the bartender. No goes back to the brewery page.
 */
export function IncentiveButton({ inc, venueName, signedIn }: { inc: Incentive; venueName: string; signedIn: boolean }) {
  async function onPress() {
    if (!signedIn) return router.push('/you');
    if (inc.available_at) return Alert.alert('Already used', `You can use it again ${backOn(inc.available_at).replace('Back ', 'on ')}.`);
    try {
      // Plus is checked with Stripe at most once a day (or when the paid-through date passes).
      const p = await plusStatus();
      if (!p.plus || plusStale(p)) {
        const fresh = await refreshPlus();
        if (!fresh.plus) return askToJoin();
      }
      const fix = await currentFix();
      const r = await redeemIncentive(inc.incentive_id, fix, false);
      if (!r.ok) return r.reason === 'not_plus' ? askToJoin() : failAlert(r);
      Alert.alert('Redeem now?', `${inc.title} at ${venueName}. Only say yes when you’re ready to show your bartender.`, [
        { text: 'No', style: 'cancel' },
        {
          text: 'Yes', onPress: () => router.push({
            pathname: '/redeem',
            params: { id: String(inc.incentive_id), title: inc.title, details: inc.details ?? '', venue: venueName, venueId: inc.venue_id },
          }),
        },
      ]);
    } catch (e) {
      Alert.alert('Couldn’t check your location', e instanceof Error ? e.message : String(e));
    }
  }
  return (
    <Pressable accessibilityRole="button" accessibilityHint="Use this incentive at the brewery" onPress={onPress} style={({ pressed }) => ({ opacity: pressed ? 0.7 : 1, gap: 4 })}>
      <IncentivePill inc={inc} large />
      {inc.details ? <ThemedText type="small" themeColor="textSecondary">{inc.details}</ThemedText> : null}
      <ThemedText type="small" themeColor="textSecondary">
        {inc.available_at ? `Use it once every ${inc.redeem_days} days.` : `Tap to use it here. It checks you in too. Once every ${inc.redeem_days} days.`}
      </ThemedText>
    </Pressable>
  );
}

function askToJoin() {
  Alert.alert('Crackem Plus', 'Brewery incentives are for Crackem Plus members.', [
    { text: 'Not now', style: 'cancel' },
    { text: 'See Plus', onPress: () => router.push('/plus') },
  ]);
}
