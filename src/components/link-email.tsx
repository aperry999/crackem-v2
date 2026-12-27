// Apple "Hide My Email" accounts get an address like abc@privaterelay.appleid.com, which matches
// nothing from the old app or Stripe. This card lets them prove the email they used before (a code
// is emailed to it); the account's email then becomes that address, so history and Plus match.
import { useState } from 'react';
import { Alert, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button } from '@/components/ui';
import { useTheme } from '@/hooks/use-theme';
import { linkEmailFinish, linkEmailStart, type LinkResult } from '@/lib/social-auth';

const WHY: Record<Exclude<LinkResult, { ok: true }>['reason'], string> = {
  bad_email: 'That doesn’t look like an email address.',
  same: 'That’s already the email on this account.',
  in_use: 'That email already has its own Crackem account. To use it, sign out, then sign in with “Email me a code” using that email.',
  too_many: 'Too many tries. Please wait an hour and try again.',
  wrong: 'That code isn’t right. Check the latest email and try again.',
  expired: 'That code has expired. Send a new one.',
  not_set_up: 'Email isn’t set up yet. Please try again later.',
};

export function LinkEmail() {
  const theme = useTheme();
  const [email, setEmail] = useState('');
  const [code, setCode] = useState('');
  const [sent, setSent] = useState(false);
  const [busy, setBusy] = useState(false);
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 14, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement };

  async function run(f: () => Promise<void>) {
    setBusy(true);
    try { await f(); } catch (e) { Alert.alert('Something went wrong', e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); }
  }
  const fail = (r: LinkResult) => { if (!r.ok) Alert.alert('Couldn’t link that email', WHY[r.reason]); };

  return (
    <View style={{ gap: 10, padding: 14, borderWidth: 1, borderColor: theme.line, borderRadius: 16 }}>
      <ThemedText type="smallBold">Used Crackem before?</ThemedText>
      <ThemedText type="small" themeColor="textSecondary">
        You signed in with Apple’s Hide My Email. Add the email you used Crackem or Crackem Plus with, and your history and Plus come with you.
      </ThemedText>
      <TextInput accessibilityLabel="Email you used before" placeholder="Email you used before" placeholderTextColor={theme.textSecondary}
        style={input} value={email} onChangeText={setEmail} autoCapitalize="none" autoComplete="email" keyboardType="email-address" editable={!sent} />
      {sent && (
        <>
          <ThemedText type="small" themeColor="hop">Code sent to {email.trim()}. It can take a minute; check spam too.</ThemedText>
          <TextInput accessibilityLabel="Code" placeholder="Code" placeholderTextColor={theme.textSecondary} style={input}
            value={code} onChangeText={setCode} keyboardType="number-pad" autoComplete="one-time-code" maxLength={6} />
        </>
      )}
      <Button kind="quiet" disabled={busy} label={sent ? 'Link this email' : 'Email me a code'}
        onPress={() => run(async () => {
          if (!sent) { const r = await linkEmailStart(email.trim()); if (r.ok) setSent(true); else fail(r); }
          else {
            const r = await linkEmailFinish(code.trim());
            if (r.ok) Alert.alert('Email linked', `This account now uses ${email.trim()}.`);
            else { fail(r); if (r.reason === 'expired' || r.reason === 'too_many') { setSent(false); setCode(''); } }
          }
        })} />
    </View>
  );
}
