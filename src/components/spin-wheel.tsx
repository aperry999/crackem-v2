import { View } from 'react-native';
import Animated, { type SharedValue, useAnimatedStyle } from 'react-native-reanimated';

import { ThemedText } from '@/components/themed-text';

const COLORS = ['#930c43', '#e0a91e', '#2e8b3d', '#c2185b', '#4f7a2a', '#b4471f', '#6a1b9a', '#1f6f8b'];

/**
 * A prize wheel drawn with plain views (no SVG, so it works in current app builds): each slice is
 * a triangle from the centre, clipped round by the circle. Slice i is centred at i * (360 / n)
 * degrees clockwise from the top pointer.
 */
export function SpinWheel({ labels, rotation, size = 300 }: { labels: string[]; rotation: SharedValue<number>; size?: number }) {
  const n = labels.length;
  const r = size / 2;
  const step = 360 / n;
  const half = r * Math.tan((Math.PI * step) / 360) + 1;   // half the slice's outer width (+1 hides seams)
  const spin = useAnimatedStyle(() => ({ transform: [{ rotate: `${rotation.value}deg` }] }));
  return (
    <View style={{ width: size, height: size + 18, alignItems: 'center' }}>
      <Animated.View style={[{ width: size, height: size, borderRadius: r, overflow: 'hidden', marginTop: 18,
        borderWidth: 6, borderColor: '#1f1a14', backgroundColor: '#1f1a14' }, spin]}>
        {labels.map((label, i) => (
          <View key={`s${i}`} pointerEvents="none" style={{ position: 'absolute', left: -6, top: -6, width: size, height: size,
            transform: [{ rotate: `${i * step}deg` }] }}>
            <View style={{ position: 'absolute', top: 0, left: r - half, width: 0, height: 0,
              borderTopWidth: r, borderTopColor: COLORS[i % COLORS.length],
              borderLeftWidth: half, borderLeftColor: 'transparent', borderRightWidth: half, borderRightColor: 'transparent' }} />
          </View>
        ))}
        {labels.map((label, i) => (
          <View key={`l${i}`} pointerEvents="none" style={{ position: 'absolute', left: -6, top: -6, width: size, height: size,
            alignItems: 'center', transform: [{ rotate: `${i * step}deg` }] }}>
            <ThemedText numberOfLines={2} style={{ marginTop: r * 0.12, width: Math.min(2 * half * 0.6, r * 0.7), textAlign: 'center',
              color: COLORS[i % COLORS.length] === '#e0a91e' ? '#1f1a14' : '#fff', fontWeight: 800, fontSize: n > 6 ? 12 : 14, lineHeight: n > 6 ? 14 : 17 }}>
              {label}
            </ThemedText>
          </View>
        ))}
        <View style={{ position: 'absolute', left: r - 6 - 22, top: r - 6 - 22, width: 44, height: 44, borderRadius: 22,
          backgroundColor: '#f7f5ef', borderWidth: 4, borderColor: '#1f1a14' }} />
      </Animated.View>
      {/* The pointer at the top. */}
      <View style={{ position: 'absolute', top: 0, width: 0, height: 0, borderTopWidth: 30, borderTopColor: '#1f1a14',
        borderLeftWidth: 14, borderLeftColor: 'transparent', borderRightWidth: 14, borderRightColor: 'transparent' }} />
    </View>
  );
}
