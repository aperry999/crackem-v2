import { Image } from 'expo-image';
import { router, type Href } from 'expo-router';
import { useEffect, useRef, useState, type ReactNode } from 'react';
import {
  Keyboard, KeyboardAvoidingView, Platform, Pressable, ScrollView, StyleSheet, TextInput, View, type ScrollViewInstance, type ScrollViewProps, type ViewStyle,
} from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { ThemedText } from '@/components/themed-text';
import { BottomTabInset, Fonts, MaxContentWidth } from '@/constants/theme';
import type { Tier } from '@/lib/api';
import { TIER_LABEL } from '@/lib/format';
import { useTheme } from '@/hooks/use-theme';

// Every screen scrolls inside this. When the keyboard opens, the screen shrinks above it and the
// box being typed in scrolls into view (Aubrey, Dec 11: the keyboard was covering input boxes).
export function Screen({ children, tabs = true, refreshControl }: {
  children: ReactNode; tabs?: boolean; refreshControl?: ScrollViewProps['refreshControl'];
}) {
  const theme = useTheme();
  const insets = useSafeAreaInsets();
  const scroll = useRef<ScrollViewInstance>(null);
  const [kb, setKb] = useState(false);

  useEffect(() => {
    const show = Keyboard.addListener(Platform.OS === 'ios' ? 'keyboardWillShow' : 'keyboardDidShow', () => {
      setKb(true);
      // After the layout settles, bring the focused box (its bottom, for tall boxes) into view.
      setTimeout(() => {
        const input = TextInput.State.currentlyFocusedInput?.();
        const sv = scroll.current;
        if (!input || !sv) return;
        const node = sv.getInnerViewNode?.() ?? sv;
        try {
          input.measureLayout(node as never, (_x: number, y: number, _w: number, h: number) => {
            sv.scrollTo({ y: Math.max(0, y + h - 220), animated: true });
          }, () => {});
        } catch {}
      }, Platform.OS === 'ios' ? 350 : 120);
    });
    const hide = Keyboard.addListener(Platform.OS === 'ios' ? 'keyboardWillHide' : 'keyboardDidHide', () => setKb(false));
    return () => { show.remove(); hide.remove(); };
  }, []);

  return (
    <KeyboardAvoidingView style={{ flex: 1, backgroundColor: theme.background }} behavior="padding">
      <ScrollView
        ref={scroll}
        refreshControl={refreshControl}
        keyboardShouldPersistTaps="handled"
        keyboardDismissMode="on-drag"
        style={{ flex: 1, backgroundColor: theme.background }}
        contentContainerStyle={{
          paddingTop: insets.top + 16,
          // While typing, the tab bar is hidden under the keyboard, so leave just a little room.
          paddingBottom: kb ? 24 : insets.bottom + (tabs ? BottomTabInset : 0) + 24,
          paddingHorizontal: 18,
          gap: 18,
          width: '100%',
          maxWidth: MaxContentWidth,
          alignSelf: 'center',
        }}>
        {children}
      </ScrollView>
    </KeyboardAvoidingView>
  );
}

/** `label` is what screen readers say instead (e.g. the plain spelling of a dot word). */
export function Eyebrow({ children, label }: { children: ReactNode; label?: string }) {
  return (
    <ThemedText themeColor="amberInk" style={styles.eyebrow} accessibilityLabel={label}>
      {children}
    </ThemedText>
  );
}

export function Title({ children, label }: { children: ReactNode; label?: string }) {
  return <ThemedText style={styles.title} accessibilityLabel={label} accessibilityRole="header">{children}</ThemedText>;
}

export function Heading({ children, label }: { children: ReactNode; label?: string }) {
  return <ThemedText style={styles.heading} accessibilityLabel={label}>{children}</ThemedText>;
}

// Every other card in a list gets the tinted background (alt) so neighbouring cards don't blur
// together. The pressable navigates itself: expo-router's <Link asChild> drops a function style
// on Android, which left cards with no background, border or padding.
export function Card({ href, children, style, alt }: {
  href?: Href; children: ReactNode; style?: ViewStyle; alt?: boolean;
}) {
  const theme = useTheme();
  const box = [styles.card, {
    backgroundColor: alt ? theme.backgroundSelected : theme.backgroundElement, borderColor: theme.line,
  }, style];
  if (!href) return <View style={box}>{children}</View>;
  return (
    <Pressable
      accessibilityRole="link"
      onPress={() => router.push(href)}
      style={({ pressed }) => [box, pressed && { borderColor: theme.amber }]}>
      {children}
    </Pressable>
  );
}

const STORAGE = `${process.env.EXPO_PUBLIC_SUPABASE_URL ?? ''}/storage/v1/object/public/logos`;

// Brewery logo from the logos bucket (pipeline/venue_logos.py), else the name's initials.
export function VenueLogo({ id, name, size = 44 }: { id: string; name: string; size?: number }) {
  const theme = useTheme();
  const [failed, setFailed] = useState(false);
  const tile = { width: size, height: size, borderRadius: size * 0.22, overflow: 'hidden' as const };
  if (failed) {
    const initials = name.replace(/^the\s+/i, '').split(/\s+/).filter((w) => /^[a-z0-9]/i.test(w))
      .slice(0, 2).map((w) => w[0]!.toUpperCase()).join('');
    return (
      <View style={[tile, { backgroundColor: theme.amber, alignItems: 'center', justifyContent: 'center' }]}>
        <ThemedText style={{ fontWeight: 800, fontSize: size * 0.36, lineHeight: size * 0.44, color: '#1f1a14' }}>{initials}</ThemedText>
      </View>
    );
  }
  return (
    <Image
      source={{ uri: `${STORAGE}/${id}.png` }}
      accessibilityIgnoresInvertColors
      cachePolicy="disk"
      onError={() => setFailed(true)}
      style={[tile, { backgroundColor: '#ffffff', borderWidth: 1, borderColor: theme.line }]}
    />
  );
}

/** Only breweries that run their own page get a badge. Listed/Connected stay in the data
 *  (how we collect their events) but aren't shown: they mean nothing to a customer. */
export function TierBadge({ tier }: { tier: Tier }) {
  if (tier !== 'verified') return null;
  return (
    <View style={[styles.badge, { backgroundColor: '#8fbf5a' }]}>
      <ThemedText style={[styles.badgeText, { color: '#1f1a14' }]}>{TIER_LABEL[tier]}</ThemedText>
    </View>
  );
}

export function Button({ label, onPress, kind = 'primary', disabled }: {
  label: string; onPress: () => void; kind?: 'primary' | 'quiet'; disabled?: boolean;
}) {
  const theme = useTheme();
  const primary = kind === 'primary';
  return (
    <Pressable
      accessibilityRole="button"
      disabled={disabled}
      onPress={onPress}
      style={({ pressed }) => [
        styles.button,
        primary ? { backgroundColor: theme.amber } : { borderWidth: 1, borderColor: theme.line },
        (pressed || disabled) && { opacity: 0.6 },
      ]}>
      <ThemedText style={[styles.buttonText, primary && { color: '#1f1a14' }]}>{label}</ThemedText>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  eyebrow: { fontFamily: Fonts.mono, fontSize: 12, lineHeight: 16, letterSpacing: 0.5 },
  title: { fontSize: 40, lineHeight: 44, fontWeight: 800 },
  heading: { fontSize: 17, lineHeight: 22, fontWeight: 700 },
  card: { flexDirection: 'row', gap: 12, padding: 14, borderWidth: 1, borderRadius: 16 },
  badge: { alignSelf: 'flex-start', paddingHorizontal: 6, paddingVertical: 2, borderRadius: 5 },
  badgeText: { fontFamily: Fonts.mono, fontSize: 10.5, lineHeight: 14, letterSpacing: 0.5 },
  button: { minHeight: 52, borderRadius: 26, alignItems: 'center', justifyContent: 'center', paddingHorizontal: 20 },
  buttonText: { fontSize: 16, fontWeight: 700 },
});
