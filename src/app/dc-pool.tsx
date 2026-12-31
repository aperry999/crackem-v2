// Staff: Don't Crack question pool (add, CSV import, approve, reject, retire, counts per brewery
// and city), round-3 prompts, blocked words and settings. Only approved questions are asked.
import { useCallback, useEffect, useState } from 'react';
import { Alert, Pressable, Switch, TextInput, View } from 'react-native';

import { Dot } from '@/components/dot-word';
import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import {
  dcAdminLists, dcAdminQuestions, dcImportQuestions, dcSavePrompt, dcSaveQuestion, dcSetQuestionStatus, dcSetSetting, dcSetWord,
  parseQuestionCsv, type DcQuestion,
} from '@/lib/dontcrack';
import { useTheme } from '@/hooks/use-theme';

const TABS = ['Questions', 'Prompts', 'Words', 'Settings'] as const;

export default function DcPool() {
  const [tab, setTab] = useState<(typeof TABS)[number]>('Questions');
  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow label="Staff · Liebation">STAFF · <Dot w="lie·bation" /></Eyebrow>
        {tab === 'Questions' ? <Title label="Liebrary"><Dot w="lie·brary" /></Title> : <Title>{tab}</Title>}
      </View>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
        {TABS.map((t) => <Chip key={t} label={t === 'Questions' ? 'Liebrary' : t} on={tab === t} onPress={() => setTab(t)} />)}
      </View>
      {tab === 'Questions' ? <Questions /> : tab === 'Prompts' ? <Prompts /> : tab === 'Words' ? <Words /> : <Settings />}
    </Screen>
  );
}

function Chip({ label, on, onPress }: { label: string; on: boolean; onPress: () => void }) {
  const theme = useTheme();
  return (
    <Pressable accessibilityRole="button" accessibilityState={{ selected: on }} onPress={onPress}
      style={{ minHeight: 36, paddingHorizontal: 12, justifyContent: 'center', borderRadius: 18, borderWidth: 1,
        borderColor: on ? theme.amber : theme.line, backgroundColor: on ? theme.amber : 'transparent' }}>
      <ThemedText type="small" style={on ? { color: '#1f1a14', fontWeight: 700 } : undefined}>{label}</ThemedText>
    </Pressable>
  );
}

function useInput() {
  const theme = useTheme();
  return { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 15, color: theme.text, backgroundColor: theme.background };
}

function Questions() {
  const theme = useTheme();
  const input = useInput();
  const [status, setStatus] = useState<string | null>('draft');
  const [data, setData] = useState<Awaited<ReturnType<typeof dcAdminQuestions>> | null>(null);
  const [edit, setEdit] = useState<Partial<DcQuestion> | null>(null);
  const [csv, setCsv] = useState('');
  const load = useCallback(() => { dcAdminQuestions(status).then(setData).catch(() => {}); }, [status]);
  useEffect(() => { load(); }, [load]);
  const parsed = csv.trim() ? parseQuestionCsv(csv) : [];

  async function importCsv() {
    try {
      const r = await dcImportQuestions(parsed);
      Alert.alert('Imported', `${r.imported} added as drafts.${r.failed.length ? ` ${r.failed.length} failed: ${r.failed[0].error}` : ''}`);
      setCsv(''); load();
    } catch (e) { Alert.alert('Couldn’t import', e instanceof Error ? e.message : String(e)); }
  }
  async function save() {
    try { await dcSaveQuestion(edit!); setEdit(null); load(); }
    catch (e) { Alert.alert('Couldn’t save', e instanceof Error ? e.message : String(e)); }
  }

  return (
    <View style={{ gap: 12 }}>
      <Heading>Approved per brewery and city</Heading>
      {data?.counts.map((c, i) => (
        <ThemedText key={i} type="small">{c.kind}{c.venue ? ` · ${c.venue}` : ''}{c.market && c.kind === 'local' ? ` · ${c.market}` : ''}: {c.approved} approved, {c.draft} draft</ThemedText>
      ))}
      <Button label={edit ? 'Close' : 'Add a question'} kind={edit ? 'quiet' : 'primary'} onPress={() => setEdit(edit ? null : { kind: 'general', family_safe: true, house_lies: ['', '', ''], status: 'draft' })} />
      {edit && (
        <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
          <View style={{ flexDirection: 'row', gap: 6 }}>
            {(['general', 'local', 'brewery'] as const).map((k) => <Chip key={k} label={k} on={edit.kind === k} onPress={() => setEdit({ ...edit, kind: k })} />)}
          </View>
          {edit.kind === 'brewery' && <TextInput accessibilityLabel="Brewery id" style={input} value={edit.venue_id ?? ''} onChangeText={(t) => setEdit({ ...edit, venue_id: t })} placeholder="Brewery id" placeholderTextColor={theme.textSecondary} autoCapitalize="none" />}
          {edit.kind === 'local' && <TextInput accessibilityLabel="City id" style={input} value={edit.market_id ?? ''} onChangeText={(t) => setEdit({ ...edit, market_id: t })} placeholder="City id, e.g. orlando" placeholderTextColor={theme.textSecondary} autoCapitalize="none" />}
          <TextInput accessibilityLabel="Question" style={input} value={edit.question ?? ''} onChangeText={(t) => setEdit({ ...edit, question: t })} placeholder="Question" placeholderTextColor={theme.textSecondary} multiline />
          <TextInput accessibilityLabel="Real answer" style={input} value={edit.answer ?? ''} onChangeText={(t) => setEdit({ ...edit, answer: t })} placeholder="Real answer" placeholderTextColor={theme.textSecondary} />
          {[0, 1, 2].map((i) => (
            <TextInput key={i} accessibilityLabel={`House lie ${i + 1}`} style={input} value={edit.house_lies?.[i] ?? ''} placeholder={`House lie ${i + 1}`} placeholderTextColor={theme.textSecondary}
              onChangeText={(t) => { const l = [...(edit.house_lies ?? ['', '', ''])]; l[i] = t; setEdit({ ...edit, house_lies: l }); }} />
          ))}
          <TextInput accessibilityLabel="Source link" style={input} value={edit.source_url ?? ''} onChangeText={(t) => setEdit({ ...edit, source_url: t })} placeholder="Source link" placeholderTextColor={theme.textSecondary} autoCapitalize="none" />
          <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', minHeight: 44 }}>
            <ThemedText nativeID="lbl-fs">Family safe</ThemedText>
            <Switch accessibilityLabelledBy="lbl-fs" value={edit.family_safe ?? true} onValueChange={(v) => setEdit({ ...edit, family_safe: v })} trackColor={{ true: theme.amber }} />
          </View>
          <View style={{ flexDirection: 'row', gap: 6 }}>
            {(['draft', 'approved'] as const).map((s) => <Chip key={s} label={s} on={edit.status === s} onPress={() => setEdit({ ...edit, status: s })} />)}
          </View>
          <Button label="Save" disabled={!edit.question?.trim() || !edit.answer?.trim()} onPress={save} />
        </Card>
      )}
      <Heading>Import CSV</Heading>
      <ThemedText type="small" themeColor="textSecondary">Header row: question, answer, lie1, lie2, lie3, kind, venue_id, market_id, source_url, family_safe. Rows come in as drafts.</ThemedText>
      <TextInput accessibilityLabel="CSV" style={[input, { minHeight: 100, fontFamily: 'monospace' }]} value={csv} onChangeText={setCsv} multiline placeholder="Paste CSV here" placeholderTextColor={theme.textSecondary} />
      {parsed.length > 0 && <Button label={`Import ${parsed.length} ${parsed.length === 1 ? 'question' : 'questions'}`} onPress={importCsv} />}
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
        {[null, 'draft', 'approved', 'rejected', 'retired'].map((s) => <Chip key={s ?? 'all'} label={s ?? 'all'} on={status === s} onPress={() => setStatus(s)} />)}
      </View>
      {data?.questions.map((q) => (
        <Card key={q.id} style={{ flexDirection: 'column', alignItems: 'stretch', gap: 4 }}>
          <ThemedText type="small" themeColor="textSecondary">#{q.id} · {q.kind}{q.venue ? ` · ${q.venue}` : ''}{q.market_id && q.kind === 'local' ? ` · ${q.market_id}` : ''} · {q.status}{q.family_safe ? '' : ' · After Dark only'} · asked {q.used}×</ThemedText>
          <ThemedText style={{ fontWeight: 700 }}>{q.question}</ThemedText>
          <ThemedText>Answer: {q.answer}</ThemedText>
          <ThemedText type="small" themeColor="textSecondary">House lies: {q.house_lies.join(' · ') || 'none'}</ThemedText>
          {q.source_url && <ThemedText type="small" themeColor="textSecondary">{q.source_url}</ThemedText>}
          <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
            {q.status !== 'approved' && <Chip label="Approve" on={false} onPress={() => dcSetQuestionStatus(q.id, 'approved').then(load)} />}
            {q.status === 'draft' && <Chip label="Reject" on={false} onPress={() => dcSetQuestionStatus(q.id, 'rejected').then(load)} />}
            {q.status === 'approved' && <Chip label="Retire" on={false} onPress={() => dcSetQuestionStatus(q.id, 'retired').then(load)} />}
            <Chip label="Edit" on={false} onPress={() => setEdit({ ...q, house_lies: [...q.house_lies, '', '', ''].slice(0, 3) })} />
          </View>
        </Card>
      ))}
    </View>
  );
}

function Prompts() {
  const theme = useTheme();
  const input = useInput();
  const [lists, setLists] = useState<Awaited<ReturnType<typeof dcAdminLists>> | null>(null);
  const [text, setText] = useState('');
  const [lies, setLies] = useState('');
  const load = useCallback(() => { dcAdminLists().then(setLists).catch(() => {}); }, []);
  useEffect(() => { load(); }, [load]);
  return (
    <View style={{ gap: 10 }}>
      <ThemedText type="small" themeColor="textSecondary">{'Write {name} where the player’s first name goes. House lies keep a few options on screen when the room is small.'}</ThemedText>
      {lists?.prompts.map((p) => (
        <Card key={p.id} style={{ flexDirection: 'row', alignItems: 'center', gap: 8 }}>
          <View style={{ flex: 1 }}>
            <ThemedText style={{ fontWeight: 700, opacity: p.active ? 1 : 0.5 }}>{p.prompt}</ThemedText>
            <ThemedText type="small" themeColor="textSecondary">{p.house_lies.join(' · ')}</ThemedText>
          </View>
          <Switch accessibilityLabel={`${p.prompt} active`} value={p.active} trackColor={{ true: theme.amber }}
            onValueChange={(v) => dcSavePrompt(p.id, p.prompt, p.house_lies, v).then(load)} />
        </Card>
      ))}
      <Heading>Add a prompt</Heading>
      <TextInput accessibilityLabel="Prompt" style={input} value={text} onChangeText={setText} placeholder="What was {name}’s first concert?" placeholderTextColor={theme.textSecondary} />
      <TextInput accessibilityLabel="House lies" style={input} value={lies} onChangeText={setLies} placeholder="3 house lies, separated by commas" placeholderTextColor={theme.textSecondary} />
      <Button label="Add prompt" disabled={!text.includes('{name}')} onPress={() =>
        dcSavePrompt(null, text, lies.split(',').map((x) => x.trim()).filter(Boolean), true).then(() => { setText(''); setLies(''); load(); })} />
    </View>
  );
}

function Words() {
  const theme = useTheme();
  const input = useInput();
  const [lists, setLists] = useState<Awaited<ReturnType<typeof dcAdminLists>> | null>(null);
  const [word, setWord] = useState('');
  const load = useCallback(() => { dcAdminLists().then(setLists).catch(() => {}); }, []);
  useEffect(() => { load(); }, [load]);
  return (
    <View style={{ gap: 10 }}>
      <ThemedText type="small" themeColor="textSecondary">Always: refused every night. Family: refused in Family mode only. Whole words; simple plurals count.</ThemedText>
      <TextInput accessibilityLabel="Word" style={input} value={word} onChangeText={setWord} placeholder="Word" placeholderTextColor={theme.textSecondary} autoCapitalize="none" />
      <View style={{ flexDirection: 'row', gap: 8 }}>
        <Chip label="Add to Always" on={false} onPress={() => word.trim() && dcSetWord(word, 'always', true).then(() => { setWord(''); load(); })} />
        <Chip label="Add to Family" on={false} onPress={() => word.trim() && dcSetWord(word, 'family', true).then(() => { setWord(''); load(); })} />
      </View>
      {(['always', 'family'] as const).map((l) => (
        <View key={l} style={{ gap: 6 }}>
          <Heading>{l === 'always' ? 'Always' : 'Family'}</Heading>
          <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
            {lists?.words.filter((w) => w.list === l).map((w) => (
              <Chip key={w.word} label={`${w.word} ✕`} on={false} onPress={() => dcSetWord(w.word, l, false).then(load)} />
            ))}
          </View>
        </View>
      ))}
    </View>
  );
}

const LABELS: Record<string, string> = {
  dc_write_secs: 'Write time (s)', dc_vote_secs: 'Vote time (s)', dc_reveal_secs: 'Reveal time (s)', dc_break_secs: 'Break (s)',
  dc_grace_secs: 'Grace after everyone answers (s)', dc_submit_grace_secs: 'Late-answer grace (s)',
  dc_mult_r1: 'Round 1 multiplier', dc_mult_r2: 'Round 2 multiplier', dc_mult_r3: 'Round 3 multiplier', dc_mult_r4: 'Round 4 multiplier',
  dc_rounds: 'Rounds per night (last = player round)', dc_break_after_round: 'Break after round', dc_scores_secs: 'Scores screen between rounds (s)',
  dc_half_lie_secs: 'Lie of the half winner on the TV (s)',
  dc_pts_truth: 'Points for finding the truth', dc_pts_fooled: 'Points per player fooled',
  dc_show_all_max: 'Show every fake up to this many players', dc_vote_set_size: 'Options per voter in big rooms',
  dc_min_options: 'Minimum options on screen', dc_min_players: 'Players needed to start', dc_cancel_after_mins: 'Cancel if short after (min)',
  dc_lobby_open_mins: 'Lobby opens before start (min)', dc_r3_min_optins: 'Player-round prompt answers to ask for',
  dc_rate_cents: 'Bill per player (cents)', dc_free_under: 'Free under this many players', dc_cap_cents: 'Bill cap (cents)',
  dc_web_play: 'Play in a browser (1 = on)', dc_web_app_ready: 'New app is in the stores (1 = yes)',
};

function Settings() {
  const input = useInput();
  const [rows, setRows] = useState<{ key: string; value: string }[]>([]);
  const [edits, setEdits] = useState<Record<string, string>>({});
  const load = useCallback(() => { dcAdminLists().then((l) => { setRows(l.settings); setEdits({}); }).catch(() => {}); }, []);
  useEffect(() => { load(); }, [load]);
  return (
    <View style={{ gap: 10 }}>
      <ThemedText type="small" themeColor="textSecondary">A night copies these when it starts, so changes reach the next night, never one in progress. Billing values are placeholders until real pricing is set; nothing is charged.</ThemedText>
      {rows.map((r) => (
        <View key={r.key} style={{ flexDirection: 'row', alignItems: 'center', gap: 8 }}>
          <ThemedText style={{ flex: 1 }} type="small">{LABELS[r.key.split(':')[0]] ?? r.key}{r.key.includes(':') ? ` (${r.key.split(':').slice(1).join(' ')})` : ''}</ThemedText>
          <TextInput accessibilityLabel={LABELS[r.key] ?? r.key} style={[input, { width: 90, textAlign: 'right' }]} keyboardType="numeric"
            value={edits[r.key] ?? r.value} onChangeText={(t) => setEdits({ ...edits, [r.key]: t })} />
        </View>
      ))}
      {Object.keys(edits).length > 0 && (
        <Button label="Save settings" onPress={async () => {
          try { for (const [k, v] of Object.entries(edits)) await dcSetSetting(k, v.trim()); load(); }
          catch (e) { Alert.alert('Couldn’t save', e instanceof Error ? e.message : String(e)); }
        }} />
      )}
    </View>
  );
}
