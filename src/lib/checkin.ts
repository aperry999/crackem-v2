import { Alert } from 'react-native';

import { reportPin } from './api';
import { miles } from './format';

// What to tell someone when a check-in doesn't go through.
export const CHECKIN_FAIL = {
  too_far: ['Not quite there', 'Check in once you’re at the brewery.'],
  already_checked_in: ['Already checked in', 'You’ve already checked in here today. Come back tomorrow for another one.'],
  mock_location: ['Location can’t be confirmed', 'Your phone says a location app is changing your position. Turn it off to check in.'],
  expired: ['Check-in expired', 'That check-in is more than 3 hours old. Tap Check in again.'],
  not_yet: ['Almost', 'A few more minutes and you’re in.'],
} as const;

/** Ask "Are you at X?" when a check-in is refused as too far, but only this far from the pin.
 *  Further than this, they're almost certainly not there yet. */
const PIN_ASK_MAX_M = 400;

/** A near-miss "too far" may mean the map pin is off (Brewlando, Dec 2026: the pin sat on the
 *  road, the taproom is set back). If they say they're there, file a pin report with their
 *  position for Aubrey to review. Returns false when it doesn't apply, so the caller shows its
 *  usual message instead. */
export function offerPinReport(
  venueId: string, venueName: string | undefined, distanceM: number | undefined,
  fix: { lat: number; lon: number; accuracy?: number | null },
): boolean {
  if (distanceM == null || distanceM > PIN_ASK_MAX_M) return false;
  const name = venueName || 'the brewery';
  Alert.alert(
    `Are you at ${name}?`,
    `Your phone puts you about ${miles(distanceM / 1609.34)} from where ${name} is on our map. `
      + 'If you’re there right now, we’ll check the map pin.',
    [
      { text: 'Not yet', style: 'cancel' },
      {
        text: 'I’m here',
        onPress: () => {
          reportPin(venueId, fix)
            .then(() => Alert.alert('Thanks', 'We’ll check the map pin. Tap Check in again later, once it’s fixed.'))
            .catch(() => Alert.alert('Couldn’t send that', 'Try again in a minute.'));
        },
      },
    ],
  );
  return true;
}
