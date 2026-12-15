// Don't Crack card on a brewery page: tonight's (or the next) game night here, with Join / Back to
// the game. Shows only when a night is scheduled here.
import { router } from 'expo-router';
import { Pressable, View } from 'react-native';

import { Dot } from '@/components/dot-word';
import { ThemedText } from '@/components/themed-text';
import { Card } from '@/components/ui';
import { type DcVenueNight } from '@/lib/dontcrack';
import { useTheme } from '@/hooks/use-theme';

const when = (iso: string) => {
  const d = new Date(iso);
  const today = new Date();
  const day = d.toDateString() === today.toDateString() ? 'Tonight'
    : d.toLocaleDateString(undefined, { weekday: 'short', month: 'short', day: 'numeric' });
  return `${day}, ${d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })}`;
};

export function DontCrackCard({ nights, signedIn }: { nights: DcVenueNight[]; signedIn: boolean }) {
  const theme = useTheme();
  const n = nights.find((x) => ['lobby', 'live', 'paused'].includes(x.status)) ?? nights.find((x) => x.status === 'scheduled')
    ?? nights.find((x) => x.status === 'finished' && x.joined);
  if (!n) return null;
  const open = ['lobby', 'live', 'paused'].includes(n.status);
  const label = n.joined ? (n.status === 'finished' ? 'Results' : 'Back to game') : open ? 'Join' : 'Details';
  const note = n.status === 'finished' ? 'Game over. See how you did.'
    : n.status === 'live' || n.status === 'paused' ? `Game on · ${n.players} playing. Late joiners start at 0 from the next question.`
    : n.status === 'lobby' ? `Lobby open · ${n.players} joined. Starts ${when(n.starts_at).replace('Tonight, ', 'at ')}.`
    : `${when(n.starts_at)} · Free to play`;
  return (
    <Card style={{ flexDirection: 'row', alignItems: 'center', gap: 10 }}>
      <View style={{ flex: 1, gap: 2 }}>
        <ThemedText style={{ fontSize: 17, lineHeight: 22, fontWeight: 800 }} accessibilityLabel="Liebation - a bluffing game night">🤥 <Dot w="lie·bation" /> - a bluffing game night</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">{signedIn ? note : `${note} Sign in to play.`}</ThemedText>
      </View>
      {signedIn && (
        <Pressable accessibilityRole="button" onPress={() => router.push({ pathname: '/dontcrack', params: { night: String(n.id) } })}
          style={({ pressed }) => ({ backgroundColor: theme.amber, borderRadius: 20, paddingHorizontal: 18, minHeight: 40, justifyContent: 'center', opacity: pressed ? 0.6 : 1 })}>
          <ThemedText style={{ fontWeight: 700, color: '#1f1a14' }}>{label}</ThemedText>
        </Pressable>
      )}
    </Card>
  );
}
