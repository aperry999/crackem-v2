import { router } from 'expo-router';
import { useEffect, useState } from 'react';
import { Alert, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Screen, Title } from '@/components/ui';
import { adminSetSplash, splashInfo } from '@/lib/api';
import { useTheme } from '@/hooks/use-theme';

/** Staff: the opening screen's quotes (one per line) and an optional message that replaces them. */
export default function SplashAdmin() {
  const theme = useTheme();
  const [quotes, setQuotes] = useState('');
  const [message, setMessage] = useState('');
  const [count, setCount] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    splashInfo().then((i) => { setQuotes(i.quotes.join('\n')); setMessage(i.message ?? ''); setCount(i.breweries); })
      .catch((e) => Alert.alert('Couldn’t load', e instanceof Error ? e.message : String(e)));
  }, []);

  const list = quotes.split('\n').map((q) => q.trim()).filter(Boolean);
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement };

  async function save() {
    setBusy(true);
    try {
      await adminSetSplash(list, message);
      Alert.alert('Saved', 'People see it the next time they open the app (the time after for anyone who already had it open once today).');
      router.back();
    } catch (e) {
      Alert.alert('Couldn’t save', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Screen tabs={false}>
      <Eyebrow>STAFF</Eyebrow>
      <Title>Opening screen</Title>
      <ThemedText themeColor="textSecondary">
        Shows for about 3 seconds when the app starts: {count === null ? 'the' : count.toLocaleString()} craft venues on Crackem, then the next quote in this list.
      </ThemedText>
      <View style={{ gap: 6 }}>
        <ThemedText type="smallBold" nativeID="lbl-quotes">Quotes, one per line</ThemedText>
        <TextInput accessibilityLabelledBy="lbl-quotes" style={[input, { minHeight: 150, textAlignVertical: 'top' }]}
          multiline value={quotes} onChangeText={setQuotes} />
      </View>
      <View style={{ gap: 6 }}>
        <ThemedText type="smallBold" nativeID="lbl-msg">Message instead of a quote (optional)</ThemedText>
        <TextInput accessibilityLabelledBy="lbl-msg" style={[input, { minHeight: 80, textAlignVertical: 'top' }]}
          multiline value={message} onChangeText={setMessage}
          placeholder="e.g. Spin Day is back this Tuesday!" placeholderTextColor={theme.textSecondary} />
        <ThemedText type="small" themeColor="textSecondary">While this has text, everyone sees it instead of a quote. Clear it to go back to quotes.</ThemedText>
      </View>
      <Button label={busy ? 'Saving…' : 'Save'} onPress={save} disabled={busy || list.length === 0} />
      <Button kind="quiet" label="Cancel" onPress={() => router.back()} />
    </Screen>
  );
}
