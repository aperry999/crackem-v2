import { DarkTheme, DefaultTheme, Stack, ThemeProvider } from 'expo-router';
import * as SplashScreen from 'expo-splash-screen';
import { useEffect } from 'react';
import { AppState, useColorScheme } from 'react-native';

import { refreshRegions } from '@/lib/arrivals';
import '@/lib/reminders';

SplashScreen.preventAutoHideAsync();

export default function RootLayout() {
  const colorScheme = useColorScheme();
  useEffect(() => {
    SplashScreen.hideAsync();
    refreshRegions().catch(() => {});
    const sub = AppState.addEventListener('change', (s) => s === 'active' && refreshRegions().catch(() => {}));
    return () => sub.remove();
  }, []);
  return (
    <ThemeProvider value={colorScheme === 'dark' ? DarkTheme : DefaultTheme}>
      <Stack screenOptions={{ headerShown: false }}>
        <Stack.Screen name="(tabs)" />
        <Stack.Screen name="venue/[id]" />
        <Stack.Screen name="checking-in" options={{ presentation: 'modal' }} />
        <Stack.Screen name="checked-in" options={{ presentation: 'modal' }} />
      </Stack>
    </ThemeProvider>
  );
}
