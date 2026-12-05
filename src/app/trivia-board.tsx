// Trivia leaderboards: this taproom's top 10 for the week, and the city standings.
import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useState } from 'react';
import { ActivityIndicator, Share, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { triviaBoard, triviaSetName, triviaTvUrl, type TriviaBoard } from '@/lib/api';
import { useSession } from '@/lib/use-session';
import { useTheme } from '@/hooks/use-theme';

export default function TriviaBoardScreen() {
  const { venueId, venue } = useLocalSearchParams<{ venueId: string; venue: string }>();
  const theme = useTheme();
  const { session } = useSession();
  const [b, setB] = useState<TriviaBoard | null | undefined>(undefined);

  const load = () => triviaBoard(venueId).then(setB).catch(() => setB(null));
  useEffect(() => { load(); }, [venueId]); // eslint-disable-line react-hooks/exhaustive-deps

  if (b === undefined) return <Screen tabs={false}><ActivityIndicator color={theme.amber} /></Screen>;
  if (!b) return <Screen tabs={false}><ThemedText>Couldn’t load the boards.</ThemedText></Screen>;

  const row = (left: string, name: string, sub: string | null, value: string | number, me: boolean, key: string) => (
    <View key={key} style={{
      flexDirection: 'row', alignItems: 'center', gap: 10, paddingVertical: 9, paddingHorizontal: 6,
      borderBottomWidth: 1, borderColor: theme.line, borderRadius: me ? 10 : 0,
      backgroundColor: me ? theme.backgroundSelected : 'transparent',
    }}>
      <ThemedText style={{ width: 30, fontWeight: 800, color: theme.textSecondary, fontVariant: ['tabular-nums'] }}>{left}</ThemedText>
      <View style={{ flex: 1 }}>
        <ThemedText style={{ fontWeight: me ? 800 : 400 }}>{name}</ThemedText>
        {sub ? <ThemedText type="small" themeColor="textSecondary">{sub}</ThemedText> : null}
      </View>
      <ThemedText style={{ fontWeight: 700, fontVariant: ['tabular-nums'] }}>{value}</ThemedText>
    </View>
  );
  const meOff = b.me && !b.top.some((p) => p.me);

  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow>TRIVIA · WEEK OF {new Date(b.week_of + 'T12:00:00').toLocaleDateString(undefined, { month: 'short', day: 'numeric' }).toUpperCase()}</Eyebrow>
        <Title>{venue}</Title>
      </View>
      <Card style={{ flexDirection: 'column', alignItems: 'stretch' }}>
        <ThemedText style={{ fontSize: 18, fontWeight: 800 }}>Top players here</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">Best round this week</ThemedText>
        {b.top.length === 0 && <ThemedText themeColor="textSecondary" style={{ paddingVertical: 8 }}>No one has played here this week yet.</ThemedText>}
        {b.top.map((p, i) => row(String(p.rank), p.me ? `${p.name} (you)` : p.name, null, p.best, p.me, `t${i}`))}
        {meOff && b.me && row(String(b.me.rank), 'You', null, b.me.best, true, 'me')}
      </Card>
      <Card style={{ flexDirection: 'column', alignItems: 'stretch' }}>
        <ThemedText style={{ fontSize: 18, fontWeight: 800 }}>{b.city} standings</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">Average of each brewery’s top ten players. Ranked from 5 players.</ThemedText>
        {b.standings.length === 0 && <ThemedText themeColor="textSecondary" style={{ paddingVertical: 8 }}>No rounds in {b.city} this week yet.</ThemedText>}
        {b.standings.map((s) => row(s.rank ? String(s.rank) : '–', s.name, `${s.players} ${s.players === 1 ? 'player' : 'players'}`, s.score, s.here, s.venue_id))}
      </Card>
      <Button kind="quiet" label="Show this board on the brewery’s TV" onPress={() =>
        Share.share({ message: `${venue} trivia board for the TV: ${triviaTvUrl(venueId)}` }).catch(() => {})} />
      {session && (
        <Button kind="quiet" label={b.hidden ? 'Show my name on boards' : 'Hide my name on boards'}
          onPress={() => triviaSetName(null, !b.hidden).then(load).catch(() => {})} />
      )}
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}
