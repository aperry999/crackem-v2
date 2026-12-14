// A Don't Crack player's face: their join selfie in a round frame, or their initials when they
// skipped (or staff hid it). The frame is drawn here, never baked into the stored photo.
import { Image } from 'expo-image';
import { View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { useTheme } from '@/hooks/use-theme';

export function initials(name: string) {
  return name.split(/\s+/).filter((w) => /^[a-z0-9]/i.test(w)).slice(0, 2).map((w) => w[0]!.toUpperCase()).join('') || '?';
}

export function DcAvatar({ name, url, size = 36, ring }: { name: string; url: string | null; size?: number; ring?: string }) {
  const theme = useTheme();
  const box = { width: size, height: size, borderRadius: size / 2, borderWidth: Math.max(2, size / 18), borderColor: ring ?? theme.amber, overflow: 'hidden' as const };
  if (url) {
    return <Image source={{ uri: url }} accessibilityLabel={`Photo of ${name}`} cachePolicy="memory" style={box} />;
  }
  return (
    <View accessibilityLabel={name} style={[box, { backgroundColor: theme.backgroundElement, alignItems: 'center', justifyContent: 'center' }]}>
      <ThemedText style={{ fontWeight: 800, fontSize: size * 0.38, lineHeight: size * 0.46 }}>{initials(name)}</ThemedText>
    </View>
  );
}

/** A row of small faces (who wrote a lie, who fell for it). */
export function DcFaces({ names, keys, photo, size = 30 }: {
  names: string[]; keys?: (string | null)[]; photo: (k: string | null | undefined) => string | null; size?: number;
}) {
  if (!names.length) return null;
  return (
    <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
      {names.map((n, i) => <DcAvatar key={`${n}-${i}`} name={n} url={photo(keys?.[i])} size={size} />)}
    </View>
  );
}
