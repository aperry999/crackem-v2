import * as Location from 'expo-location';
import { useEffect, useState } from 'react';

export type Coords = { lat: number; lon: number };

// Fallback when location is off: downtown Orlando (the launch market).
const ORLANDO: Coords = { lat: 28.5383, lon: -81.3792 };

export function useLocation() {
  const [coords, setCoords] = useState<Coords | null>(null);
  const [denied, setDenied] = useState(false);

  useEffect(() => {
    let live = true;
    (async () => {
      const { status } = await Location.requestForegroundPermissionsAsync();
      if (status !== 'granted') {
        if (live) {
          setDenied(true);
          setCoords(ORLANDO);
        }
        return;
      }
      const last = await Location.getLastKnownPositionAsync();
      if (last && live) setCoords({ lat: last.coords.latitude, lon: last.coords.longitude });
      const p = await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced });
      if (live) setCoords({ lat: p.coords.latitude, lon: p.coords.longitude });
    })().catch(() => live && setCoords(ORLANDO));
    return () => {
      live = false;
    };
  }, []);

  return { coords, denied };
}

/** A fresh, accurate reading for check-ins. mocked = Android says a fake-GPS app supplied it. */
export async function currentFix(): Promise<Coords & { mocked: boolean }> {
  const p = await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.High });
  return { lat: p.coords.latitude, lon: p.coords.longitude, mocked: Boolean(p.mocked) };
}

/** A quick reading for showing or hiding things (not for check-ins): recent cached fix if under
 *  2 minutes old, else a fresh balanced one. null when location is off. */
export async function quickFix(): Promise<Coords | null> {
  const { status } = await Location.getForegroundPermissionsAsync();
  if (status !== 'granted') return null;
  const last = await Location.getLastKnownPositionAsync({ maxAge: 120000 });
  const p = last ?? await Location.getCurrentPositionAsync({ accuracy: Location.Accuracy.Balanced });
  return { lat: p.coords.latitude, lon: p.coords.longitude };
}
