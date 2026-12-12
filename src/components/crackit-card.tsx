// Crack It card on a brewery page: locked until a verified check-in here today, then Play,
// Resume or the day's result. One puzzle a day for everyone (midnight to midnight Pacific).
import { router } from 'expo-router';
import { Pressable, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Card } from '@/components/ui';
import { type CrackitStatus } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

export function CrackitCard({ c, venueId, venueName, signedIn, here = null }: {
  c: CrackitStatus; venueId: string; venueName: string; signedIn: boolean; here?: boolean | null;
}) {
  const theme = useTheme();
  const inProgress = c.played && !c.finished;
  const canOpen = c.has_puzzle && signedIn && (c.played || (c.unlocked && here !== false));
  const label = c.finished ? 'See result' : inProgress ? 'Resume' : 'Play';
  const note = !c.has_puzzle ? 'Today’s puzzle isn’t ready yet.'
    : !signedIn ? 'Sign in and check in to unlock today’s puzzle.'
    : c.finished ? `${c.solved ? `Cracked in ${c.marks.length}/6` : 'Not cracked today'}${c.played_venue && !c.played_here ? ` at ${c.played_venue}` : ''}. New puzzle at midnight Pacific.`
    : inProgress ? `${c.marks.length} of 6 guesses used${c.played_venue && !c.played_here ? ` at ${c.played_venue}` : ''}.`
    : !c.unlocked ? 'Check in to unlock today’s puzzle.'
    : here === false ? 'You’re not at the brewery. The puzzle unlocks inside the taproom.'
    : `Guess the five-letter word in six tries.${c.streak > 0 ? ` ${c.streak}-visit streak.` : ''}`;

  return (
    <Card style={{ flexDirection: 'row', alignItems: 'center', gap: 10 }}>
      <View style={{ flex: 1, gap: 2 }}>
        <ThemedText style={{ fontSize: 17, lineHeight: 22, fontWeight: 800 }}>
          🔤 Crack It{c.puzzle_no ? ` #${c.puzzle_no}` : ''} - a word guessing game{c.theme ? ` · ${c.theme}` : ''}
        </ThemedText>
        <ThemedText type="small" themeColor="textSecondary">{note}</ThemedText>
      </View>
      {canOpen && (
        <Pressable accessibilityRole="button" onPress={() => router.push({ pathname: '/crackit', params: { venueId, venue: venueName } })}
          style={({ pressed }) => ({ backgroundColor: theme.amber, borderRadius: 20, paddingHorizontal: 18, minHeight: 40, justifyContent: 'center', opacity: pressed ? 0.6 : 1 })}>
          <ThemedText style={{ fontWeight: 700, color: '#1f1a14' }}>{label}</ThemedText>
        </Pressable>
      )}
    </Card>
  );
}
