// Anytime Trivia on a brewery page: Play while checked in here, your best this week, the
// brewery's city rank and how many have played. After a round: "Played here today".
import { router } from 'expo-router';
import { Share, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card } from '@/components/ui';
import { triviaTvUrl, type TriviaStatus } from '@/lib/api';
import { mmss, useCountdown } from '@/hooks/use-countdown';
import { useTheme } from '@/hooks/use-theme';

const ordinal = (n: number) => `#${n}`;
const weekLabel = (iso: string) =>
  new Date(iso + 'T12:00:00').toLocaleDateString(undefined, { month: 'short', day: 'numeric' });

export function TriviaCard({ t, venueId, venueName, signedIn }: {
  t: TriviaStatus; venueId: string; venueName: string; signedIn: boolean;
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

  let action;
  if (!t.has_pool) action = <ThemedText type="small" themeColor="textSecondary">This week’s questions aren’t in yet.</ThemedText>;
  else if (t.played_today) {
    action = (
      <>
        <Button label="Played both rounds today" disabled onPress={() => {}} />
        <ThemedText type="small" themeColor="textSecondary">Come back tomorrow, or play at another taproom today.</ThemedText>
      </>
    );
  } else if (!signedIn) action = <ThemedText type="small" themeColor="textSecondary">Sign in and check in here to play.</ThemedText>;
  else if (!t.checked_in) action = <ThemedText type="small" themeColor="textSecondary">Check in here to play.</ThemedText>;
  else if (round2 && wait > 0) {
    action = (
      <>
        <Button label={`Round 2 opens in ${mmss(wait)}`} disabled onPress={() => {}} />
        <ThemedText type="small" themeColor="textSecondary">Your best round this week is the one that counts.</ThemedText>
      </>
    );
  } else action = <Button label={round2 ? 'Play round 2' : 'Play'} onPress={() => open('/trivia')} />;

  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 10 }}>
      {t.champ && (
        <ThemedText style={{ fontWeight: 700, color: theme.amberInk }}>
          🏆 Last week’s trivia champs in {t.champ.city}
        </ThemedText>
      )}
      <View style={{ gap: 2 }}>
        <ThemedText style={{ fontSize: 20, lineHeight: 26, fontWeight: 800 }}>
          {t.theme ? `This week: ${t.theme.theme}` : 'This week’s trivia'}
        </ThemedText>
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
      {action}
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
    </Card>
  );
}
