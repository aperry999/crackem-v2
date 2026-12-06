// Staff: is trivia being played? Rounds and players by day and by brewery (last 14 days).
import { router } from 'expo-router';
import { useEffect, useState } from 'react';
import { ActivityIndicator, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { triviaActivity, type TriviaActivity } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

const DAYS = 14;

export default function TriviaActivityScreen() {
  const theme = useTheme();
  const [a, setA] = useState<TriviaActivity | null | undefined>(undefined);
  useEffect(() => { triviaActivity(DAYS).then(setA).catch(() => setA(null)); }, []);

  const day = (iso: string) => new Date(iso + 'T12:00:00').toLocaleDateString(undefined, { weekday: 'short', month: 'short', day: 'numeric' });
  const ago = (ts: string) => {
    const h = Math.round((Date.now() - new Date(ts).getTime()) / 3600000);
    return h < 1 ? 'just now' : h < 24 ? `${h}h ago` : `${Math.round(h / 24)}d ago`;
  };
  const stat = (big: number, small: string) => (
    <View style={{ flex: 1, backgroundColor: theme.backgroundSelected, borderRadius: 12, padding: 10 }}>
      <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800, fontVariant: ['tabular-nums'] }}>{big}</ThemedText>
      <ThemedText type="small" themeColor="textSecondary">{small}</ThemedText>
    </View>
  );
  const row = (cells: (string | number)[], key: string, bold = false) => (
    <View key={key} style={{ flexDirection: 'row', gap: 8, paddingVertical: 7, borderBottomWidth: 1, borderColor: theme.line }}>
      {cells.map((c, i) => (
        <ThemedText key={i} type={bold ? 'smallBold' : 'small'} themeColor={bold ? 'textSecondary' : undefined}
          style={{ flex: i === 0 ? 2.2 : 1, textAlign: i === 0 ? 'left' : 'right', fontVariant: ['tabular-nums'] }} numberOfLines={1}>{c}</ThemedText>
      ))}
    </View>
  );

  return (
    <Screen tabs={false}>
      <Eyebrow>STAFF</Eyebrow>
      <Title>Trivia activity</Title>
      {a === undefined && <ActivityIndicator color={theme.amber} />}
      {a === null && <ThemedText>Couldn’t load activity.</ThemedText>}
      {a && (
        <>
          <ThemedText themeColor="textSecondary">Last {DAYS} days</ThemedText>
          <View style={{ flexDirection: 'row', gap: 8 }}>
            {stat(a.totals.rounds, 'rounds')}
            {stat(a.totals.players, 'players')}
            {stat(a.totals.venues, 'breweries')}
          </View>
          <Card style={{ flexDirection: 'column', alignItems: 'stretch' }}>
            <ThemedText style={{ fontSize: 18, fontWeight: 800 }}>By day</ThemedText>
            {a.days.length === 0 ? <ThemedText themeColor="textSecondary">No rounds yet.</ThemedText> : (
              <>
                {row(['Day', 'Rounds', 'Players', 'Finished'], 'h', true)}
                {a.days.map((d) => row([day(d.day), d.rounds, d.players, `${Math.round((100 * d.finished) / Math.max(1, d.rounds))}%`], d.day))}
              </>
            )}
          </Card>
          <Card style={{ flexDirection: 'column', alignItems: 'stretch' }}>
            <ThemedText style={{ fontSize: 18, fontWeight: 800 }}>By brewery</ThemedText>
            {a.venues.length === 0 ? <ThemedText themeColor="textSecondary">No rounds yet.</ThemedText> : (
              <>
                {row(['Brewery', 'Rounds', 'Players', 'Last'], 'h', true)}
                {a.venues.map((v) => row([v.test ? `${v.name} (test)` : v.name, v.rounds, v.players, ago(v.last_played)], v.venue_id))}
              </>
            )}
          </Card>
        </>
      )}
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}
