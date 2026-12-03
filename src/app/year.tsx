import { router } from 'expo-router';
import { useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Screen } from '@/components/ui';
import { yearInReview, type YearReview } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

const INK = '#1f1a14', GOLD = '#f0b85e', CREAM = '#f7f5ef', SOFT = '#d9cfbf';

/** Year in review: the breweries you went to most, and your year in numbers. */
export default function YearScreen() {
  const theme = useTheme();
  const [y, setY] = useState<YearReview | null | undefined>(undefined);
  useEffect(() => { yearInReview().then(setY).catch(() => setY(null)); }, []);

  if (y === undefined) return <Screen tabs={false}><ActivityIndicator color={theme.amber} /></Screen>;
  if (!y || y.visits === 0) {
    return (
      <Screen tabs={false}>
        <ThemedText>No check-ins to look back on yet.</ThemedText>
        <Button kind="quiet" label="Back" onPress={() => router.back()} />
      </Screen>
    );
  }

  const panel = { gap: 8, padding: 22, borderRadius: 22, backgroundColor: INK };
  const big = { color: CREAM, fontSize: 30, lineHeight: 34, fontWeight: 800 as const };
  const stats: [number, string][] = [
    [y.visits, y.visits === 1 ? 'visit' : 'visits'],
    [y.breweries, y.breweries === 1 ? 'brewery' : 'breweries'],
    [y.new_breweries, 'new to you'],
    ...(y.states > 1 ? [[y.states, 'states'] as [number, string]] : []),
    ...(y.redeemed > 0 ? [[y.redeemed, y.redeemed === 1 ? 'incentive used' : 'incentives used'] as [number, string]] : []),
  ];

  return (
    <Screen tabs={false}>
      <View style={panel}>
        <ThemedText type="code" style={{ color: GOLD }}>YOUR {y.year} ON CRACKEM</ThemedText>
        <ThemedText style={big}>{y.breweries} {y.breweries === 1 ? 'brewery' : 'breweries'}. {y.visits} {y.visits === 1 ? 'visit' : 'visits'}.</ThemedText>
        {y.first && <ThemedText style={{ color: SOFT }}>It started at {y.first.name} on {new Date(y.first.at).toLocaleDateString([], { month: 'long', day: 'numeric' })}.</ThemedText>}
      </View>

      <View style={panel}>
        <ThemedText type="code" style={{ color: GOLD }}>YOUR TOP {y.top.length === 1 ? 'BREWERY' : `${y.top.length} BREWERIES`}</ThemedText>
        {y.top.map((t, i) => (
          <Pressable key={t.venue_id} accessibilityRole="link" onPress={() => router.push(`/venue/${t.venue_id}`)}
            style={{ flexDirection: 'row', alignItems: 'center', gap: 14, paddingVertical: 8 }}>
            <ThemedText style={{ color: GOLD, fontSize: i === 0 ? 34 : 22, lineHeight: i === 0 ? 38 : 26, fontWeight: 800, width: 34 }}>{i + 1}</ThemedText>
            <View style={{ flex: 1 }}>
              <ThemedText style={{ color: CREAM, fontSize: i === 0 ? 22 : 17, lineHeight: i === 0 ? 26 : 22, fontWeight: 700 }}>{t.name}</ThemedText>
              <ThemedText type="small" style={{ color: SOFT }}>
                {t.visits} {t.visits === 1 ? 'visit' : 'visits'}{t.town ? ` · ${t.town}` : ''}
              </ThemedText>
            </View>
          </Pressable>
        ))}
      </View>

      <View style={[panel, { flexDirection: 'row', flexWrap: 'wrap', gap: 18 }]}>
        {stats.map(([n, label]) => (
          <View key={label} style={{ minWidth: 120 }}>
            <ThemedText style={big}>{n}</ThemedText>
            <ThemedText style={{ color: SOFT }}>{label}</ThemedText>
          </View>
        ))}
      </View>

      {(y.top_day || y.top_month) && (
        <View style={panel}>
          <ThemedText type="code" style={{ color: GOLD }}>YOUR BREWERY TIME</ThemedText>
          {y.top_day && <ThemedText style={{ color: CREAM, fontSize: 20, lineHeight: 26 }}>Favorite day: <ThemedText style={{ color: CREAM, fontSize: 20, fontWeight: 800 }}>{y.top_day}</ThemedText></ThemedText>}
          {y.top_month && <ThemedText style={{ color: CREAM, fontSize: 20, lineHeight: 26 }}>Busiest month: <ThemedText style={{ color: CREAM, fontSize: 20, fontWeight: 800 }}>{y.top_month}</ThemedText></ThemedText>}
        </View>
      )}

      <ThemedText type="small" themeColor="textSecondary">Counts check-ins from January 1. Thanks for supporting local breweries.</ThemedText>
      <Button kind="quiet" label="Done" onPress={() => router.back()} />
    </Screen>
  );
}
