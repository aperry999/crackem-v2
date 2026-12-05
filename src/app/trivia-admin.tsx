// Staff: load trivia questions by pasting rows from the question bank Sheet. Only rows marked
// Live are added; rows marked Retired come out of the pool. The Sunday-night load does the same.
import { router } from 'expo-router';
import { useState } from 'react';
import { Alert, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Screen, Title } from '@/components/ui';
import { triviaLoadQuestions, triviaLoadThemes } from '@/lib/api';
import { isThemeSheet, parseThemeSheet, parseTriviaSheet } from '@/lib/trivia-csv';
import { useTheme } from '@/hooks/use-theme';

export default function TriviaAdmin() {
  const theme = useTheme();
  const [text, setText] = useState('');
  const [busy, setBusy] = useState(false);
  const themes = text.trim() && isThemeSheet(text) ? parseThemeSheet(text) : null;
  const parsed = text.trim() && !themes ? parseTriviaSheet(text) : null;
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 15, color: theme.text, backgroundColor: theme.backgroundElement };

  async function load() {
    if (!parsed && !themes) return;
    setBusy(true);
    try {
      if (themes) {
        const r = await triviaLoadThemes(themes.rows);
        Alert.alert(`Loaded ${r.loaded} week${r.loaded === 1 ? '' : 's'} of themes`, 'A blank theme clears that week.');
        setText('');
        return;
      }
      if (!parsed) return;
      const r = await triviaLoadQuestions(parsed.rows);
      const weeks = Object.entries(r.weeks ?? {}).map(([w, n]) => `Week of ${w}: ${n} questions in the pool`).join('\n');
      Alert.alert(`Loaded ${r.loaded}`, weeks || 'Done.');
      setText('');
    } catch (e) {
      Alert.alert('Couldn’t load', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Screen tabs={false}>
      <Eyebrow>STAFF</Eyebrow>
      <Title>Trivia questions</Title>
      <ThemedText themeColor="textSecondary">
        Questions load from the question bank every Sunday night. To load now, copy the rows from the Sheet, header
        row included, and paste them here. Only rows marked Live go in. Rows marked Retired come out of the pool.
        A week needs at least 10 Live questions to play. Paste the Themes tab here the same way to set weekly themes.
      </ThemedText>
      <View style={{ gap: 6 }}>
        <ThemedText type="smallBold" nativeID="lbl-rows">Rows from the Sheet</ThemedText>
        <TextInput accessibilityLabelledBy="lbl-rows" style={[input, { minHeight: 180, textAlignVertical: 'top' }]}
          multiline value={text} onChangeText={setText} autoCapitalize="none" autoCorrect={false}
          placeholder="Week of, Category, Question, Correct answer, Wrong answer 1…" placeholderTextColor={theme.textSecondary} />
      </View>
      {themes && (
        <View style={{ gap: 4 }}>
          <ThemedText type="smallBold">{themes.rows.length} weeks of themes ready</ThemedText>
          {themes.problems.slice(0, 8).map((p) => <ThemedText key={p} type="small" style={{ color: theme.closed }}>{p}</ThemedText>)}
        </View>
      )}
      {parsed && (
        <View style={{ gap: 4 }}>
          <ThemedText type="smallBold">
            {parsed.rows.length} ready{parsed.skipped ? ` · ${parsed.skipped} skipped (not Live)` : ''}
          </ThemedText>
          {parsed.problems.slice(0, 8).map((p) => <ThemedText key={p} type="small" style={{ color: theme.closed }}>{p}</ThemedText>)}
          {parsed.problems.length > 8 && <ThemedText type="small" style={{ color: theme.closed }}>…and {parsed.problems.length - 8} more</ThemedText>}
        </View>
      )}
      <Button label={busy ? 'Loading…' : themes ? 'Load themes' : 'Load questions'} onPress={load} disabled={busy || (themes ? themes.rows.length === 0 : !parsed || parsed.rows.length === 0)} />
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}
