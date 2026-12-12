// Anytime Trivia on a brewery page: Play while checked in here, your best this week, the
// brewery's city rank and how many have played. After a round: "Played here today".
import { router } from 'expo-router';
import { useState } from 'react';
import { Pressable, Share, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card } from '@/components/ui';
import { triviaTvUrl, type TriviaStatus } from '@/lib/api';
import { mmss, useCountdown } from '@/hooks/use-countdown';
import { useTheme } from '@/hooks/use-theme';

const ordinal = (n: number) => `#${n}`;
const weekLabel = (iso: string) =>
  new Date(iso + 'T12:00:00').toLocaleDateString(undefined, { month: 'short', day: 'numeric' });

export function TriviaCard({ t, venueId, venueName, signedIn, here = null }: {
  t: TriviaStatus; venueId: string; venueName: string; signedIn: boolean;
  /** false = this phone is more than 150 m away (Aubrey, Dec 12); null = not known yet. */
  here?: boolean | null;
}) {
  const theme = useTheme();
  const round2 = t.rounds_today === 1 && !t.played_today;
  const wait = useCountdown(round2 ? t.round2_at : null);
  const stat = (big: string, small: string) => (
    <View style={{ flex: 1, backgroundColor: theme.backgroundSelected, borderRadius: 12, padding: 10 }}>
      <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800, fontVariant: ['tabular-nums'] }}>{big}</ThemedText>
      <ThemedText type="small" themeColor="textSecondary">{small}</ThemedText>
    </View>
  );
  const open = (path: '/trivia' | '/trivia-board') =>
    router.push({ pathname: path, params: { venueId, venue: venueName } });

  // Collapsed by default (Aubrey, Dec 6): title + one compact action; stats, themes, prize and
  // leaderboards fold away behind "Show stats and leaderboards".
  const [open_, setOpen] = useState(false);
  const canPlay = t.has_pool && !t.played_today && signedIn && t.checked_in && !(round2 && wait > 0) && here !== false;
  const note = !t.has_pool ? 'This week’s questions aren’t in yet.'
    : t.played_today ? 'Played both rounds today. Come back tomorrow, or play at another taproom.'
    : !signedIn ? 'Sign in and check in here to play.'
    : !t.checked_in ? 'Check in here to play.'
    : here === false ? 'You’re not at the brewery. Trivia plays inside the taproom.'
    : round2 && wait > 0 ? `Round 2 opens in ${mmss(wait)}`
    : null;

  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
      <View style={{ flexDirection: 'row', alignItems: 'center', gap: 10 }}>
        <View style={{ flex: 1, gap: 2 }}>
          <ThemedText style={{ fontSize: 17, lineHeight: 22, fontWeight: 800 }}>
            🧠 {t.theme ? `Trivia: ${t.theme.theme}` : 'Trivia'}
          </ThemedText>
          {t.champ && (
            <ThemedText type="small" style={{ fontWeight: 700, color: theme.amberInk }}>🏆 Last week’s champs in {t.champ.city}</ThemedText>
          )}
        </View>
        {canPlay && (
          <Pressable accessibilityRole="button" onPress={() => open('/trivia')}
            style={({ pressed }) => ({ backgroundColor: theme.amber, borderRadius: 20, paddingHorizontal: 18, minHeight: 40, justifyContent: 'center', opacity: pressed ? 0.6 : 1 })}>
            <ThemedText style={{ fontWeight: 700, color: '#1f1a14' }}>{round2 ? 'Round 2' : 'Play'}</ThemedText>
          </Pressable>
        )}
      </View>
      {note && <ThemedText type="small" themeColor="textSecondary">{note}</ThemedText>}
      <Pressable accessibilityRole="button" accessibilityState={{ expanded: open_ }} onPress={() => setOpen((o) => !o)}
        style={{ minHeight: 32, justifyContent: 'center' }}>
        <ThemedText type="small" themeColor="amberInk">{open_ ? 'Hide stats ▴' : 'Show stats and leaderboards ▾'}</ThemedText>
      </Pressable>
      {open_ && (
        <>
          <View style={{ gap: 2 }}>
            {t.theme?.description ? <ThemedText type="small">{t.theme.description}</ThemedText> : null}
            <ThemedText type="small" themeColor="textSecondary">10 questions · 15 seconds each · two rounds here per day</ThemedText>
          </View>
          <View style={{ flexDirection: 'row', gap: 8 }}>
            {stat(t.my_best != null ? String(t.my_best) : '–', 'your best here')}
            {stat(t.city_rank ? ordinal(t.city_rank) : '–', t.city_rank ? `in ${t.city}` : t.players < 5 ? 'ranked at 5 players' : 'city rank')}
            {stat(String(t.players), t.players === 1 ? 'player' : 'players')}
          </View>
          {t.upcoming && t.upcoming.length > 0 && (
            <View style={{ gap: 2 }}>
              <ThemedText type="smallBold" themeColor="textSecondary">Coming up</ThemedText>
              {t.upcoming.map((u) => (
                <ThemedText key={u.week_of} type="small">
                  <ThemedText type="small" themeColor="textSecondary">Week of {weekLabel(u.week_of)} · </ThemedText>{u.theme}
                </ThemedText>
              ))}
            </View>
          )}
          {t.prize ? <ThemedText type="small">🎁 This week’s top player here wins: {t.prize}</ThemedText> : null}
          <View style={{ flexDirection: 'row', gap: 8 }}>
            <View style={{ flex: 1 }}><Button kind="quiet" label="Leaderboards" onPress={() => open('/trivia-board')} /></View>
            {t.champ && (
              <View style={{ flex: 1 }}>
                <Button kind="quiet" label="Share" onPress={() => Share.share({
                  message: `${venueName} won last week’s Crackem trivia in ${t.champ!.city}! ${triviaTvUrl(venueId)}`,
                }).catch(() => {})} />
              </View>
            )}
          </View>
        </>
      )}
    </Card>
  );
}
