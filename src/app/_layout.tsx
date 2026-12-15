import { DarkTheme, DefaultTheme, Stack, ThemeProvider, useSegments } from 'expo-router';
import * as SplashScreen from 'expo-splash-screen';
import { useEffect } from 'react';
import { AppState, useColorScheme } from 'react-native';

import { SplashOverlay } from '@/components/splash-overlay';
import { refreshRegions } from '@/lib/arrivals';
import '@/lib/reminders';
import { startUsageTracking, trackScreen } from '@/lib/usage';

SplashScreen.preventAutoHideAsync();

export default function RootLayout() {
  const colorScheme = useColorScheme();
  const segments = useSegments();
  const screen = segments.filter((x) => !x.startsWith('(')).join('/') || 'index';
  useEffect(() => startUsageTracking(), []);
  useEffect(() => { trackScreen(screen); }, [screen]);
  useEffect(() => {
    SplashScreen.hideAsync();
    const t = setTimeout(() => refreshRegions().catch(() => {}), 3000);
    const sub = AppState.addEventListener('change', (s) => s === 'active' && refreshRegions().catch(() => {}));
    return () => { clearTimeout(t); sub.remove(); };
  }, []);
  return (
    <ThemeProvider value={colorScheme === 'dark' ? DarkTheme : DefaultTheme}>
      <Stack screenOptions={{ headerShown: false }}>
        <Stack.Screen name="(tabs)" />
        <Stack.Screen name="venue/[id]" />
        <Stack.Screen name="suggest/[id]" />
        <Stack.Screen name="add-venue" />
        <Stack.Screen name="edit/[id]" />
        <Stack.Screen name="plus" />
        <Stack.Screen name="year" />
        <Stack.Screen name="badges" />
        <Stack.Screen name="spin" options={{ gestureEnabled: false }} />
        <Stack.Screen name="redeem" options={{ gestureEnabled: false }} />
        <Stack.Screen name="checking-in" options={{ presentation: 'modal' }} />
        <Stack.Screen name="checked-in" options={{ presentation: 'modal' }} />
        <Stack.Screen name="splash-admin" />
        <Stack.Screen name="testers" />
        <Stack.Screen name="trivia-admin" />
        <Stack.Screen name="trivia-activity" />
        <Stack.Screen name="offhours" />
        <Stack.Screen name="trivia" options={{ gestureEnabled: false }} />
        <Stack.Screen name="trivia-board" />
        <Stack.Screen name="crackit" options={{ gestureEnabled: false }} />
        <Stack.Screen name="dontcrack" />
        <Stack.Screen name="dc-admin" />
        <Stack.Screen name="dc-pool" />
        <Stack.Screen name="dc-league" />
        <Stack.Screen name="dc-promos" />
      </Stack>
      <SplashOverlay />
    </ThemeProvider>
  );
}
