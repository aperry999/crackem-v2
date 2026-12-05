import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useState } from 'react';
import { Pressable, View } from 'react-native';
import Animated, { FadeIn, ZoomIn, useAnimatedStyle, useSharedValue, withDelay, withTiming, Easing } from 'react-native-reanimated';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { ASKABLE, newBadges, openReward, reportAttribute, venueProgress, type NewBadge, type OpenedReward } from '@/lib/api';
import { BadgeCap, ROMAN } from '@/components/badge-cap';
import { clock } from '@/lib/format';
import { feedback } from '@/lib/feedback';
import { useTheme } from '@/hooks/use-theme';

export default function CheckedIn() {
  const p = useLocalSearchParams<{ venue: string; venueId: string; checkin: string; visited: string; total: string; first: string; grant: string; ask: string }>();
  const theme = useTheme();
  const [reward, setReward] = useState<OpenedReward | null>(null);
  // Outside our cities the check-in's own count was a whole time zone; ask for the local one.
  const [prog, setProg] = useState<{ visited: number; total: number; scope: 'city' | 'nearby' } | null>(null);
  const [progFailed, setProgFailed] = useState(!p.venueId);
  useEffect(() => { if (p.venueId) venueProgress(p.venueId).then(setProg).catch(() => setProgFailed(true)); }, [p.venueId]);
  // Badges this check-in earned (empty while badges are off for this person).
  const [badges, setBadges] = useState<NewBadge[]>([]);
  useEffect(() => { newBadges().then(setBadges).catch(() => {}); }, []);
  const visited = prog?.visited ?? Number(p.visited), total = prog?.total ?? Number(p.total);
  const where = prog?.scope === 'nearby' ? 'within 25 miles' : 'in this city';
  const isNew = !!p.first;
  const complete = isNew && total > 0 && visited >= total;

  // One buzz (and chime, if sounds are on) when the screen opens; a brewery new to you gets more.
  useEffect(() => { feedback(isNew ? 'new' : 'checkin'); }, [isNew]);

  return (
    <Screen tabs={false}>
      <Animated.View entering={ZoomIn.springify().damping(14)} style={{ gap: 6, alignItems: 'center' }}>
        <Eyebrow>CHECKED IN</Eyebrow>
        <Title>{p.venue}</Title>
        {isNew && (
          <Animated.View entering={ZoomIn.delay(350).springify().damping(9)}
            style={{ marginTop: 4, paddingHorizontal: 12, paddingVertical: 4, borderRadius: 12, backgroundColor: theme.amber }}>
            <ThemedText type="smallBold" style={{ color: '#1f1a14' }}>{complete ? 'EVERY ONE ' + (prog?.scope === 'nearby' ? 'NEARBY' : 'IN THE CITY') : 'NEW TO YOU'}</ThemedText>
          </Animated.View>
        )}
      </Animated.View>
      {(prog || progFailed) && total > 0 && <Animated.View entering={FadeIn.delay(150)}><Card style={{ flexDirection: 'column' }}>
        <ThemedText style={{ fontWeight: 700 }}>{visited} of {total} {where}</ThemedText>
        <ProgressBar from={isNew ? visited - 1 : visited} to={visited} total={total} />
        <ThemedText type="small" themeColor="textSecondary">
          {complete ? 'You’ve been to every one. Nice work.' : `${isNew ? 'A new one for you.' : 'Good to be back.'} ${Math.max(total - visited, 0)} to go.`}
        </ThemedText>
      </Card></Animated.View>}

      {badges.map((b, i) => (
        <Animated.View key={b.key} entering={ZoomIn.delay(700 + i * 250).springify().damping(10)}>
          <Pressable accessibilityRole="link" onPress={() => router.push('/badges')}
            style={{ flexDirection: 'row', gap: 14, alignItems: 'center', padding: 16, borderRadius: 18, backgroundColor: '#1f1a14' }}>
            <BadgeCap k={b.key} earned size={68} />
            <View style={{ flex: 1, gap: 2 }}>
              <ThemedText type="code" style={{ color: '#f0b85e' }}>{b.level > 1 ? 'BADGE LEVEL UP' : 'NEW BADGE'}</ThemedText>
              <ThemedText style={{ color: '#f7f5ef', fontSize: 21, lineHeight: 25, fontWeight: 800 }}>
                {b.name}{b.levels > 1 ? ` ${ROMAN[b.level - 1]}` : ''}
              </ThemedText>
              <ThemedText type="small" style={{ color: '#d9cfbf' }}>It’s on your You tab. Tap to see all badges.</ThemedText>
            </View>
          </Pressable>
        </Animated.View>
      ))}

      {p.grant && !reward && (
        <Button kind="quiet" label="Something turned up. Tap to open" onPress={() => openReward(Number(p.grant)).then(setReward)} />
      )}
      {reward && (
        <View style={{ gap: 10, padding: 20, borderRadius: 20, backgroundColor: '#1f1a14' }}>
          <ThemedText style={{ color: '#f0b85e' }} type="code">A LITTLE SOMETHING · ON CRACKEM</ThemedText>
          <ThemedText style={{ color: '#f7f5ef', fontSize: 26, lineHeight: 30, fontWeight: 800 }}>{reward.title}</ThemedText>
          {reward.details && <ThemedText style={{ color: '#d9cfbf' }}>{reward.details}</ThemedText>}
          <ThemedText style={{ color: '#f7f5ef', fontSize: 20, letterSpacing: 2 }} type="code">{reward.code}</ThemedText>
          <ThemedText type="small" style={{ color: '#d9cfbf' }}>Show this at the bar. Ends {clock(reward.expires_at)}.</ThemedText>
        </View>
      )}
      <OneQuestion venueId={p.venueId} checkinId={Number(p.checkin)} ask={p.ask} />
      <Button label="Back to today" kind="quiet" onPress={() => router.dismissTo('/')} />
    </Screen>
  );
}

/** Fills from where you were to where you are now, so a new brewery visibly moves the bar. */
function ProgressBar({ from, to, total }: { from: number; to: number; total: number }) {
  const theme = useTheme();
  const w = useSharedValue(Math.max(from, 0) / total);
  useEffect(() => {
    w.value = withDelay(450, withTiming(to / total, { duration: 700, easing: Easing.out(Easing.cubic) }));
  }, [to, total, w]);
  const style = useAnimatedStyle(() => ({ width: `${Math.min(w.value, 1) * 100}%` }));
  return (
    <View style={{ height: 10, borderRadius: 5, backgroundColor: theme.backgroundSelected, overflow: 'hidden' }}>
      <Animated.View style={[{ height: '100%', backgroundColor: theme.amber }, style]} />
    </View>
  );
}

/** One quick question for a field Instagram rarely shows, plus a wrong-hours flag. */
function OneQuestion({ venueId, checkinId, ask }: { venueId: string; checkinId: number; ask: string }) {
  const [done, setDone] = useState<string[]>([]);
  const q = ASKABLE.find(([k]) => k === ask);
  const answer = (attribute: string, value: string) =>
    reportAttribute(venueId, checkinId, attribute, value).then(() => setDone((d) => [...d, attribute])).catch(() => {});
  return (
    <View style={{ gap: 10 }}>
      {q && !done.includes(q[0]) && (
        <Card style={{ flexDirection: 'column' }}>
          <ThemedText style={{ fontWeight: 700 }}>Quick one: {q[1]}</ThemedText>
          <View style={{ flexDirection: 'row', gap: 8 }}>
            {[['yes', 'Yes'], ['no', 'No'], ['not_sure', 'Not sure']].map(([v, label]) => (
              <View key={v} style={{ flex: 1 }}>
                <Button kind="quiet" label={label} onPress={() => answer(q[0], v)} />
              </View>
            ))}
          </View>
        </Card>
      )}
      {q && done.includes(q[0]) && <ThemedText type="small" themeColor="textSecondary">Thanks. That helps the next person.</ThemedText>}
      {!done.includes('hours_wrong') ? (
        <Button kind="quiet" label="Hours look wrong?" onPress={() => answer('hours_wrong', 'flagged')} />
      ) : (
        <ThemedText type="small" themeColor="textSecondary">Thanks. We’ll check their hours.</ThemedText>
      )}
    </View>
  );
}
