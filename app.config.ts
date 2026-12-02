import type { ConfigContext, ExpoConfig } from 'expo/config';

// Test builds (preview, development) get their own app ID and name so they install next to
// the store Crackem app instead of colliding with it. Production keeps the store IDs.
const variant = process.env.APP_VARIANT ?? 'production';
const suffix = variant === 'production' ? '' : `.${variant}`;
const label = { production: '', preview: ' (test)', development: ' (dev)' }[variant] ?? ` (${variant})`;

export default ({ config }: ConfigContext): ExpoConfig => ({
  ...(config as ExpoConfig),
  name: `${config.name}${label}`,
  scheme: variant === 'production' ? config.scheme : `crackem-${variant}`,
  ios: { ...config.ios, bundleIdentifier: `${config.ios?.bundleIdentifier}${suffix}` },
  android: { ...config.android, package: `${config.android?.package}${suffix}` },
  // Nearby map: Apple Maps on iOS (no key). Android draws Google's map and needs a Maps SDK
  // for Android key (EAS env GOOGLE_MAPS_ANDROID_KEY); only tiles are shown, nothing stored.
  plugins: [
    ...(config.plugins ?? []),
    ['react-native-maps', { androidGoogleMapsApiKey: process.env.GOOGLE_MAPS_ANDROID_KEY ?? '' }],
  ],
});
