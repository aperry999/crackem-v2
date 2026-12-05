import { router } from 'expo-router';
import { useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, View } from 'react-native';

import { BadgeCap, ROMAN } from '@/components/badge-cap';
import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { markBadgesSeen, myBadges, type Badge, type MyBadges } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

// Titles come from the Explorer count (different breweries). Mirrors badge_title() in SQL.
const TITLES: [number, string][] = [[1, 'Newcomer'], [5, 'Local'], [15, 'Regular'], [30, 'Explorer'], [60, 'Trailblazer']];

/** Next threshold for a badge, or null at the top level. */
const nextAt = (b: Badge) => b.levels[b.level] ?? null;
const levelLabel = (b: Badge) => (b.levels.length > 1 ? `Level ${ROMAN[b.level - 1]}` : 'Earned');

/** Every badge: earned first (newest first), then the rest, closest to unlocking first. */
export default function BadgesScreen() {
  const theme = useTheme();
  const [data, setData] = useState<MyBadges | null | undefined>(undefined);
  const [open, setOpen] = useState<string | null>(null);
  useEffect(() => {
    myBadges().then((d) => { setData(d); if (d?.badges.some((b) => b.new)) markBadgesSeen().catch(() => {}); })
      .catch(() => setData(null));
  }, []);

  if (data === undefined) return <Screen tabs={false}><ActivityIndicator color={theme.amber} /></Screen>;
  if (!data) {
    return (
      <Screen tabs={false}>
        <ThemedText>Badges aren’t available right now.</ThemedText>
        <Button kind="quiet" label="Back" onPress={() => router.back()} />
      </Screen>
    );
  }

  const earned = data.badges.filter((b) => b.level > 0)
    .sort((a, b) => (b.level_at ?? '').localeCompare(a.level_at ?? ''));
  const locked = data.badges.filter((b) => b.level === 0)
    .sort((a, b) => b.count / b.levels[0] - a.count / a.levels[0]);
  const nextTitle = TITLES.find(([n]) => data.breweries < n);

  const row = (b: Badge) => {
    const nx = nextAt(b);
    const from = b.level > 0 ? b.levels[b.level - 1] : 0;
    const pct = nx ? Math.max(0, Math.min(1, (b.count - from) / (nx - from))) : 1;
    const isOpen = open === b.key;
    return (
      <Pressable key={b.key} accessibilityRole="button" accessibilityState={{ expanded: isOpen }}
        accessibilityLabel={`${b.name}, ${b.level > 0 ? levelLabel(b) : 'not earned yet'}`}
        onPress={() => setOpen(isOpen ? null : b.key)}
        style={{ flexDirection: 'row', gap: 14, alignItems: 'center', paddingVertical: 10, borderBottomWidth: 1, borderBottomColor: theme.line }}>
        <BadgeCap k={b.key} earned={b.level > 0} size={60} />
        <View style={{ flex: 1, gap: 3 }}>
          <View style={{ flexDirection: 'row', gap: 8, alignItems: 'center', flexWrap: 'wrap' }}>
            <ThemedText style={{ fontWeight: 700, fontSize: 17 }}>{b.name}{b.level > 0 && b.levels.length > 1 ? ` ${ROMAN[b.level - 1]}` : ''}</ThemedText>
            {b.new && (
              <View style={{ paddingHorizontal: 7, paddingVertical: 1, borderRadius: 8, backgroundColor: theme.amber }}>
                <ThemedText type="smallBold" style={{ color: '#1f1a14', fontSize: 11, lineHeight: 16 }}>NEW</ThemedText>
              </View>
            )}
          </View>
          {(isOpen || b.level === 0) && <ThemedText type="small" themeColor="textSecondary">{b.blurb}</ThemedText>}
          {nx ? (
            <>
              <View style={{ height: 7, borderRadius: 4, backgroundColor: theme.backgroundSelected, overflow: 'hidden', marginTop: 2 }}>
                <View style={{ width: `${pct * 100}%`, height: '100%', backgroundColor: theme.amber }} />
              </View>
              <ThemedText type="small" themeColor="textSecondary">
                {b.count} of {nx} {b.unit}{b.level > 0 ? ` for level ${ROMAN[b.level]}` : ''}
              </ThemedText>
            </>
          ) : (
            <ThemedText type="small" themeColor="hop">
              {b.levels.length > 1 ? 'Top level reached' : 'Earned'}
              {isOpen && b.earned_at ? ` · since ${new Date(b.earned_at).toLocaleDateString([], { month: 'short', day: 'numeric', year: 'numeric' })}` : ''}
            </ThemedText>
          )}
        </View>
      </Pressable>
    );
  };

  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow>BADGES</Eyebrow>
        <Title>{data.earned} of {data.total}</Title>
      </View>
      <Card style={{ flexDirection: 'column', gap: 4 }}>
        <ThemedText type="small" themeColor="textSecondary">Your title</ThemedText>
        <ThemedText style={{ fontSize: 24, lineHeight: 30, fontWeight: 800 }} themeColor="amberInk">{data.title ?? 'None yet'}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">
          {nextTitle
            ? `${nextTitle[0] - data.breweries} more ${nextTitle[0] - data.breweries === 1 ? 'brewery' : 'breweries'} to ${nextTitle[1]}. Only new places count.`
            : 'The top title. Thanks for getting around.'}
        </ThemedText>
      </Card>
      {earned.length > 0 && <View><Heading>Earned</Heading>{earned.map(row)}</View>}
      {locked.length > 0 && <View><Heading>Still to earn</Heading>{locked.map(row)}</View>}
      <ThemedText type="small" themeColor="textSecondary">
        Badges are just for fun. They don’t unlock anything, and once you earn one it’s yours to keep.
      </ThemedText>
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}
