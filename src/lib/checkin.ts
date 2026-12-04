// What to tell someone when a check-in doesn't go through.
export const CHECKIN_FAIL = {
  too_far: ['Not quite there', 'Check in once you’re at the brewery.'],
  already_checked_in: ['Already checked in', 'You’ve already checked in here today. Come back tomorrow for another one.'],
  mock_location: ['Location can’t be confirmed', 'Your phone says a location app is changing your position. Turn it off to check in.'],
  expired: ['Check-in expired', 'That check-in is more than 3 hours old. Tap Check in again.'],
  not_yet: ['Almost', 'A few more minutes and you’re in.'],
} as const;
