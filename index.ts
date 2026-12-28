// App entry (Aubrey, Dec 23). Background tasks load first, then Expo Router.
// When Android starts Crackem in the background (after a restart, or for a geofence event or
// the hourly run while the app isn't running), no screen loads, so src/app/_layout.tsx and
// everything it imports never run. The background tasks lived only behind _layout, so Expo's
// task handler was never set up and every event was dropped: "No task registered for key
// expo-task-manager" in the phone's log. Importing them here sets them up on every start.
import './src/lib/arrivals';

import 'expo-router/entry';
