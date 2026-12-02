import { router, useLocalSearchParams } from 'expo-router';
import { useState } from 'react';
import { Alert, Pressable, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Screen, Title } from '@/components/ui';
import { suggestUpdate, type SuggestKind } from '@/lib/api';
import { useSession } from '@/lib/use-session';
import { useTheme } from '@/hooks/use-theme';

type Choice = { kind: SuggestKind; label: string };

const CHOICES: Choice[] = [
  { kind: 'hours_right', label: 'The hours shown are right' },
  { kind: 'hours_wrong', label: 'The hours are wrong' },
  { kind: 'dogs', label: 'Dogs: are they allowed?' },
  { kind: 'kids', label: 'Kids: are they allowed?' },
  { kind: 'closed', label: 'It’s closed for good' },
  { kind: 'location_wrong', label: 'The address or map pin is wrong' },
  { kind: 'other', label: 'Something else' },
];

const DOGS: [string, string][] = [['welcome', 'Welcome inside'], ['patio_only', 'Patio only'], ['not_allowed', 'Not allowed']];
const KIDS: [string, string][] = [
  ['welcome', 'Welcome all day'], ['until 17:00', 'Until 5 pm'], ['until 18:00', 'Until 6 pm'], ['until 19:00', 'Until 7 pm'],
  ['until 20:00', 'Until 8 pm'], ['until 21:00', 'Until 9 pm'], ['adults_only', '21+ only'],
];

const NOTE_PROMPT: Partial<Record<SuggestKind, string>> = {
  hours_wrong: 'What are the right hours? (e.g. Mon–Thu 3–10, Fri–Sat noon–midnight)',
  location_wrong: 'What’s wrong, and where is it really?',
  other: 'What should we fix?',
};

const THANKS = {
  applied: 'Thanks! That’s on the page now.',
  hidden: 'Thanks. Two people have said it’s closed, so it’s off the list.',
  digest: 'Thanks! We’ll check it and update the page.',
} as const;

export default function SuggestScreen() {
  const { id, name, hasHours } = useLocalSearchParams<{ id: string; name: string; hasHours?: string }>();
  const { session } = useSession();
  const theme = useTheme();
  const [kind, setKind] = useState<SuggestKind | null>(null);
  const [value, setValue] = useState<string | null>(null);
  const [note, setNote] = useState('');
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState<string | null>(null);

  const choices = CHOICES.filter((c) => c.kind !== 'hours_right' || hasHours === '1');
  const needsValue = kind === 'dogs' || kind === 'kids';
  const prompt = kind ? NOTE_PROMPT[kind] : undefined;
  const ready = kind && (!needsValue || value) && (!prompt || note.trim().length >= 3);

  async function send() {
    if (!kind) return;
    setBusy(true);
    try {
      const r = await suggestUpdate(id, kind, value, note);
      if (!r.ok) {
        Alert.alert('That’s a lot of updates', 'You’ve sent a lot today. Try again tomorrow.');
        return;
      }
      setDone(THANKS[r.outcome ?? 'digest']);
    } catch (e) {
      Alert.alert('Couldn’t send that', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  const back = (
    <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
      <ThemedText themeColor="amberInk">‹ Back</ThemedText>
    </Pressable>
  );

  if (!session) {
    return (
      <Screen tabs={false}>
        {back}
        <Title>Suggest an update</Title>
        <ThemedText>Sign in on the You tab to send updates. It keeps the info honest.</ThemedText>
        <Button label="Go to sign in" onPress={() => router.push('/you')} />
      </Screen>
    );
  }
  if (done) {
    return (
      <Screen tabs={false}>
        {back}
        <Title>Thank you</Title>
        <ThemedText>{done}</ThemedText>
        <Button label="Done" onPress={() => router.back()} />
      </Screen>
    );
  }

  const chip = (selected: boolean) => ({
    minHeight: 44, paddingHorizontal: 14, borderRadius: 22, justifyContent: 'center' as const,
    backgroundColor: selected ? theme.amber : theme.backgroundSelected,
  });
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 14, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement, minHeight: 88, textAlignVertical: 'top' as const };

  return (
    <Screen tabs={false}>
      {back}
      <View style={{ gap: 4 }}>
        <Eyebrow>SUGGEST AN UPDATE</Eyebrow>
        <Title>{name}</Title>
        <ThemedText themeColor="textSecondary">What did you notice?</ThemedText>
      </View>
      <View accessibilityRole="radiogroup" style={{ gap: 8 }}>
        {choices.map((c) => (
          <Pressable key={c.kind} accessibilityRole="radio" accessibilityState={{ selected: kind === c.kind }}
            onPress={() => { setKind(c.kind); setValue(null); }}
            style={{
              minHeight: 52, paddingHorizontal: 16, borderRadius: 14, justifyContent: 'center', borderWidth: 1,
              borderColor: kind === c.kind ? theme.amber : theme.line,
              backgroundColor: kind === c.kind ? theme.backgroundSelected : 'transparent',
            }}>
            <ThemedText style={{ fontWeight: kind === c.kind ? 700 : 400 }}>{c.label}</ThemedText>
          </Pressable>
        ))}
      </View>
      {needsValue && (
        <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 8 }}>
          {(kind === 'dogs' ? DOGS : KIDS).map(([v, label]) => (
            <Pressable key={v} accessibilityRole="radio" accessibilityState={{ selected: value === v }} onPress={() => setValue(v)} style={chip(value === v)}>
              <ThemedText type="smallBold">{label}</ThemedText>
            </Pressable>
          ))}
        </View>
      )}
      {prompt && (
        <View style={{ gap: 6 }}>
          <ThemedText nativeID="note-label" type="small">{prompt}</ThemedText>
          <TextInput accessibilityLabelledBy="note-label" style={input} value={note} onChangeText={setNote} multiline maxLength={500} />
        </View>
      )}
      <Button label={busy ? 'Sending…' : 'Send'} onPress={send} disabled={!ready || busy} />
    </Screen>
  );
}
