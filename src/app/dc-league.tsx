// Liebation city league: monthly brewery and player standings per city, current and past months.
// Staff also see every night of the month with its league score, to check any dispute.
import { useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, View } from 'react-native';

import { Dot } from '@/components/dot-word';
import { ThemedText } from '@/components/themed-text';
import { Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { dcLeagueMarkets, dcLeagueStandings, type DcLeague, type DcLeagueMarket } from '@/lib/dontcrack';
import { useTheme } from '@/hooks/use-theme';

const monthName = (m: string) => new Date(`${m}T12:00:00`).toLocaleDateString(undefined, { month: 'long', year: 'numeric' });

function Chip({ label, on, onPress }: { label: string; on: boolean; onPress: () => void }) {
  const theme = useTheme();
  return (
    <Pressable accessibilityRole="button" accessibilityState={{ selected: on }} onPress={onPress}
      style={{ minHeight: 36, paddingHorizontal: 12, justifyContent: 'center', borderRadius: 18, borderWidth: 1,
        borderColor: on ? theme.amber : theme.line, backgroundColor: on ? theme.amber : 'transparent' }}>
      <ThemedText type="small" style={on ? { color: '#1f1a14', fontWeight: 700 } : undefined}>{label}</ThemedText>
    </Pressable>
  );
}

export default function DcLeagueScreen() {
  const [markets, setMarkets] = useState<DcLeagueMarket[] | null>(null);
  const [market, setMarket] = useState<string | null>(null);
  const [month, setMonth] = useState<string | null>(null);
  const [data, setData] = useState<DcLeague | null | undefined>(undefined);
  useEffect(() => {
    dcLeagueMarkets().then((m) => { setMarkets(m); if (m[0]) setMarket(m[0].id); }).catch(() => setMarkets([]));
  }, []);
  useEffect(() => {
    if (!market) return;
    let gone = false;
    dcLeagueStandings(market, month).then((d) => { if (!gone) setData(d); }).catch(() => { if (!gone) setData(null); });
    return () => { gone = true; };
  }, [market, month]);
  const m = markets?.find((x) => x.id === market);
  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow label="Liebation"><Dot w="lie·bation" /></Eyebrow>
        <Title>City league</Title>
        <ThemedText themeColor="textSecondary">
          Breweries score the average of their top 5 players per question, and players score their best 3 nights of the month.
        </ThemedText>
      </View>
      {markets === null ? <ActivityIndicator /> : !markets.length ? (
        <ThemedText>No league standings yet. They appear once enough breweries in a city have played this month.</ThemedText>
      ) : (
        <>
          {markets.length > 1 && (
            <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
              {markets.map((x) => <Chip key={x.id} label={x.name} on={x.id === market} onPress={() => { setMarket(x.id); setMonth(null); setData(undefined); }} />)}
            </View>
          )}
          {m && m.months.length > 1 && (
            <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
              {m.months.map((mo) => <Chip key={mo} label={monthName(mo)} on={(month ?? m.months[0]) === mo}
                onPress={() => { setMonth(mo); setData(undefined); }} />)}
            </View>
          )}
          {data === undefined ? <ActivityIndicator /> : data === null ? <ThemedText>Couldn’t load the league.</ThemedText> : <Standings d={data} />}
        </>
      )}
    </Screen>
  );
}

function Standings({ d }: { d: DcLeague }) {
  const medal = (r: number | null) => (r && r <= 3 ? ['🥇', '🥈', '🥉'][r - 1] : r ? `#${r}` : '–');
  if (!d.shown && !d.breweries) {
    return <ThemedText>{d.market}, {monthName(d.month)}: the league shows once {d.need} breweries have a counted night ({d.have ?? 0} so far).</ThemedText>;
  }
  return (
    <View style={{ gap: 12 }}>
      <Heading>{d.market} · {monthName(d.month)}{d.final ? ' · final' : ''}</Heading>
      {!d.shown && <ThemedText type="small" themeColor="brand">Staff only: hidden from players until {d.need} breweries have a counted night.</ThemedText>}
      {d.me && <ThemedText style={{ fontWeight: 700 }}>You: #{d.me.rank} of {d.me.of} · {d.me.score.toLocaleString()} points from {d.me.nights} {d.me.nights === 1 ? 'night' : 'nights'}</ThemedText>}
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
        <ThemedText type="smallBold">BREWERIES</ThemedText>
        {(d.breweries ?? []).map((b) => (
          <ThemedText key={b.venue_id} style={b.rank ? undefined : { opacity: 0.6 }}>
            {medal(b.rank)} {b.name}{b.champion ? ' 👑' : ''} · {b.score.toLocaleString()} · {b.nights} {b.nights === 1 ? 'night' : 'nights'}
            {b.rank ? '' : ` (needs ${d.min_nights ?? 2} to rank)`}
          </ThemedText>
        ))}
      </Card>
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
        <ThemedText type="smallBold">PLAYERS</ThemedText>
        {(d.players ?? []).map((p, i) => (
          <ThemedText key={i} style={p.me ? { fontWeight: 800 } : undefined}>
            {medal(p.rank)} {p.name}{p.champion ? ' 👑' : ''} · {p.score.toLocaleString()} · {p.nights} {p.nights === 1 ? 'night' : 'nights'}
          </ThemedText>
        ))}
      </Card>
      {d.nights && (
        <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
          <ThemedText type="smallBold">STAFF · EVERY NIGHT THIS MONTH</ThemedText>
          {d.nights.map((n) => (
            <View key={n.night_id} style={{ gap: 2 }}>
              <ThemedText style={{ fontWeight: 700 }}>{n.venue} · {n.date} · night {n.night_id}</ThemedText>
              <ThemedText type="small">
                {n.counted ? `Counted · score ${n.score?.toLocaleString()}` : `Not counted${n.why_not ? `: ${n.why_not}` : ''}`}
                {' · '}{n.eligible ?? 0} eligible · {n.questions ?? 0} questions
              </ThemedText>
              {n.top && <ThemedText type="small" themeColor="textSecondary">Top: {n.top.map((t) => `${t.name} ${t.per_q}/q`).join(', ')}</ThemedText>}
            </View>
          ))}
        </Card>
      )}
    </View>
  );
}
