import { ThemedText } from '@/components/themed-text';
import type { Coords } from '@/lib/use-location';

/** No map on the web preview; the app has one. */
export function NearbyMap(_: { coords: Coords }) {
  return <ThemedText themeColor="textSecondary">The map is in the app.</ThemedText>;
}
