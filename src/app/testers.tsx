import { useEffect, useState } from 'react';
import { Alert, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { addTestTester, removeTestTester, testTesters, type TestTester } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

/**
 * Staff: who can see your test brewery (Aubrey, Dec 15). Add someone's email and, once they're signed
 * in to Crackem with that email, they see the test brewery like you do and can play Liebation there.
 */
export default function Testers() {
  const theme = useTheme();
  const [list, setList] = useState<TestTester[] | null>(null);
  const [email, setEmail] = useState('');
  const [busy, setBusy] = useState(false);

  function load() {
    testTesters().then(setList).catch((e) => Alert.alert('Couldn’t load', e instanceof Error ? e.message : String(e)));
  }
  useEffect(load, []);

  async function add() {
    setBusy(true);
    try {
      const r = await addTestTester(email);
      if (!r.ok) {
        Alert.alert('Not added', r.reason === 'bad_email' ? 'That doesn’t look like an email address.' : 'Your list is full (200).');
        return;
      }
      setEmail('');
      load();
    } catch (e) {
      Alert.alert('Couldn’t add', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  function remove(em: string) {
    Alert.alert('Remove tester?', `${em} will stop seeing your test brewery.`, [
      { text: 'Cancel', style: 'cancel' },
      { text: 'Remove', style: 'destructive', onPress: () => removeTestTester(em).then(load)
        .catch((e) => Alert.alert('Couldn’t remove', e instanceof Error ? e.message : String(e))) },
    ]);
  }

  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement };

  return (
    <Screen tabs={false}>
      <Eyebrow>STAFF</Eyebrow>
      <Title>Test brewery testers</Title>
      <ThemedText themeColor="textSecondary">
        People signed in to Crackem with one of these emails see your test brewery and can play Liebation there.
        It works as soon as you add them; they may need to pull down to refresh.
      </ThemedText>
      <View style={{ gap: 6 }}>
        <ThemedText type="smallBold" nativeID="lbl-email">Email they sign in with</ThemedText>
        <TextInput accessibilityLabelledBy="lbl-email" style={input} value={email} onChangeText={setEmail}
          autoCapitalize="none" autoCorrect={false} keyboardType="email-address" textContentType="emailAddress"
          returnKeyType="done" onSubmitEditing={() => { if (email.trim()) add(); }}
          placeholder="name@example.com" placeholderTextColor={theme.textSecondary} />
      </View>
      <Button label={busy ? 'Adding…' : 'Add tester'} onPress={add} disabled={busy || !email.trim()} />
      {list === null ? null : list.length === 0 ? (
        <ThemedText themeColor="textSecondary">No testers yet.</ThemedText>
      ) : list.map((t) => (
        <Card key={t.email} style={{ alignItems: 'center' }}>
          <View style={{ flex: 1, gap: 2 }}>
            <ThemedText style={{ fontWeight: 700 }}>{t.email}</ThemedText>
            <ThemedText type="small" themeColor="textSecondary">
              {t.signed_up ? 'Has a Crackem account' : 'No Crackem account with this email yet'}
            </ThemedText>
          </View>
          <Button kind="quiet" label="Remove" onPress={() => remove(t.email)} />
        </Card>
      ))}
    </Screen>
  );
}
