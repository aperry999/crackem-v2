// Liebation display words (Aubrey, Dec 15): lie·bation, lie·brary, lie·derboard, lie·nup, with the
// centred dot in amber. Display only (titles, logos); body text uses the plain spelling. Screen
// readers get the plain spelling, so they don't read out "dot".
import { Text, type TextStyle, type StyleProp } from 'react-native';

import { ThemedText } from '@/components/themed-text';

export const DOT_AMBER = '#E0952B';
export const PLAIN: Record<string, string> = {
  'lie·bation': 'Liebation', 'lie·brary': 'Liebrary', 'lie·derboard': 'Liederboard', 'lie·nup': 'Lienup',
};
export type DotWordKey = keyof typeof PLAIN;

/** The word with an amber dot, as nested text (use inside another ThemedText). */
export function Dot({ w }: { w: DotWordKey }) {
  const [a, b] = w.split('·');
  return <>{a}<Text style={{ color: DOT_AMBER }}>·</Text>{b}</>;
}

/** A display word on its own, e.g. a screen title. `before`/`after` add plain text around it. */
export function DotWord({ w, before = '', after = '', style, type }: {
  w: DotWordKey; before?: string; after?: string; style?: StyleProp<TextStyle>;
  type?: 'default' | 'title' | 'small' | 'smallBold' | 'subtitle' | 'link' | 'code';
}) {
  return (
    <ThemedText accessibilityLabel={`${before}${PLAIN[w]}${after}`} style={style} type={type}>
      {before}<Dot w={w} />{after}
    </ThemedText>
  );
}
