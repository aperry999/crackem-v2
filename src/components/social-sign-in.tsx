// Apple (iPhone) and Google buttons above the emailed code. Renders nothing until a switch is on.
import { Image } from 'expo-image';
import { useEffect, useState, type ComponentType } from 'react';
import { Alert, Pressable, StyleSheet, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { useColorScheme } from '@/hooks/use-color-scheme';
import { useTheme } from '@/hooks/use-theme';
import { signInWithApple, signInWithGoogle, socialOptions, type SocialOptions } from '@/lib/social-auth';

type AppleButtonProps = { buttonType: number; buttonStyle: number; cornerRadius: number; style: object; onPress: () => void };

export function SocialSignIn({ busy, setBusy }: { busy: boolean; setBusy: (b: boolean) => void }) {
  const theme = useTheme();
  const dark = useColorScheme() === 'dark';
  const [opts, setOpts] = useState<SocialOptions | null>(null);
  const [AppleButton, setAppleButton] = useState<{ C: ComponentType<AppleButtonProps>; type: number; light: number; darkStyle: number } | null>(null);

  useEffect(() => {
    let live = true;
    socialOptions().then(async (o) => {
      if (!live) return;
      setOpts(o);
      if (o.apple) {
        // Loaded only when the build has the native module (older builds would crash on import).
        const A = await import('expo-apple-authentication');
        if (live) setAppleButton({
          C: A.AppleAuthenticationButton as unknown as ComponentType<AppleButtonProps>,
          type: A.AppleAuthenticationButtonType.CONTINUE,
          light: A.AppleAuthenticationButtonStyle.BLACK,
          darkStyle: A.AppleAuthenticationButtonStyle.WHITE,
        });
      }
    }).catch(() => undefined);
    return () => { live = false; };
  }, []);

  if (!opts || (!opts.apple && !opts.google)) return null;

  async function run(f: () => Promise<boolean>) {
    if (busy) return;
    setBusy(true);
    try { await f(); } catch (e) { Alert.alert('Couldn’t sign you in', e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); }
  }

  return (
    <View style={{ gap: 12 }}>
      {opts.apple && AppleButton && (
        <AppleButton.C buttonType={AppleButton.type} buttonStyle={dark ? AppleButton.darkStyle : AppleButton.light}
          cornerRadius={26} style={styles.button} onPress={() => run(signInWithApple)} />
      )}
      {opts.google && (
        // Google's branding: their G on white, grey outline, "Continue with Google".
        <Pressable accessibilityRole="button" accessibilityLabel="Continue with Google" disabled={busy}
          onPress={() => run(signInWithGoogle)}
          style={({ pressed }) => [styles.button, styles.google, (pressed || busy) && { opacity: 0.7 }]}>
          <Image source={require('../../assets/images/google-g.png')} style={{ width: 20, height: 20 }} contentFit="contain" />
          <ThemedText style={styles.googleText}>Continue with Google</ThemedText>
        </Pressable>
      )}
      <View style={styles.or}>
        <View style={[styles.rule, { backgroundColor: theme.line }]} />
        <ThemedText type="small" themeColor="textSecondary">or use your email</ThemedText>
        <View style={[styles.rule, { backgroundColor: theme.line }]} />
      </View>
    </View>
  );
}

const styles = StyleSheet.create({
  button: { height: 52, width: '100%', borderRadius: 26 },
  google: { flexDirection: 'row', alignItems: 'center', justifyContent: 'center', gap: 10, backgroundColor: '#FFFFFF', borderWidth: 1, borderColor: '#747775' },
  googleText: { color: '#1F1F1F', fontSize: 16, fontWeight: 500 },
  or: { flexDirection: 'row', alignItems: 'center', gap: 10, marginTop: 4 },
  rule: { flex: 1, height: StyleSheet.hairlineWidth },
});
