// The "your check-in is ready" reminder for the 15-minute timer.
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
    const d = r.notification.request.content.data as { checkin?: number; venue?: string; venueId?: string };
    if (d?.checkin) router.push({ pathname: '/checking-in', params: { checkin: String(d.checkin), venue: d.venue ?? '', venueId: d.venueId ?? '' } });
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
