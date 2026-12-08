// Opening splash, shown once per cold start (not when coming back from the background): the
// number of craft venues on Crackem and the next Crackem quote, or a staff message in its place.
// About 3 seconds, then it dissolves; a tap skips it.
// Trivia players see this week's and next week's trivia topics in place of the quote (Aubrey,
// Dec 8), and the splash stays up a little longer (4.5 s) so they can be read.
//
// It must never slow the app down, so it shows what was cached last time right away and refreshes
// the cache in the background for next time. First ever open: built-in quotes, count fades in.
import AsyncStorage from '@react-native-async-storage/async-storage';
import { Image } from 'expo-image';
import { useEffect, useState } from 'react';
import { Pressable, StyleSheet, View } from 'react-native';
import Animated, { FadeIn, runOnJS, useAnimatedStyle, useSharedValue, withTiming } from 'react-native-reanimated';

import { ThemedText } from '@/components/themed-text';
import { splashInfo, type SplashInfo } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

const CACHE = 'crackem.splash.v1';
const TURN = 'crackem.splash.turn';
const SHOW_MS = 3000;
const SHOW_TOPICS_MS = 4500;
const FADE_MS = 700;
const DEFAULT_QUOTES = [
  'Every city has a story. Some are on tap.',
  'Find what’s crackin’.',
  'New town, new taps.',
  'Drink local. Discover more.',
];

// The trivia week starts Monday 4 AM: pick this week's and next week's rows by the phone's clock.
function topics(rows: SplashInfo['trivia']) {
  if (!rows?.length) return null;
  const d = new Date(Date.now() - 4 * 3600000);
  const back = (d.getDay() + 6) % 7;
  const mon = new Date(d.getFullYear(), d.getMonth(), d.getDate() - back);
  const iso = (x: Date) => `${x.getFullYear()}-${String(x.getMonth() + 1).padStart(2, '0')}-${String(x.getDate()).padStart(2, '0')}`;
  const thisWeek = iso(mon);
  const nextWeek = iso(new Date(mon.getFullYear(), mon.getMonth(), mon.getDate() + 7));
  const now = rows.find((r) => r.week_of === thisWeek)?.theme ?? null;
  const next = rows.find((r) => r.week_of === nextWeek)?.theme ?? null;
  return now || next ? { now, next } : null;
}

const withCommas = (n: number) => String(Math.round(n)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');

export function SplashOverlay() {
  const theme = useTheme();
  const [gone, setGone] = useState(false);
  const [info, setInfo] = useState<SplashInfo | null>(null);
  const [turn, setTurn] = useState<number | null>(null);
  const opacity = useSharedValue(1);

  useEffect(() => {
    let alive = true;
    let timer = setTimeout(dismiss, SHOW_MS);
    Promise.all([AsyncStorage.getItem(CACHE), AsyncStorage.getItem(TURN)])
      .then(([c, t]) => {
        if (!alive) return;
        let cached: SplashInfo | null = null;
        try { if (c) { cached = JSON.parse(c); setInfo(cached); } } catch {}
        // Topics take a moment longer to read.
        if (topics(cached?.trivia) && !cached?.message?.trim()) {
          clearTimeout(timer);
          timer = setTimeout(dismiss, SHOW_TOPICS_MS);
        }
        const n = Number(t) || 0;
        setTurn(n);
        AsyncStorage.setItem(TURN, String(n + 1)).catch(() => {});
      })
      .catch(() => alive && setTurn(0));
    splashInfo()
      .then((fresh) => {
        AsyncStorage.setItem(CACHE, JSON.stringify(fresh)).catch(() => {});
        // Fill in the count on a first-ever open; otherwise keep what's on screen steady.
        if (alive) setInfo((cur) => cur ?? fresh);
      })
      .catch(() => {});
    return () => { alive = false; clearTimeout(timer); };
  }, []); // eslint-disable-line react-hooks/exhaustive-deps

  function dismiss() {
    opacity.value = withTiming(0, { duration: FADE_MS }, (done) => { if (done) runOnJS(setGone)(true); });
  }
  const style = useAnimatedStyle(() => ({ opacity: opacity.value }));

  if (gone) return null;
  const quotes = info?.quotes?.length ? info.quotes : DEFAULT_QUOTES;
  const message = info?.message?.trim() || null;
  const quote = turn === null ? null : quotes[turn % quotes.length];
  const trivia = topics(info?.trivia);

  return (
    <Animated.View style={[StyleSheet.absoluteFill, { backgroundColor: theme.background, zIndex: 1000 }, style]}>
      <Pressable style={styles.fill} onPress={dismiss} accessibilityRole="button" accessibilityLabel="Skip">
        <Image source={require('../../assets/images/logo.png')} style={styles.logo} contentFit="contain" />
        <View style={styles.count}>
          {info ? (
            <Animated.View entering={FadeIn.duration(400)} style={{ alignItems: 'center' }}>
              <ThemedText style={{ fontSize: 44, lineHeight: 52, fontWeight: 800, color: theme.amberInk, fontVariant: ['tabular-nums'] }}>
                {withCommas(info.breweries)}
              </ThemedText>
              <ThemedText themeColor="textSecondary" style={{ fontSize: 17 }}>craft venues on Crackem</ThemedText>
            </Animated.View>
          ) : null}
        </View>
        {message ? (
          <ThemedText style={[styles.line, { fontWeight: 600 }]}>{message}</ThemedText>
        ) : trivia ? (
          <Animated.View entering={FadeIn.duration(400)} style={{ alignItems: 'center', gap: 10 }}>
            <ThemedText themeColor="textSecondary" style={{ fontSize: 13, letterSpacing: 1, fontWeight: 700 }}>🧠 TRIVIA TOPICS</ThemedText>
            {trivia.now && (
              <View style={{ alignItems: 'center' }}>
                <ThemedText themeColor="textSecondary" style={{ fontSize: 15 }}>This week</ThemedText>
                <ThemedText style={[styles.line, { fontWeight: 800 }]}>{trivia.now}</ThemedText>
              </View>
            )}
            {trivia.next && (
              <View style={{ alignItems: 'center' }}>
                <ThemedText themeColor="textSecondary" style={{ fontSize: 15 }}>Next week</ThemedText>
                <ThemedText style={[styles.line, { fontWeight: 700 }]}>{trivia.next}</ThemedText>
              </View>
            )}
          </Animated.View>
        ) : quote ? (
          <ThemedText style={[styles.line, { fontStyle: 'italic' }]}>“{quote}”</ThemedText>
        ) : null}
      </Pressable>
    </Animated.View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1, alignItems: 'center', justifyContent: 'center', paddingHorizontal: 32, gap: 28 },
  logo: { width: 260, height: 106 },
  count: { minHeight: 80, justifyContent: 'center' },
  line: { fontSize: 20, lineHeight: 28, textAlign: 'center', maxWidth: 340 },
});
