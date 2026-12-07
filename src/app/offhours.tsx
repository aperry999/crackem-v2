// Staff: check-ins at times a venue's listed hours say it's closed. A person + venue pair with
// 3 or more in the window is flagged. Venues where several people did it probably have wrong
// hours: fix them in Edit listing.
import { router } from 'expo-router';
import { useEffect, useState } from 'react';
import { ActivityIndicator, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { adminOffHours, type OffHours } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

const DAYS = 90;

const when = (ts: string, tz: string) =>
  new Date(ts).toLocaleString(undefined, { timeZone: tz, weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });

export default function OffHoursScreen() {
  const theme = useTheme();
  const [d, setD] = useState<OffHours | null | undefined>(undefined);
  useEffect(() => { adminOffHours(DAYS).then(setD).catch(() => setD(null)); }, []);
  const edit = (id: string) => router.push({ pathname: '/edit/[id]', params: { id } });

  return (
    <Screen tabs={false}>
      <Eyebrow>STAFF</Eyebrow>
      <Title>Off-hours check-ins</Title>
      <ThemedText themeColor="textSecondary">
        Check-ins while a brewery’s listed hours say it’s closed, last {DAYS} days. Only breweries with known hours count.
        Anyone who does it 3 or more times at the same brewery is flagged.
      </ThemedText>
      {d === undefined && <ActivityIndicator color={theme.amber} />}
      {d === null && <ThemedText>Couldn’t load this.</ThemedText>}
      {d && (
        <>
          <ThemedText type="smallBold">{d.total} off-hours check-in{d.total === 1 ? '' : 's'} · {d.flags.length} flagged</ThemedText>

          {d.venues.length > 0 && (
            <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
              <ThemedText style={{ fontSize: 18, fontWeight: 800 }}>Hours may be wrong</ThemedText>
              <ThemedText type="small" themeColor="textSecondary">Several different people checked in here while it was listed as closed.</ThemedText>
              {d.venues.map((v) => (
                <View key={v.venue_id} style={{ flexDirection: 'row', alignItems: 'center', gap: 8, paddingVertical: 6, borderTopWidth: 1, borderColor: theme.line }}>
                  <View style={{ flex: 1 }}>
                    <ThemedText style={{ fontWeight: 700 }}>{v.venue}</ThemedText>
                    <ThemedText type="small" themeColor="textSecondary">{v.people} people · {v.count} check-ins</ThemedText>
                  </View>
                  <Button kind="quiet" label="Edit hours" onPress={() => edit(v.venue_id)} />
                </View>
              ))}
            </Card>
          )}

          <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
            <ThemedText style={{ fontSize: 18, fontWeight: 800 }}>Flagged people</ThemedText>
            {d.flags.length === 0 && <ThemedText themeColor="textSecondary">Nobody yet.</ThemedText>}
            {d.flags.map((f) => (
              <View key={f.user_id + f.venue_id} style={{ gap: 2, paddingVertical: 8, borderTopWidth: 1, borderColor: theme.line }}>
                <ThemedText style={{ fontWeight: 700 }}>{f.who} · {f.venue}</ThemedText>
                <ThemedText type="small" themeColor="closed" style={{ fontWeight: 700 }}>
                  {f.count} times while closed{f.others_here > 0 ? ` · ${f.others_here} other ${f.others_here === 1 ? 'person' : 'people'} too` : ''}
                </ThemedText>
                {f.recent.map((t) => <ThemedText key={t} type="small" themeColor="textSecondary">{when(t, f.tz)}</ThemedText>)}
                <View style={{ alignSelf: 'flex-start' }}><Button kind="quiet" label="Check the hours" onPress={() => edit(f.venue_id)} /></View>
              </View>
            ))}
          </Card>
        </>
      )}
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}
