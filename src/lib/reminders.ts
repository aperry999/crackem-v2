// The "your check-in is ready" reminder for the 15-minute timer, and the "you're checked in"
// notice for automatic check-ins.
import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Notifications from 'expo-notifications';
import { router } from 'expo-router';
import { Platform } from 'react-native';

if (Platform.OS !== 'web') {
  Notifications.setNotificationHandler({
    handleNotification: async () => ({
      shouldShowBanner: true, shouldShowList: true, shouldPlaySound: false, shouldSetBadge: false,
    }),
  });
  // Tapping the reminder opens the confirm screen for that check-in.
  Notifications.addNotificationResponseReceivedListener((r) => {
    const d = r.notification.request.content.data as {
      checkin?: number; venue?: string; venueId?: string; done?: Record<string, string>; incentive?: boolean; dcNight?: number;
    };
    // Liebation "Back in 2 minutes" (lib/dontcrack.ts): back to the game.
    if (d?.dcNight) router.push({ pathname: '/dontcrack', params: { night: String(d.dcNight) } });
    else if (d?.incentive && d.venueId) router.push({ pathname: '/venue/[id]', params: { id: d.venueId } });
    else if (d?.done) router.push({ pathname: '/checked-in', params: d.done });
    else if (d?.checkin) router.push({ pathname: '/checking-in', params: { checkin: String(d.checkin), venue: d.venue ?? '', venueId: d.venueId ?? '' } });
  });
}

export async function remindAt(when: Date, checkin: number, venue: string, venueId: string) {
  if (Platform.OS === 'web') return;
  const perm = await Notifications.requestPermissionsAsync();
  if (!perm.granted) return;
  await Notifications.scheduleNotificationAsync({
    identifier: `checkin-${checkin}`,
    content: {
      title: `Still at ${venue}?`,
      body: 'Tap to confirm your check-in.',
      data: { checkin, venue, venueId },
    },
    trigger: { type: Notifications.SchedulableTriggerInputTypes.DATE, date: when },
  });
}

export async function cancelReminder(checkin: number) {
  if (Platform.OS === 'web') return;
  await Notifications.cancelScheduledNotificationAsync(`checkin-${checkin}`).catch(() => {});
}

/** What the server returns for an automatic (or on-leaving) check-in. */
export type AutoCheckIn = {
  ok: boolean; checkin_id?: number; venue_name?: string; first_visit?: boolean;
  visited?: number; total?: number; reward_grant_id?: number | null;
};

export async function notifyCheckedIn(venueId: string, r: AutoCheckIn, onLeaving: boolean) {
  if (Platform.OS === 'web' || !r.checkin_id) return;
  const venue = r.venue_name ?? 'the brewery';
  const extra = [
    r.first_visit && r.total ? `First visit: ${r.visited} of ${r.total} breweries.` : '',
    r.reward_grant_id ? 'You got a reward. Tap to see it.' : '',
  ].filter(Boolean).join(' ');
  await Notifications.scheduleNotificationAsync({
    identifier: `checked-in-${r.checkin_id}`,
    content: {
      title: onLeaving ? `Checked in at ${venue}` : `You’re checked in at ${venue}`,
      body: extra || (onLeaving ? 'Your visit counted.' : 'Cheers! Your visit counts.'),
      data: {
        done: {
          venue, venueId, checkin: String(r.checkin_id), visited: String(r.visited ?? ''),
          total: String(r.total ?? ''), first: r.first_visit ? '1' : '', grant: r.reward_grant_id ? String(r.reward_grant_id) : '',
          ask: '',
        },
      },
    },
    trigger: null,
  }).catch(() => {});
}

/** "Your incentive is back": when a redeemed incentive's days have passed. Tapping opens the brewery. */
export async function remindIncentiveBack(when: Date, venue: string, venueId: string, title: string) {
  if (Platform.OS === 'web') return;
  const perm = await Notifications.requestPermissionsAsync();
  if (!perm.granted) return;
  await Notifications.scheduleNotificationAsync({
    identifier: `incentive-${venueId}`,
    content: {
      title: `${title} is back at ${venue}`,
      body: 'Your incentive is ready to use again.',
      data: { incentive: true, venueId },
    },
    trigger: { type: Notifications.SchedulableTriggerInputTypes.DATE, date: when },
  });
}

/** Arrived where an incentive is waiting. At most once a day per brewery. Tapping opens the brewery. */
export async function notifyIncentiveHere(venueId: string, inc: { title: string; venue_name: string }) {
  if (Platform.OS === 'web') return;
  const key = `incentive-here-${venueId}`;
  const today = new Date().toDateString();
  if ((await AsyncStorage.getItem(key).catch(() => null)) === today) return;
  await AsyncStorage.setItem(key, today).catch(() => {});
  await Notifications.scheduleNotificationAsync({
    identifier: key,
    content: {
      title: `🎁 ${inc.title} at ${inc.venue_name}`,
      body: 'Your incentive is ready. Tap to use it, and it checks you in too.',
      data: { incentive: true, venueId },
    },
    trigger: null,
  });
}
