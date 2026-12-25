// Google sign-in returns to crackem://auth-callback. On iPhone the browser sheet hands the link
// straight back; on Android the link can also open this screen, which finishes the sign-in and
// goes back to where the person was.
import * as Linking from 'expo-linking';
import { router } from 'expo-router';
import { useEffect } from 'react';
import { ActivityIndicator, View } from 'react-native';

import { sessionFromUrl } from '@/lib/social-auth';

export default function AuthCallback() {
  const url = Linking.useLinkingURL();
  useEffect(() => {
    let done = false;
    const leave = () => {
      if (done) return;
      done = true;
      if (router.canGoBack()) router.back(); else router.replace('/you');
    };
    const t = setTimeout(leave, 4000);
    if (url) sessionFromUrl(url).catch(() => undefined).finally(leave);
    return () => clearTimeout(t);
  }, [url]);
  return (
    <View style={{ flex: 1, alignItems: 'center', justifyContent: 'center' }}>
      <ActivityIndicator />
    </View>
  );
}
