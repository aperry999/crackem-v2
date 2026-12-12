// Crack It game: six rows of five, on-screen keyboard, one hint, result with sharing.
// The server scores every guess; the answer only arrives when the game ends.
import { router, useLocalSearchParams } from 'expo-router';
import { useCallback, useEffect, useState } from 'react';
import { ActivityIndicator, Alert, Platform, Pressable, Share, Switch, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Screen, Title } from '@/components/ui';
import { crackitGuess, crackitHint, crackitStart, crackitStatus, type CrackitStatus } from '@/lib/api';
import { keyStates, shareText } from '@/lib/crackit';
import { feedback } from '@/lib/feedback';
import { currentFix } from '@/lib/use-location';
import { useTheme } from '@/hooks/use-theme';

// Link at the end of shares: left out until we have a domain Crackem controls (crackem.us isn't
// in the Namecheap account as of Dec 12).
const SHARE_LINK: string | null = null;
const MISS = { light: '#3d2a31', dark: '#5b3d48' };
const PRAISE = ['Genius', 'Cracked it', 'Nice', 'Solid', 'Got it', 'Phew'];
const START_FAIL: Record<string, [string, string]> = {
  not_checked_in: ['Check in first', 'Today’s puzzle unlocks once your check-in here counts.'],
  too_far: ['You’re not at the brewery', 'The puzzle unlocks inside the taproom.'],
  mock_location: ['Location looks off', 'Turn off any fake-location app and try again.'],
  no_puzzle: ['No puzzle yet', 'Today’s puzzle isn’t ready. Try again later.'],
  off: ['Crack It isn’t on', 'Crack It isn’t available yet.'],
  signed_out: ['Sign in first', 'Sign in on the You tab to play.'],
};
const GUESS_FAIL: Record<string, string> = {
  not_a_word: 'Not in word list', five_letters: 'Not enough letters', finished: 'Game over', not_started: 'Start the game first', off: 'Crack It is off',
};

export default function CrackIt() {
  const { venueId, venue } = useLocalSearchParams<{ venueId: string; venue: string }>();
  const theme = useTheme();
  const dark = theme.text.startsWith('#f');
  const [st, setSt] = useState<CrackitStatus | null | undefined>(undefined);
  const [guesses, setGuesses] = useState<string[]>([]);
  const [marks, setMarks] = useState<string[]>([]);
  const [cur, setCur] = useState('');
  const [msg, setMsg] = useState('');
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState<{ solved: boolean; answer: string; streak: number } | null>(null);
  const [hint, setHint] = useState<{ pos: number; letter: string } | null>(null);
  const [showHelp, setShowHelp] = useState(false);
  const [showVenue, setShowVenue] = useState(true);

  const load = useCallback(async () => {
    try {
      let s = await crackitStatus(venueId);
      if (s && !s.played && s.unlocked) {
        const r = await crackitStart(venueId, await currentFix());
        if (!r.ok) {
          const [t, b] = START_FAIL[r.reason] ?? START_FAIL.off;
          Alert.alert(t, b);
          router.back();
          return;
        }
        s = await crackitStatus(venueId);
      }
      setSt(s);
      if (s) {
        setGuesses(s.guesses); setMarks(s.marks);
        if (s.hint_pos && s.hint_letter) setHint({ pos: s.hint_pos, letter: s.hint_letter });
        if (s.finished && s.answer) setDone({ solved: s.solved, answer: s.answer, streak: s.streak });
        setShowHelp(s.games <= 2);
      }
    } catch (e) {
      Alert.alert('Couldn’t load Crack It', e instanceof Error ? e.message : String(e));
      setSt(null);
    }
  }, [venueId]);
  useEffect(() => { Promise.resolve().then(load); }, [load]);

  const submit = useCallback(async () => {
    if (busy || done) return;
    if (cur.length < 5) { setMsg('Not enough letters'); feedback('tap'); return; }
    setBusy(true);
    try {
      const r = await crackitGuess(cur);
      if (!r.ok) { setMsg(GUESS_FAIL[r.reason] ?? 'Try again'); feedback('tap'); return; }
      setGuesses((g) => [...g, cur]); setMarks((m) => [...m, r.mark]); setCur(''); setMsg('');
      if (r.finished && r.answer) {
        setDone({ solved: r.solved, answer: r.answer, streak: r.streak ?? 0 });
        setMsg(r.solved ? PRAISE[r.n - 1] : `The word was ${r.answer.toUpperCase()}`);
        feedback(r.solved ? 'win' : 'tap');
      }
    } catch (e) {
      setMsg(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }, [busy, done, cur]);

  const press = useCallback((k: string) => {
    if (done || busy) return;
    if (k === 'enter') { submit(); return; }
    setMsg('');
    if (k === 'back') setCur((c) => c.slice(0, -1));
    else if (/^[a-z]$/.test(k)) setCur((c) => (c.length < 5 ? c + k : c));
  }, [done, busy, submit]);

  // Physical keyboards (web and tablets running the web build).
  useEffect(() => {
    if (Platform.OS !== 'web') return;
    const h = (e: KeyboardEvent) => {
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      if (e.key === 'Enter') press('enter');
      else if (e.key === 'Backspace') press('back');
      else if (/^[a-zA-Z]$/.test(e.key)) press(e.key.toLowerCase());
    };
    window.addEventListener('keydown', h);
    return () => window.removeEventListener('keydown', h);
  }, [press]);

  async function getHint() {
    const r = await crackitHint();
    if (r.ok) setHint({ pos: r.pos, letter: r.letter });
    else setMsg(r.reason === 'guess_first' ? 'Make a guess first' : 'No hint available');
  }

  async function share() {
    const text = shareText({ no: st?.puzzle_no ?? null, marks, solved: !!done?.solved, hinted: !!hint,
      streak: done?.streak ?? 0, venue: showVenue ? (st?.played_venue ?? venue ?? null) : null, link: SHARE_LINK });
    try { await Share.share({ message: text }); } catch { /* cancelled */ }
  }

  if (st === undefined) return <Screen tabs={false}><ActivityIndicator style={{ marginTop: 40 }} /></Screen>;
  if (st === null) return <Screen tabs={false}><ThemedText>Crack It isn’t available.</ThemedText><Button kind="quiet" label="Back" onPress={() => router.back()} /></Screen>;

  const miss = dark ? MISS.dark : MISS.light;
  const tile = (ch: string, m: string | undefined, key: string, hinted = false) => {
    const hit = m === 'H', near = m === 'N', out = m === 'M';
    return (
      <View key={key} accessibilityLabel={ch ? `${ch} ${hit ? 'right spot' : near ? 'wrong spot' : out ? 'not in word' : ''}` : 'empty'}
        style={{ flex: 1, aspectRatio: 1, borderRadius: 6, alignItems: 'center', justifyContent: 'center',
          borderWidth: near ? 3 : 2, borderStyle: near ? 'dashed' : 'solid',
          borderColor: hit ? theme.amber : near ? theme.amber : out ? miss : ch ? theme.textSecondary : theme.backgroundSelected,
          backgroundColor: hit ? theme.amber : out ? miss : 'transparent' }}>
        <ThemedText style={{ fontSize: 26, lineHeight: 32, fontWeight: 800, textTransform: 'uppercase',
          color: hit ? '#1f1a14' : near ? theme.amberInk : out ? '#f3e6ea' : hinted ? theme.amberInk : theme.text, opacity: hinted ? 0.7 : 1 }}>{ch}</ThemedText>
      </View>
    );
  };
  const rows = Array.from({ length: 6 }, (_, r) => {
    const g = r < guesses.length ? guesses[r] : r === guesses.length ? cur : '';
    return (
      <View key={r} style={{ flexDirection: 'row', gap: 6 }}>
        {Array.from({ length: 5 }, (_, i) => {
          const showHint = r === guesses.length && !done && hint?.pos === i + 1 && !g[i];
          return tile(showHint ? hint!.letter : g[i] ?? '', r < guesses.length ? marks[r][i] : undefined, `${r}-${i}`, showHint);
        })}
      </View>
    );
  });
  const ks = keyStates(guesses, marks);
  const key = (k: string) => {
    const s = ks[k];
    const wide = k === 'enter' || k === 'back';
    return (
      <Pressable key={k} accessibilityRole="button" accessibilityLabel={k === 'back' ? 'Delete' : k} onPress={() => press(k)}
        style={({ pressed }) => ({ flex: wide ? 1.5 : 1, minHeight: 52, borderRadius: 6, alignItems: 'center', justifyContent: 'center',
          backgroundColor: s === 'H' ? theme.amber : s === 'M' ? miss : theme.backgroundSelected,
          borderWidth: s === 'N' ? 2 : 0, borderColor: theme.amber, opacity: pressed ? 0.6 : s === 'M' ? 0.75 : 1 })}>
        <ThemedText style={{ fontWeight: 700, fontSize: wide ? 13 : 17, textTransform: wide ? 'none' : 'uppercase',
          color: s === 'H' ? '#1f1a14' : s === 'M' ? '#d9c6cc' : s === 'N' ? theme.amberInk : theme.text }}>
          {k === 'enter' ? 'Enter' : k === 'back' ? 'Del' : k}
        </ThemedText>
      </Pressable>
    );
  };
  const legend = (
    <View style={{ gap: 6, alignItems: 'center' }}>
      <ThemedText type="smallBold">Guess the five-letter word in six tries.</ThemedText>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 12, justifyContent: 'center' }}>
        {[['H', 'Right letter, right spot'], ['N', 'In the word, wrong spot'], ['M', 'Not in the word']].map(([m, t]) => (
          <View key={m} style={{ flexDirection: 'row', alignItems: 'center', gap: 6 }}>
            <View style={{ width: 20, height: 20, borderRadius: 4, borderWidth: m === 'N' ? 2 : 0, borderStyle: m === 'N' ? 'dashed' : 'solid',
              borderColor: theme.amber, backgroundColor: m === 'H' ? theme.amber : m === 'M' ? miss : 'transparent' }} />
            <ThemedText type="small" themeColor="textSecondary">{t}</ThemedText>
          </View>
        ))}
      </View>
    </View>
  );

  return (
    <Screen tabs={false}>
      <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' }}>
        <Pressable accessibilityRole="button" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
          <ThemedText themeColor="amberInk">‹ Back</ThemedText>
        </Pressable>
        <Pressable accessibilityRole="button" accessibilityLabel="How to play" onPress={() => setShowHelp((h) => !h)}
          style={{ minHeight: 44, minWidth: 44, alignItems: 'center', justifyContent: 'center' }}>
          <ThemedText themeColor="amberInk" style={{ fontWeight: 800 }}>?</ThemedText>
        </Pressable>
      </View>
      <Title>Crack It #{st.puzzle_no}</Title>
      {showHelp && legend}
      <ThemedText accessibilityLiveRegion="polite" style={{ minHeight: 24, textAlign: 'center', fontWeight: 700, color: theme.amberInk }}>{msg}</ThemedText>
      <View style={{ gap: 6, width: '100%', maxWidth: 330, alignSelf: 'center' }}>{rows}</View>

      {!done && (
        <View style={{ gap: 6, marginTop: 8 }}>
          {['qwertyuiop', 'asdfghjkl', '+zxcvbnm-'].map((r) => (
            <View key={r} style={{ flexDirection: 'row', gap: 5 }}>
              {[...r].map((c) => key(c === '+' ? 'enter' : c === '-' ? 'back' : c))}
            </View>
          ))}
          {st.hint_available && guesses.length > 0 && !hint && (
            <Button kind="quiet" label="Hint: show one letter" onPress={getHint} />
          )}
        </View>
      )}

      {done && (
        <View style={{ gap: 10, marginTop: 8 }}>
          <ThemedText style={{ fontSize: 22, fontWeight: 800, textAlign: 'center' }}>
            {done.solved ? `Cracked in ${marks.length}/6` : 'Not this time'}
          </ThemedText>
          <ThemedText style={{ textAlign: 'center' }}>The word was <ThemedText style={{ fontWeight: 800 }}>{done.answer.toUpperCase()}</ThemedText></ThemedText>
          <ThemedText type="small" themeColor="textSecondary" style={{ textAlign: 'center' }}>
            {done.streak > 0 ? `${done.streak}-visit streak` : 'Streak resets. Solve your next one to start again.'}{hint ? ' · 1 hint used' : ''}
          </ThemedText>
          <View style={{ flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', minHeight: 44 }}>
            <ThemedText nativeID="lbl-venue">Show {st.played_venue ?? venue} in shares</ThemedText>
            <Switch accessibilityLabelledBy="lbl-venue" value={showVenue} onValueChange={setShowVenue} trackColor={{ true: theme.amber }} />
          </View>
          <Button label="Share result" onPress={share} />
          <ThemedText type="small" themeColor="textSecondary" style={{ textAlign: 'center' }}>Shares show colors only, never letters. New puzzle at midnight Pacific.</ThemedText>
          <Button kind="quiet" label="Done" onPress={() => router.back()} />
        </View>
      )}
    </Screen>
  );
}
