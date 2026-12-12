// Anytime Trivia round: 10 questions, 15 seconds each. The server times every question and keeps
// the answers, so this screen only shows what it's handed and reports the tap.
// Pacing: each question shows alone for 3 s before its answers (the server holds them back), the
// reveal stays up longer with a "Did you know" fact, and there's a halftime check-in after question 5.
// Fading answers (Aubrey, Dec 7): the player can pick and change their pick for the whole 15 s while
// the wrong answers drop out one by one (5, 10, 15 s, from the server). Scored at 15 s on the final
// pick; the speed bonus counts from when they settled on it.
import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, Alert, Pressable, Switch, TextInput, View } from 'react-native';
import Animated, { FadeIn, Easing, useAnimatedStyle, useSharedValue, withTiming, cancelAnimation } from 'react-native-reanimated';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Screen, Title } from '@/components/ui';
import {
  triviaFinish, triviaHalftime, triviaNext, triviaPick, triviaResult, triviaHere, triviaSetName, triviaStart, triviaStatus,
  type TriviaResult, type TriviaStatus,
} from '@/lib/api';
import { feedback } from '@/lib/feedback';
import { currentFix, quickFix } from '@/lib/use-location';
import { mmss, useCountdown } from '@/hooks/use-countdown';
import { useTheme } from '@/hooks/use-theme';

type Q = { n: number; category: string; question: string; options: string[] | null; ms_left: number };
const DROP_MS = [5000, 10000];   // the server drops a wrong answer at 5 s and 10 s (the last at 15 s)
type Reveal = { choice: number | null; right: number; points: number; fact: string | null };
type Half = { score: number; correct: number; rank_here: number; players_here: number };

const REVEAL_MS = 2600;        // after an answer
const REVEAL_FACT_MS = 4600;   // when there's a fun fact to read
const HALFTIME_MS = 5000;

const FAIL: Record<string, [string, string]> = {
  not_checked_in: ['Check in first', 'Trivia opens once you’re checked in at this brewery.'],
  too_far: ['You’re not at the brewery', 'Trivia only plays inside the taproom.'],
  mock_location: ['Location looks off', 'Turn off any fake-location app and try again.'],
  played_today: ['Played both rounds today', 'Come back tomorrow, or play at another taproom today.'],
  round2_wait: ['Round 2 isn’t open yet', 'It opens a little while after your first round. Check the countdown.'],
  no_questions: ['No questions yet', 'This week’s questions aren’t in yet.'],
  off: ['Trivia isn’t on', 'Trivia isn’t available yet.'],
  signed_out: ['Sign in first', 'Sign in on the You tab to play.'],
};

export default function TriviaRound() {
  const { venueId, venue } = useLocalSearchParams<{ venueId: string; venue: string }>();
  const theme = useTheme();
  const [st, setSt] = useState<TriviaStatus | null | undefined>(undefined);
  const [round, setRound] = useState<number | null>(null);
  const [q, setQ] = useState<Q | null>(null);
  const [dots, setDots] = useState<(boolean | null)[]>(Array(10).fill(null));
  const [score, setScore] = useState(0);
  const [reveal, setReveal] = useState<Reveal | null>(null);
  const [result, setResult] = useState<TriviaResult | null>(null);
  const [half, setHalf] = useState<Half | null>(null);
  const [roundNo, setRoundNo] = useState(1);
  const [round2At, setRound2At] = useState<string | null>(null);
  const preWait = useCountdown(st && st.rounds_today === 1 && !st.played_today ? st.round2_at : null);
  const postWait = useCountdown(round2At);
  const [busy, setBusy] = useState(false);
  const [name, setName] = useState('');
  const [hidden, setHidden] = useState(false);
  const bar = useSharedValue(1);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const answered = useRef(false);
  const [low, setLow] = useState(false);
  const [secs, setSecs] = useState(15);
  const [pick, setPick] = useState<number | null>(null);
  const [gone, setGone] = useState<number[]>([]);
  const [pickOut, setPickOut] = useState(false);   // your pick was just dropped
  const [here, setHere] = useState<boolean | null>(null);   // false = more than 150 m away

  useEffect(() => {
    triviaStatus(venueId).then(setSt).catch(() => setSt(null));
    quickFix().then((at) => (at ? triviaHere(venueId, at) : null)).then(setHere).catch(() => setHere(null));
    return () => { if (timer.current) clearTimeout(timer.current); };
  }, [venueId]);

  // Countdown display for the current question.
  useEffect(() => {
    if (!q || !q.options || reveal) return;
    const end = Date.now() + q.ms_left;
    const fetched = new Set<number>();
    const tick = setInterval(() => {
      const left = Math.max(0, end - Date.now());
      setSecs(Math.ceil(left / 1000));
      setLow(left < 5000);
      // Ask the server for the next dropped answer just after each drop time.
      for (const at of DROP_MS) {
        if (!fetched.has(at) && 15000 - left >= at + 150) { fetched.add(at); refreshGone(); }
      }
      if (left <= 0) { clearInterval(tick); finish(); }
    }, 100);
    return () => clearInterval(tick);
  }, [q, reveal]); // eslint-disable-line react-hooks/exhaustive-deps

  const barStyle = useAnimatedStyle(() => ({ width: `${bar.value * 100}%` }));

  async function start() {
    setBusy(true);
    try {
      if (st?.needs_name) await triviaSetName(hidden ? null : name.trim(), hidden);
      const r = await triviaStart(venueId, await currentFix());
      if (!r.ok) {
        const [t, b] = FAIL[r.reason] ?? FAIL.off;
        Alert.alert(t, b);
        return;
      }
      setRound(r.round);
      setRoundNo(r.round_no ?? 1);
      await next(r.round);
    } catch (e) {
      Alert.alert('Couldn’t start', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  async function next(rid: number) {
    setHalf(null);
    const nq = await triviaNext(rid);
    if (nq.done) {
      setQ(null);
      const res = await triviaResult(rid);
      setResult(res);
      // After round 1, count down to round 2 (the status has the server's time for it).
      triviaStatus(venueId).then((s) => setRound2At(s && s.rounds_today === 1 ? s.round2_at ?? null : null)).catch(() => {});
      feedback(res.new_best ? 'win' : 'tap');
      return;
    }
    answered.current = false;
    setReveal(null);
    setPick(nq.pick ?? null);
    setGone(nq.gone ?? []);
    setPickOut(false);
    setQ(nq);
    setSecs(Math.ceil(nq.ms_left / 1000));
    if (!nq.options) {
      // Read the question first; ask again when the server opens the answers.
      bar.value = 1;
      timer.current = setTimeout(() => next(rid).catch(retry(rid)), Math.max(200, nq.read_ms + 60));
      return;
    }
    bar.value = nq.ms_left / 15000;
    bar.value = withTiming(0, { duration: nq.ms_left, easing: Easing.linear });
  }

  // A dropped connection between questions: try again shortly rather than strand the round.
  const retry = (rid: number) => () => { timer.current = setTimeout(() => next(rid).catch(retry(rid)), 1500); };

  function applyGone(g: number[]) {
    setGone(g);
    setPick((p) => {
      if (p != null && g.includes(p)) { setPickOut(true); feedback('tap'); return null; }
      return p;
    });
  }

  async function refreshGone() {
    if (!round) return;
    try {
      const nq = await triviaNext(round);
      if (!nq.done && q && nq.n === q.n) applyGone(nq.gone ?? []);
    } catch { /* the next drop or the finish will catch up */ }
  }

  // Tap an answer: it becomes your pick (you can change it until time runs out).
  async function choose(i: number) {
    if (!q || !round || answered.current || gone.includes(i) || pick === i) return;
    const before = pick;
    setPick(i);
    setPickOut(false);
    feedback('tap');
    try {
      const r = await triviaPick(round, q.n, i);
      if (!r.ok) { setPick(r.reason === 'gone' ? (r.pick ?? null) : before); }
      applyGone(r.gone ?? []);
    } catch {
      setPick(before);
      Alert.alert('Connection problem', 'Your pick didn’t go through. Tap it again.');
    }
  }

  // 15 s: the server scores the final pick and shows the answer.
  async function finish() {
    if (!q || !round || answered.current) return;
    answered.current = true;
    cancelAnimation(bar);
    try {
      const r = await triviaFinish(round, q.n);
      if ('wait_ms' in r) {
        answered.current = false;
        timer.current = setTimeout(() => finish(), Math.max(100, r.wait_ms + 50));
        return;
      }
      setGone([0, 1, 2, 3].filter((i) => i !== r.right_index));
      setReveal({ choice: r.choice, right: r.right_index, points: r.points, fact: r.fact ?? null });
      setScore(r.score);
      setDots((d) => d.map((x, i) => (i === q.n - 1 ? r.points > 0 : x)));
      feedback(r.points > 0 ? 'repeat' : 'tap');
      const wait = r.fact ? REVEAL_FACT_MS : REVEAL_MS;
      if (q.n === 5) {
        // Halftime: score so far and where it stands here, then question 6.
        timer.current = setTimeout(() => {
          triviaHalftime(round).then(setHalf).catch(() => {})
            .finally(() => { timer.current = setTimeout(() => next(round).catch(retry(round)), HALFTIME_MS); });
        }, wait);
      } else {
        timer.current = setTimeout(() => next(round).catch(retry(round)), wait);
      }
    } catch {
      answered.current = false;
      timer.current = setTimeout(() => finish(), 1500);
    }
  }

  if (st === undefined) return <Screen tabs={false}><ActivityIndicator color={theme.amber} /></Screen>;
  if (!st) {
    return (
      <Screen tabs={false}>
        <ThemedText>Trivia isn’t on here right now.</ThemedText>
        <Button kind="quiet" label="Back" onPress={() => router.back()} />
      </Screen>
    );
  }

  // Results -------------------------------------------------------------------------------------
  if (result) {
    const change = result.city_rank && result.city_rank_before ? result.city_rank_before - result.city_rank : null;
    const stat = (big: string, small: string) => (
      <View style={{ flex: 1, backgroundColor: theme.backgroundSelected, borderRadius: 12, padding: 10 }}>
        <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>{big}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">{small}</ThemedText>
      </View>
    );
    return (
      <Screen tabs={false}>
        <Animated.View entering={FadeIn} style={{ alignItems: 'center', gap: 4, paddingVertical: 12 }}>
          <ThemedText themeColor="textSecondary">Round complete at {venue}</ThemedText>
          <ThemedText style={{ fontSize: 64, lineHeight: 72, fontWeight: 800, color: theme.amberInk, fontVariant: ['tabular-nums'] }}>
            {result.score}
          </ThemedText>
          <ThemedText style={{ fontWeight: 700 }}>
            {result.correct} of 10 right{result.new_best ? ' · new best this week' : ''}
          </ThemedText>
        </Animated.View>
        <View style={{ flexDirection: 'row', gap: 8 }}>
          {stat(`#${result.here_rank}`, `of ${result.here_players} here`)}
          {stat(result.city_rank ? `#${result.city_rank}` : '–', result.city_rank ? `in ${result.city}` : 'ranked at 5 players')}
          {stat(change == null ? '–' : change > 0 ? `▲ ${change}` : change < 0 ? `▼ ${-change}` : '–', 'rank change')}
        </View>
        <ThemedText type="small" themeColor="textSecondary">
          Only your best round of the week at each taproom counts. The brewery’s score is the average of its top ten players.
        </ThemedText>
        {roundNo === 1 && round2At && (
          <View style={{ backgroundColor: theme.backgroundSelected, borderRadius: 12, padding: 12, gap: 6, alignItems: 'center' }}>
            {postWait > 0 ? (
              <>
                <ThemedText style={{ fontWeight: 700 }}>Round 2 opens in</ThemedText>
                <ThemedText style={{ fontSize: 34, lineHeight: 40, fontWeight: 800, fontVariant: ['tabular-nums'] }}>{mmss(postWait)}</ThemedText>
                <ThemedText type="small" themeColor="textSecondary">Stick around. Your better round counts.</ThemedText>
              </>
            ) : (
              <View style={{ alignSelf: 'stretch' }}>
                <Button label="Play round 2" onPress={() => router.replace({ pathname: '/trivia', params: { venueId, venue, r: String(Date.now()) } })} />
              </View>
            )}
          </View>
        )}
        <Button label="See leaderboards" onPress={() => router.replace({ pathname: '/trivia-board', params: { venueId, venue } })} />
        <Button kind="quiet" label="Done" onPress={() => router.back()} />
      </Screen>
    );
  }

  // Halftime ------------------------------------------------------------------------------------
  if (half) {
    return (
      <Screen tabs={false}>
        <Animated.View entering={FadeIn} style={{ alignItems: 'center', gap: 6, paddingVertical: 28 }}>
          <Eyebrow>HALFTIME</Eyebrow>
          <ThemedText style={{ fontSize: 56, lineHeight: 64, fontWeight: 800, color: theme.amberInk, fontVariant: ['tabular-nums'] }}>
            {half.score}
          </ThemedText>
          <ThemedText style={{ fontWeight: 700 }}>{half.correct} of 5 right so far</ThemedText>
          <ThemedText themeColor="textSecondary" style={{ textAlign: 'center' }}>
            {half.players_here > 1
              ? `That would be #${half.rank_here} of ${half.players_here} here this week.`
              : 'You’d be the first on the board here this week.'}
          </ThemedText>
          <ThemedText type="small" themeColor="textSecondary" style={{ paddingTop: 12 }}>Question 6 coming up…</ThemedText>
        </Animated.View>
      </Screen>
    );
  }

  // A question ----------------------------------------------------------------------------------
  if (q) {
    return (
      <Screen tabs={false}>
        <View style={{ flexDirection: 'row', gap: 5 }}>
          {dots.map((d, i) => (
            <View key={i} style={{ flex: 1, height: 6, borderRadius: 9,
              backgroundColor: d === true ? theme.open : d === false ? theme.closed : i === q.n - 1 ? theme.amber : theme.line }} />
          ))}
        </View>
        <View style={{ flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center' }}>
          <View style={{ backgroundColor: theme.backgroundSelected, borderRadius: 99, paddingHorizontal: 10, paddingVertical: 3 }}>
            <ThemedText type="smallBold">{q.category}</ThemedText>
          </View>
          <ThemedText type="small" themeColor="textSecondary">Question {q.n} of 10{reveal || !q.options ? '' : ` · ${secs}s`}</ThemedText>
        </View>
        <View style={{ height: 10, backgroundColor: theme.backgroundSelected, borderRadius: 99, overflow: 'hidden' }}>
          <Animated.View style={[{ height: '100%', backgroundColor: low ? theme.closed : theme.amber }, barStyle]} />
        </View>
        <ThemedText style={{ fontSize: 21, lineHeight: 27, fontWeight: 800 }}>{q.question}</ThemedText>
        {!q.options && (
          <Animated.View entering={FadeIn} style={{ gap: 10 }}>
            {[0, 1, 2, 3].map((i) => (
              <View key={i} style={{ borderWidth: 2, borderRadius: 14, minHeight: 56, borderColor: theme.line, backgroundColor: theme.backgroundSelected, opacity: 0.5 }} />
            ))}
          </Animated.View>
        )}
        <View style={{ gap: 10 }}>
          {(q.options ?? []).map((o, i) => {
            const right = !!reveal && i === reveal.right;
            const wrong = !!reveal && i === reveal.choice && i !== reveal.right;
            const out = gone.includes(i) && !right;
            const mine = !reveal && pick === i;
            return (
              <Animated.View key={i} entering={FadeIn.delay(i * 70)}>
                <Dissolve out={out && !wrong}>
                  <Pressable accessibilityRole="button" accessibilityState={{ selected: mine, disabled: out || !!reveal }}
                    disabled={!!reveal || out} onPress={() => choose(i)}
                    style={({ pressed }) => ({
                      borderWidth: 2, borderRadius: 14, padding: 14, minHeight: 56, justifyContent: 'center',
                      borderColor: right ? theme.open : wrong ? theme.closed : mine || pressed ? theme.amber : theme.line,
                      backgroundColor: right ? theme.open + '22' : wrong ? theme.closed + '1f' : mine ? theme.amber + '26' : theme.backgroundElement,
                    })}>
                    <ThemedText style={{ fontSize: 17, fontWeight: mine || right ? 800 : 600, textDecorationLine: out ? 'line-through' : 'none' }}>
                      {mine ? '✓ ' : ''}{o}
                    </ThemedText>
                  </Pressable>
                </Dissolve>
              </Animated.View>
            );
          })}
        </View>
        {q.options && !reveal && (
          <ThemedText type="small" themeColor={pickOut ? 'closed' : 'textSecondary'} style={{ textAlign: 'center' }}>
            {pickOut ? 'Your pick was wrong. Choose again!'
              : pick == null ? 'Tap an answer. Wrong ones drop out as time runs.'
              : 'You can still change your pick. The sooner you settle, the more points.'}
          </ThemedText>
        )}
        <ThemedText accessibilityLiveRegion="polite" style={{ textAlign: 'center', fontSize: 26, lineHeight: 32, fontWeight: 800, minHeight: 34 }}>
          {reveal ? (reveal.points > 0 ? `+${reveal.points}` : reveal.choice === null ? 'No pick' : 'No points') : ''}
        </ThemedText>
        {reveal?.fact ? (
          <Animated.View entering={FadeIn} style={{ backgroundColor: theme.backgroundSelected, borderRadius: 12, padding: 12, gap: 2 }}>
            <ThemedText type="smallBold">Did you know?</ThemedText>
            <ThemedText type="small">{reveal.fact}</ThemedText>
          </Animated.View>
        ) : null}
        <View style={{ flexDirection: 'row', justifyContent: 'space-between' }}>
          <ThemedText themeColor="textSecondary">Score</ThemedText>
          <ThemedText style={{ fontWeight: 800 }}>{score}</ThemedText>
        </View>
      </Screen>
    );
  }

  // Before the round ----------------------------------------------------------------------------
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement };
  const nameOk = !st.needs_name || hidden || name.trim().length >= 2;
  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow>{st.theme ? `ANYTIME TRIVIA · ${st.theme.theme.toUpperCase()} WEEK` : 'ANYTIME TRIVIA'}</Eyebrow>
        <Title>{venue}</Title>
      </View>
      {st.theme?.description ? <ThemedText themeColor="textSecondary">{st.theme.description}</ThemedText> : null}
      <ThemedText>
        10 questions. Each one shows for a moment before the answers appear, then you have 15 seconds. Wrong answers drop out one by one,
        and you can change your pick until time runs out. 100 points for a right answer, up to 50 more for settling on it fast. Once you start,
        the round counts, so don’t leave halfway. You get two rounds here a day, and your best one counts.
      </ThemedText>
      {st.needs_name && (
        <View style={{ gap: 8 }}>
          <ThemedText type="smallBold" nativeID="lbl-name">Your name on the leaderboard</ThemedText>
          <TextInput accessibilityLabelledBy="lbl-name" style={[input, hidden && { opacity: 0.5 }]} editable={!hidden}
            value={name} onChangeText={setName} placeholder="First and last name" placeholderTextColor={theme.textSecondary}
            autoCapitalize="words" maxLength={40} />
          <ThemedText type="small" themeColor="textSecondary">Shown as first name and last initial, like “Ana R.” You can pick a nickname instead on the You tab.</ThemedText>
          <View style={{ flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', minHeight: 44 }}>
            <ThemedText nativeID="lbl-hide">Don’t show my name</ThemedText>
            <Switch accessibilityLabelledBy="lbl-hide" value={hidden} onValueChange={setHidden} trackColor={{ true: theme.amber }} />
          </View>
        </View>
      )}
      {here === false && (
        <ThemedText style={{ fontWeight: 700, textAlign: 'center' }}>You’re not at the brewery. Trivia plays inside the taproom.</ThemedText>
      )}
      {preWait > 0 && (
        <ThemedText style={{ fontWeight: 700, textAlign: 'center' }}>Round 2 opens in {mmss(preWait)}</ThemedText>
      )}
      <Button label={busy ? 'Starting…' : st.rounds_today === 1 ? 'Start round 2' : 'Start'} onPress={start}
        disabled={busy || !nameOk || st.played_today || preWait > 0 || here === false} />
      <Button kind="quiet" label="Back" onPress={() => router.back()} />
    </Screen>
  );
}

// A wrong answer dropping out: fades and shrinks a little, stays in place so nothing jumps.
function Dissolve({ out, children }: { out: boolean; children: React.ReactNode }) {
  const v = useSharedValue(1);
  useEffect(() => { v.value = withTiming(out ? 0.2 : 1, { duration: out ? 700 : 150 }); }, [out, v]);
  const style = useAnimatedStyle(() => ({ opacity: v.value, transform: [{ scale: 0.96 + 0.04 * v.value }] }));
  return <Animated.View style={style}>{children}</Animated.View>;
}
