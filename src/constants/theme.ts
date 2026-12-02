/**
 * Below are the colors that are used in the app. The colors are defined in the light and dark mode.
 * There are many other ways to style your app. For example, [Nativewind](https://www.nativewind.dev/), [Tamagui](https://tamagui.dev/), [unistyles](https://unistyl.es/), etc.
 */

import '@/global.css';

import { Platform } from 'react-native';

// Crackem brand colors, from the logo: bottle-cap gold #e0a91e and Crackem burgundy #930c43.
// amber = the gold (buttons, highlights); amberInk = burgundy text and links (light mode).
export const Colors = {
  light: {
    text: '#1f1a14',
    background: '#f7f5ef',
    backgroundElement: '#ffffff',
    backgroundSelected: '#f4e7c9',
    textSecondary: '#6b6256',
    line: '#e2dccf',
    amber: '#e0a91e',
    amberInk: '#930c43',
    brand: '#930c43',
    hop: '#4f7a2a',
    warn: '#b4471f',
    open: '#2e8b3d',
    closed: '#c62828',
  },
  dark: {
    text: '#f2ebdf',
    background: '#17130f',
    backgroundElement: '#211b15',
    backgroundSelected: '#33202a',
    textSecondary: '#a89c8a',
    line: '#3a3128',
    amber: '#e0a91e',
    amberInk: '#f28db3',
    brand: '#c2185b',
    hop: '#8fbf5a',
    warn: '#ef7a52',
    open: '#5cc96b',
    closed: '#ef5350',
  },
} as const;

export type ThemeColor = keyof typeof Colors.light & keyof typeof Colors.dark;

export const Fonts = Platform.select({
  ios: {
    /** iOS `UIFontDescriptorSystemDesignDefault` */
    sans: 'system-ui',
    /** iOS `UIFontDescriptorSystemDesignSerif` */
    serif: 'ui-serif',
    /** iOS `UIFontDescriptorSystemDesignRounded` */
    rounded: 'ui-rounded',
    /** iOS `UIFontDescriptorSystemDesignMonospaced` */
    mono: 'ui-monospace',
  },
  default: {
    sans: 'normal',
    serif: 'serif',
    rounded: 'normal',
    mono: 'monospace',
  },
  web: {
    sans: 'var(--font-display)',
    serif: 'var(--font-serif)',
    rounded: 'var(--font-rounded)',
    mono: 'var(--font-mono)',
  },
});

export const Spacing = {
  half: 2,
  one: 4,
  two: 8,
  three: 16,
  four: 24,
  five: 32,
  six: 64,
} as const;

export const BottomTabInset = Platform.select({ ios: 50, android: 80 }) ?? 0;
export const MaxContentWidth = 800;
