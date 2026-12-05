import { Image } from 'expo-image';

// Bottle-cap badge art, drawn once and shipped as PNGs (assets/images/badges). The cap is the
// brand's frame: another brand swaps these files, not the code.
const EARNED: Record<string, number> = {
  scout: require('../../assets/images/badges/scout.png'),
  fact: require('../../assets/images/badges/fact.png'),
  heads: require('../../assets/images/badges/heads.png'),
  insider: require('../../assets/images/badges/insider.png'),
  explorer: require('../../assets/images/badges/explorer.png'),
  city: require('../../assets/images/badges/city.png'),
  road: require('../../assets/images/badges/road.png'),
  original: require('../../assets/images/badges/original.png'),
  spin: require('../../assets/images/badges/spin.png'),
};
const LOCKED: Record<string, number> = {
  scout: require('../../assets/images/badges/scout-locked.png'),
  fact: require('../../assets/images/badges/fact-locked.png'),
  heads: require('../../assets/images/badges/heads-locked.png'),
  insider: require('../../assets/images/badges/insider-locked.png'),
  explorer: require('../../assets/images/badges/explorer-locked.png'),
  city: require('../../assets/images/badges/city-locked.png'),
  road: require('../../assets/images/badges/road-locked.png'),
  original: require('../../assets/images/badges/original-locked.png'),
  spin: require('../../assets/images/badges/spin-locked.png'),
};

/** A badge's cap. Unknown keys (a badge added in the database later) fall back to the Explorer art. */
export function BadgeCap({ k, earned, size = 56 }: { k: string; earned: boolean; size?: number }) {
  const src = (earned ? EARNED : LOCKED)[k] ?? (earned ? EARNED.explorer : LOCKED.explorer);
  return <Image source={src} style={{ width: size, height: size }} contentFit="contain" accessibilityIgnoresInvertColors />;
}

export const ROMAN = ['I', 'II', 'III', 'IV', 'V'];
