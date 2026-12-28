// Don't Crack game screen: join, lobby, write a fake, vote for the truth, reveal, score screens,
// the break (with the lie-of-the-half vote), final.
// Everything renders from dc_state, so killing and reopening the app lands on the right screen.
import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useState } from 'react';
import { Image } from 'expo-image';
import { ActivityIndicator, Alert, Pressable, TextInput, View } from 'react-native';

import { DcAvatar, DcFaces } from '@/components/dc-avatar';
import { Dot } from '@/components/dot-word';
import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import {
  currentPromo, DC_REASON, dcHalfVote, dcJoin, dcRematchVote, dcSetPrompt, dcSubmitFake, dcVote, timesWord, useBreakReminder, cancelBreakReminder, useNight,
  type DcBoardRow, type DcPrompt, type DcRevealItem, type DcState,
} from '@/lib/dontcrack';
import { canTakeSelfie, dcLeave, SELFIE_ERROR, takeSelfie, uploadSelfie, usePhotoUrls } from '@/lib/dcphotos';
import { feedback } from '@/lib/feedback';
import { confirmCheckIn } from '@/lib/api';
import { currentFix } from '@/lib/use-location';
import { mmss } from '@/hooks/use-countdown';
import { useTheme } from '@/hooks/use-theme';

// The player round is always the last round (4 on a normal night, 3 in a rematch).
const howTo = (rounds: number) => [
  'Each question has a real answer most people won’t know.',
  'Write a fake answer that sounds true. Everyone else does too.',
  'Then pick the real one from the list. 1,000 points for finding the truth, 500 for every player your fake fools.',
  `Each round counts more: round 2 double, round 3 triple${rounds >= 4 ? `, round 4 ${timesWord(4)}` : ''}. Round ${rounds} is about players here who answer a prompt.`,
];
const lastRound = (st: DcState) => st.rounds ?? 3;

export default function DontCrack() {
  const { night } = useLocalSearchParams<{ night: string }>();
  const id = Number(night) || null;
  const { st, left, reload } = useNight(id);
  useConfirmCheckin(st ?? null, reload);
  useBreakReminder(st ?? null);
  const photo = usePhotoUrls(st?.joined ? id : null, [
    st?.me?.photo, st?.question?.about_photo,
    ...(st?.reveal ?? []).flatMap((r) => [...(r.author_photos ?? []), ...(r.fooled_photos ?? [])]),
    ...(st?.half_winners ?? []).flatMap((w) => w.authors.map((a) => a.photo)),
  ]);

  if (st === undefined) return <Screen tabs={false}><ActivityIndicator style={{ marginTop: 80 }} /></Screen>;
  if (st === null) {
    return (
      <Screen tabs={false}>
        <Title>Game night</Title>
        <ThemedText>{DC_REASON.not_found}</ThemedText>
        <Button kind="quiet" label="Back" onPress={() => router.back()} />
      </Screen>
    );
  }
  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow label={`Liebation · ${st.venue}`}><Dot w="lie·bation" />{` · ${st.venue.toUpperCase()}`}</Eyebrow>
        <Header st={st} left={left} />
      </View>
      {!st.joined ? <Join st={st} onJoined={reload} />
        : st.status === 'cancelled' ? <ThemedText>This game night was cancelled.</ThemedText>
        : st.status === 'finished' ? <Final st={st} left={left} reload={reload} />
        : st.status === 'paused' ? <Paused st={st} photo={photo} />
        : st.phase === 'lobby' || st.status === 'lobby' || st.status === 'scheduled' ? <Lobby st={st} left={left} reload={reload} />
        : st.phase === 'write' ? <Write key={st.question?.id} st={st} reload={reload} photo={photo} />
        : st.phase === 'vote' ? <Vote key={st.question?.id} st={st} reload={reload} photo={photo} />
        : st.phase === 'reveal' ? <Reveal key={st.question?.id} st={st} photo={photo} />
        : st.phase === 'scores' ? <Scores st={st} />
        : st.phase === 'break' ? <Break st={st} reload={reload} />
        : st.phase === 'halflie' ? <HalfLieWinner st={st} photo={photo} />
        : null}
      {st.joined && !['finished', 'cancelled'].includes(st.status) && <LeaveButton st={st} />}
      {st.staff && <Button kind="quiet" label="Staff controls ›" onPress={() => router.push({ pathname: '/dc-admin', params: { night: String(st.night_id) } })} />}
    </Screen>
  );
}

/** Joining starts the check-in's 15-minute dwell. Confirm it here once the time is up, so players
 * don't have to leave the game for the check-in screen. Tries again every minute until it counts. */
function useConfirmCheckin(st: DcState | null, reload: () => void) {
  const c = st?.checkin;
  useEffect(() => {
    if (!c || c.status !== 'pending') return;
    let gone = false;
    const attempt = async () => {
      if (gone || Date.now() < new Date(c.ready_at).getTime()) return;
      const fix = await currentFix().catch(() => null);
      if (!fix || gone) return;
      const r = await confirmCheckIn(c.id, fix).catch(() => null);
      if (r && 'ok' in r && r.ok) reload();
    };
    const first = setTimeout(attempt, Math.max(0, new Date(c.ready_at).getTime() - Date.now()) + 2000);
    const again = setInterval(attempt, 60000);
    return () => { gone = true; clearTimeout(first); clearInterval(again); };
  }, [c?.id, c?.status, c?.ready_at, reload]); // eslint-disable-line react-hooks/exhaustive-deps
}

function LeaveButton({ st }: { st: DcState }) {
  const [busy, setBusy] = useState(false);
  return (
    <Button kind="quiet" label={busy ? 'Leaving…' : 'Leave game'} disabled={busy} onPress={() =>
      Alert.alert('Leave this game?', 'Your score will be kept but you can’t win.', [
        { text: 'Stay', style: 'cancel' },
        { text: 'Leave', style: 'destructive', onPress: async () => {
          setBusy(true);
          try {
            await dcLeave(st.night_id);
            cancelBreakReminder(st.night_id);
            router.replace({ pathname: '/venue/[id]', params: { id: st.venue_id } });
          } catch (e) {
            setBusy(false);
            Alert.alert('Couldn’t leave', e instanceof Error ? e.message : String(e));
          }
        } },
      ])} />
  );
}

type PhotoFn = (k: string | null | undefined) => string | null;

function Header({ st, left }: { st: DcState; left: number }) {
  const theme = useTheme();
  const live = st.status === 'live' && ['write', 'vote', 'reveal', 'scores', 'break', 'halflie'].includes(st.phase);
  const label = st.phase === 'break' ? `Break after round ${st.round}`
    : st.phase === 'scores' ? `Scores after round ${st.round}`
    : st.phase === 'halflie' ? 'Lie of the half'
    : live ? `Round ${st.round} · Question ${st.q} of 5` : null;
  return (
    <View style={{ flexDirection: 'row', alignItems: 'center', gap: 10 }}>
      <ThemedText style={{ flex: 1, fontSize: 22, lineHeight: 28, fontWeight: 800 }}>{label ?? 'Game night'}</ThemedText>
      {(live || st.status === 'lobby') && st.ends_at && (
        <ThemedText type="code" style={{ fontSize: 22, lineHeight: 28, color: left <= 5 && live ? theme.brand : theme.text }}
          accessibilityLabel={`${left} seconds left`}>{mmss(left)}</ThemedText>
      )}
    </View>
  );
}

function Join({ st, onJoined }: { st: DcState; onJoined: () => void }) {
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<string | null>(null);
  const [away, setAway] = useState(false);
  // Optional selfie, taken before joining and uploaded right after. Skip hides it; play never waits on it.
  const [selfie, setSelfie] = useState<string | null>(null);
  const [skipped, setSkipped] = useState(false);
  const [camMsg, setCamMsg] = useState<string | null>(null);
  const open = ['lobby', 'live', 'paused'].includes(st.status);
  // On site only: joining needs the phone at the brewery (no room-code joins).
  async function go() {
    setBusy(true); setMsg(null);
    try {
      const at = await currentFix().catch(() => null);
      const r = await dcJoin(st.night_id, at, null);
      if (r.ok) {
        feedback('tap');
        if (selfie && !skipped) {
          const u = await uploadSelfie(st.night_id, selfie).catch(() => ({ ok: false as const, step: 'upload' as const }));
          if (!u.ok) Alert.alert('Photo not added', SELFIE_ERROR[u.step]);
        }
        onJoined();
        return;
      }
      setAway(r.reason === 'too_far' || r.reason === 'mocked');
      setMsg(r.reason === 'not_open' && r.opens_at
        ? `The lobby opens at ${new Date(r.opens_at).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })}.`
        : DC_REASON[r.reason ?? ''] ?? 'Couldn’t join. Try again.');
    } catch (e) { setMsg(e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); }
  }

  return (
    <View style={{ gap: 12 }}>
      <ThemedText>
        {new Date(st.starts_at).toLocaleString(undefined, { weekday: 'long', hour: 'numeric', minute: '2-digit' })} · Free to play · {st.players} joined
      </ThemedText>
      <HowTo rounds={lastRound(st)} />
      {open && canTakeSelfie && !skipped && (
        <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
          <ThemedText style={{ fontWeight: 800 }}>Add a selfie (optional)</ThemedText>
          <ThemedText type="small">Your photo will be shown on the TV in this room tonight.</ThemedText>
          <ThemedText type="small" themeColor="textSecondary">It’s deleted within 24 hours of the game ending. Skip it and you’ll show as your initials.</ThemedText>
          {selfie && <Image source={{ uri: selfie }} accessibilityLabel="Your selfie" style={{ width: 120, height: 120, borderRadius: 60, alignSelf: 'center' }} />}
          <View style={{ flexDirection: 'row', gap: 8 }}>
            <View style={{ flex: 1 }}>
              <Button label={selfie ? 'Retake' : 'Take a selfie'} disabled={busy} onPress={async () => {
                setCamMsg(null);
                const r = await takeSelfie().catch(() => null);
                if (r && 'uri' in r) setSelfie(r.uri);
                else if (r && 'denied' in r) setCamMsg('Camera access is off for Crackem. You can turn it on in Settings, or skip the photo.');
              }} />
            </View>
            <View style={{ flex: 1 }}>
              <Button kind="quiet" label={selfie ? 'No photo' : 'Skip'} onPress={() => { setSelfie(null); setSkipped(true); }} />
            </View>
          </View>
          {camMsg && <ThemedText type="small" themeColor="brand">{camMsg}</ThemedText>}
        </Card>
      )}
      {open && <Button label={busy ? 'Checking your location…' : away ? 'Try my location again' : st.left ? 'Rejoin the game' : 'Join the game'}
        disabled={busy} onPress={go} />}
      {!open && <ThemedText themeColor="textSecondary">The lobby opens an hour before the start.</ThemedText>}
      {msg && <ThemedText themeColor="brand">{msg}</ThemedText>}
      <ThemedText type="small" themeColor="textSecondary">
        You play at the brewery: joining checks your location and starts your check-in. Places and the badge need a confirmed check-in here by the end of the night.
      </ThemedText>
    </View>
  );
}

function HowTo({ rounds }: { rounds: number }) {
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
      <ThemedText style={{ fontWeight: 800 }}>How to play</ThemedText>
      {howTo(rounds).map((t) => <ThemedText key={t} type="small">• {t}</ThemedText>)}
    </Card>
  );
}

/** Player-round opt-in (the last round): pick one prompt and answer it, or skip. */
function PromptPicker({ st, reload, nudge }: { st: DcState; reload: () => void; nudge?: boolean }) {
  const theme = useTheme();
  const [pick, setPick] = useState<DcPrompt | null>(null);
  const [answer, setAnswer] = useState('');
  const [msg, setMsg] = useState<string | null>(null);
  const last = lastRound(st);
  if (!st.prompts || (st.round ?? 0) >= last) return null;
  if (st.me?.prompt_id) {
    return (
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
        <ThemedText style={{ fontWeight: 700 }}>You’re in the running for round {last}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">Your answer: “{st.me.prompt_answer}”. If you’re picked, everyone tries to guess it.</ThemedText>
        <Button kind="quiet" label="Take my answer back" onPress={() => dcSetPrompt(st.night_id, null, null).then(reload)} />
      </Card>
    );
  }
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 17, color: theme.text, backgroundColor: theme.background };
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
      <ThemedText style={{ fontWeight: 800 }}>{nudge ? `Want a question about you in round ${last}?` : `Optional: be a round ${last} question`}</ThemedText>
      <ThemedText type="small" themeColor="textSecondary">
        Pick one and answer it truthfully. If you’re picked, the room tries to spot your real answer, and you earn the average of what they score.
        {st.optin_goal && st.optins !== undefined ? ` ${st.optins} of ${st.optin_goal} spots taken.` : ''}
      </ThemedText>
      {!pick ? st.prompts.map((p) => (
        <Pressable key={p.id} accessibilityRole="button" onPress={() => setPick(p)}
          style={{ minHeight: 44, justifyContent: 'center', paddingHorizontal: 12, borderRadius: 12, borderWidth: 1, borderColor: theme.line }}>
          <ThemedText>{p.text}</ThemedText>
        </Pressable>
      )) : (
        <>
          <ThemedText style={{ fontWeight: 700 }} nativeID="lbl-prompt">{pick.text}</ThemedText>
          <TextInput accessibilityLabelledBy="lbl-prompt" style={input} value={answer} onChangeText={setAnswer} maxLength={60}
            placeholder="Your true answer" placeholderTextColor={theme.textSecondary} />
          <Button label="Save" disabled={!answer.trim()} onPress={async () => {
            const r = await dcSetPrompt(st.night_id, pick.id, answer).catch(() => ({ ok: false, reason: 'closed' }));
            if (r.ok) { setMsg(null); reload(); } else setMsg(DC_REASON[r.reason ?? ''] ?? 'Couldn’t save that.');
          }} />
          <Button kind="quiet" label="Pick a different one" onPress={() => { setPick(null); setAnswer(''); }} />
        </>
      )}
      {msg && <ThemedText type="small" themeColor="brand">{msg}</ThemedText>}
    </Card>
  );
}

function Lobby({ st, left, reload }: { st: DcState; left: number; reload: () => void }) {
  const waiting = left === 0;
  return (
    <View style={{ gap: 12 }}>
      <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
        <ThemedText type="code" themeColor="amberInk" style={{ fontSize: 40, lineHeight: 48 }}>{st.players}</ThemedText>
        <ThemedText style={{ fontWeight: 700 }}>{st.players === 1 ? 'player in' : 'players in'}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">
          {waiting ? 'Waiting for at least 3 players to start.' : `Starts in ${mmss(left)}.`}
        </ThemedText>
      </Card>
      <FooledLine st={st} />
      <TonightsSpecial text={st.promo} />
      {canTakeSelfie && st.me && !st.me.photo_set && <LobbySelfie st={st} reload={reload} />}
      <HowTo rounds={lastRound(st)} />
      <PromptPicker st={st} reload={reload} />
    </View>
  );
}

/** Joined without a photo: one more chance in the lobby. Easy to ignore. */
function LobbySelfie({ st, reload }: { st: DcState; reload: () => void }) {
  const [msg, setMsg] = useState<string | null>(null);
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
      <ThemedText style={{ fontWeight: 700 }}>Want your face on the TV? (optional)</ThemedText>
      <ThemedText type="small">Your photo will be shown on the TV in this room tonight.</ThemedText>
      <Button kind="quiet" label="Take a selfie" onPress={async () => {
        setMsg(null);
        const r = await takeSelfie().catch(() => null);
        if (r && 'denied' in r) { setMsg('Camera access is off for Crackem. You can turn it on in Settings.'); return; }
        if (!r) return;
        const u = await uploadSelfie(st.night_id, r.uri).catch(() => ({ ok: false as const, step: 'upload' as const }));
        if (u.ok) reload(); else setMsg(SELFIE_ERROR[u.step]);
      }} />
      {msg && <ThemedText type="small" themeColor="brand">{msg}</ThemedText>}
    </Card>
  );
}

function QuestionCard({ st, photo }: { st: DcState; photo?: PhotoFn }) {
  if (!st.question) return null;
  const about = st.question.about;
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
      {about && (
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 10 }}>
          <DcAvatar name={about} url={photo ? photo(st.question.about_photo) : null} size={48} />
          <ThemedText type="smallBold" themeColor="amberInk">ABOUT {about.toUpperCase()}</ThemedText>
        </View>
      )}
      <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>{st.question.text}</ThemedText>
      {st.question.multiplier > 1 && <ThemedText type="small" themeColor="textSecondary">Points x{st.question.multiplier}</ThemedText>}
    </Card>
  );
}

function Write({ st, reload, photo }: { st: DcState; reload: () => void; photo: PhotoFn }) {
  const theme = useTheme();
  // Keyed by question: a new question starts empty, reopening the app shows the saved fake.
  const [text, setText] = useState(st.my_fake ?? '');
  const [msg, setMsg] = useState<{ t: string; bad: boolean } | null>(null);
  const [busy, setBusy] = useState(false);
  const qid = st.question?.id;
  if (st.me?.subject) {
    return <View style={{ gap: 12 }}><QuestionCard st={st} photo={photo} /><ThemedText style={{ fontWeight: 700 }}>This one’s about you. Sit back and see who can tell.</ThemedText></View>;
  }
  if (!st.me?.active) {
    return <View style={{ gap: 12 }}><QuestionCard st={st} photo={photo} /><ThemedText>You’re in. You’ll play from the next question.</ThemedText></View>;
  }
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 14, fontSize: 19, color: theme.text, backgroundColor: theme.backgroundElement };
  async function send() {
    setBusy(true);
    try {
      const r = await dcSubmitFake(qid!, text);
      if (r.ok) { feedback('tap'); setMsg({ t: 'Locked in. You can change it until time’s up.', bad: false }); reload(); }
      else setMsg({ t: DC_REASON[r.reason ?? ''] ?? 'Try something else.', bad: true });
    } catch { setMsg({ t: 'Couldn’t send. Try again.', bad: true }); }
    finally { setBusy(false); }
  }
  return (
    <View style={{ gap: 12 }}>
      <QuestionCard st={st} photo={photo} />
      <ThemedText type="smallBold" nativeID="lbl-fake">Write a fake answer that sounds true</ThemedText>
      <TextInput accessibilityLabelledBy="lbl-fake" style={input} value={text} onChangeText={(t) => { setText(t); setMsg(null); }}
        maxLength={60} autoCorrect={false} returnKeyType="send" onSubmitEditing={send} placeholder="Your fake answer"
        placeholderTextColor={theme.textSecondary} />
      <Button label={st.my_fake ? 'Change my answer' : 'Lock it in'} disabled={busy || !text.trim()} onPress={send} />
      {msg && <ThemedText themeColor={msg.bad ? 'brand' : 'hop'}>{msg.t}</ThemedText>}
      {st.of ? <ThemedText type="small" themeColor="textSecondary">{st.done ?? 0} of {st.of} answers in</ThemedText> : null}
    </View>
  );
}

function Vote({ st, reload, photo }: { st: DcState; reload: () => void; photo: PhotoFn }) {
  const theme = useTheme();
  const [picked, setMine] = useState<string | null>(null);   // keyed by question
  const mine = picked ?? st.my_vote ?? null;
  if (st.me?.subject) return <View style={{ gap: 12 }}><QuestionCard st={st} photo={photo} /><ThemedText style={{ fontWeight: 700 }}>Everyone’s guessing your answer now.</ThemedText></View>;
  if (!st.options?.length) return <View style={{ gap: 12 }}><QuestionCard st={st} photo={photo} /><ThemedText>You’ll play from the next question.</ThemedText></View>;
  return (
    <View style={{ gap: 10 }}>
      <QuestionCard st={st} photo={photo} />
      <ThemedText type="smallBold">Which one is the truth?</ThemedText>
      {st.options.map((o) => {
        const on = mine === o.id;
        return (
          <Pressable key={o.id} accessibilityRole="radio" accessibilityState={{ checked: on }}
            onPress={async () => {
              setMine(o.id); feedback('tap');
              const r = await dcVote(st.question!.id, o.id).catch(() => ({ ok: false }));
              if (!r.ok) reload();
            }}
            style={({ pressed }) => ({ minHeight: 52, justifyContent: 'center', paddingHorizontal: 16, borderRadius: 14, borderWidth: 2,
              borderColor: on ? theme.amber : theme.line, backgroundColor: on ? theme.amber : theme.backgroundElement, opacity: pressed ? 0.7 : 1 })}>
            <ThemedText style={{ fontWeight: 700, color: on ? '#1f1a14' : theme.text }}>{o.text}</ThemedText>
          </Pressable>
        );
      })}
      {st.of ? <ThemedText type="small" themeColor="textSecondary">{st.done ?? 0} of {st.of} votes in</ThemedText> : null}
    </View>
  );
}

/** Fakes one by one with who wrote them and who fell for them, then the truth. */
function Reveal({ st, photo }: { st: DcState; photo: PhotoFn }) {
  const theme = useTheme();
  const items = st.reveal ?? [];
  const [shown, setShown] = useState(1);   // keyed by question
  useEffect(() => {
    const t = setInterval(() => setShown((n) => Math.min(n + 1, items.length)), 3500);
    return () => clearInterval(t);
  }, [items.length]);
  return (
    <View style={{ gap: 10 }}>
      <QuestionCard st={st} photo={photo} />
      {items.slice(0, shown).map((it: DcRevealItem) => {
        const truth = it.kind === 'truth';
        const mineVote = st.my_vote === it.id;
        return (
          <Card key={it.id} style={{ flexDirection: 'column', alignItems: 'stretch', gap: 4,
            ...(truth ? { borderColor: theme.hop, borderWidth: 2 } : {}) }}>
            <ThemedText type="smallBold" themeColor={truth ? 'hop' : 'textSecondary'}>
              {truth ? 'THE TRUTH' : it.kind === 'house' ? 'HOUSE LIE' : `LIE BY ${it.authors.join(' & ').toUpperCase()}`}
            </ThemedText>
            {it.kind === 'player' && <DcFaces names={it.authors} keys={it.author_photos} photo={photo} size={40} />}
            <ThemedText style={{ fontSize: 20, lineHeight: 26, fontWeight: 800 }}>{it.text}</ThemedText>
            <DcFaces names={it.fooled} keys={it.fooled_photos} photo={photo} />
            <ThemedText type="small" themeColor="textSecondary">
              {it.fooled.length ? `${truth ? 'Found by' : 'Fooled'}: ${it.fooled.join(', ')}` : truth ? 'Nobody found it.' : 'Fooled nobody.'}
              {mineVote ? ' (your pick)' : ''}
            </ThemedText>
          </Card>
        );
      })}
      {shown >= items.length && st.my_points != null && (
        <ThemedText style={{ fontWeight: 800 }}>+{st.my_points.toLocaleString()} points this question · {st.me?.score.toLocaleString()} total</ThemedText>
      )}
    </View>
  );
}

function Board({ rows }: { rows: DcBoardRow[] }) {
  const theme = useTheme();
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 0, padding: 0 }}>
      {rows.map((r) => (
        <View key={r.rank} style={{ flexDirection: 'row', gap: 10, paddingVertical: 10, paddingHorizontal: 14, borderBottomWidth: 1, borderColor: theme.line,
          backgroundColor: r.me ? theme.backgroundElement : 'transparent' }}>
          <ThemedText type="code" style={{ width: 28 }}>{r.rank}</ThemedText>
          <ThemedText style={{ flex: 1, fontWeight: r.me ? 800 : 400 }} numberOfLines={1}>{r.name}{r.me ? ' (you)' : ''}</ThemedText>
          <ThemedText type="code">{r.score.toLocaleString()}</ThemedText>
        </View>
      ))}
    </Card>
  );
}

/** "Round 3 is next. It counts triple." */
function NextRound({ st }: { st: DcState }) {
  const next = st.next_round ?? st.round + 1;
  return (
    <ThemedText>
      Your score: {st.me?.score.toLocaleString()}{st.my_rank ? ` · ${ordinal(st.my_rank)} place` : ''}. Round {next} is next. It counts {timesWord(st.next_mult ?? next)}.
    </ThemedText>
  );
}

/** The short screen between rounds: lie·derboard and what's next. No promos. */
function Scores({ st }: { st: DcState }) {
  return (
    <View style={{ gap: 12 }}>
      <Heading label="Liederboard"><Dot w="lie·derboard" /></Heading>
      {st.leaderboard && <Board rows={st.leaderboard} />}
      <NextRound st={st} />
    </View>
  );
}

function Break({ st, reload }: { st: DcState; reload: () => void }) {
  return (
    <View style={{ gap: 12 }}>
      <HalfLieVote st={st} reload={reload} />
      <Heading label="Liederboard"><Dot w="lie·derboard" /></Heading>
      {st.leaderboard && <Board rows={st.leaderboard} />}
      <NextRound st={st} />
      <BreakPromo st={st} />
      <PromptPicker st={st} reload={reload} nudge={(st.optins ?? 0) < (st.optin_goal ?? 5)} />
    </View>
  );
}

/** Lie of the half: tap the funniest lie from the first half. No points; changeable until the break ends. */
function HalfLieVote({ st, reload }: { st: DcState; reload: () => void }) {
  const theme = useTheme();
  const [mine, setMine] = useState<string | null>(st.half_lie?.my_vote ?? null);
  const h = st.half_lie;
  if (!h || h.options.length < 2) return null;
  const chosen = mine ?? h.my_vote;
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
      <ThemedText style={{ fontWeight: 800 }}>Lie of the half</ThemedText>
      <ThemedText type="small" themeColor="textSecondary">Tap the funniest lie so far. The winner goes on the TV when the break ends. Just for fun, no points.</ThemedText>
      {h.options.map((o) => {
        const on = chosen === o.id;
        return (
          <Pressable key={o.id} accessibilityRole="button" accessibilityState={{ selected: on }}
            onPress={async () => {
              setMine(o.id); feedback('tap');
              const r = await dcHalfVote(st.night_id, o.id).catch(() => ({ ok: false }));
              if (!r.ok) { setMine(null); reload(); }
            }}
            style={{ gap: 2, padding: 12, borderRadius: 12, borderWidth: on ? 2 : 1, borderColor: on ? theme.amber : theme.line }}>
            <ThemedText style={{ fontWeight: 700 }}>{on ? '✓ ' : ''}“{o.text}”</ThemedText>
            <ThemedText type="small" themeColor="textSecondary">{o.question}</ThemedText>
          </Pressable>
        );
      })}
    </Card>
  );
}

/** The 10 seconds after the break: the winning lie (or lies, on a tie). */
function HalfLieWinner({ st, photo }: { st: DcState; photo: PhotoFn }) {
  const w = st.half_winners ?? [];
  return (
    <View style={{ gap: 12 }}>
      <Heading label="Lie of the half">Lie of the half</Heading>
      {w.map((x) => (
        <Card key={x.text + x.question} style={{ flexDirection: 'column', alignItems: 'stretch', gap: 6 }}>
          <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>“{x.text}”</ThemedText>
          <ThemedText type="small" themeColor="textSecondary">{x.question}</ThemedText>
          <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8, flexWrap: 'wrap' }}>
            {x.authors.map((a) => (
              <View key={a.name} style={{ flexDirection: 'row', alignItems: 'center', gap: 6 }}>
                <DcAvatar name={a.name} url={photo(a.photo)} size={32} />
                <ThemedText style={{ fontWeight: 700 }}>{a.name}</ThemedText>
              </View>
            ))}
            <ThemedText type="small" themeColor="textSecondary">· {x.votes} {x.votes === 1 ? 'vote' : 'votes'}</ThemedText>
          </View>
        </Card>
      ))}
      <ThemedText>Round {(st.next_round ?? st.round + 1)} starts in a moment.</ThemedText>
    </View>
  );
}

/** Lobby: "You've fooled 37 people. 13 more to 50." */
function FooledLine({ st }: { st: DcState }) {
  const f = st.fooled;
  if (!f) return null;
  return (
    <ThemedText style={{ fontWeight: 700 }}>
      {f.all > 0 ? `You’ve fooled ${f.all.toLocaleString()} ${f.all === 1 ? 'person' : 'people'}. ${f.to_next} more to ${f.next}.` : 'Fool your first player tonight.'}
    </ThemedText>
  );
}

/** The brewery's optional special for the night (the schedule form's text box). Blank shows nothing. */
function TonightsSpecial({ text }: { text?: string | null }) {
  if (!text) return null;
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
      <ThemedText type="smallBold" themeColor="amberInk">TONIGHT’S SPECIAL</ThemedText>
      <ThemedText>{text}</ThemedText>
    </Card>
  );
}

// The brewery's promo text and the image the TV is on now (small, not a slideshow).
function BreakPromo({ st }: { st: DcState }) {
  const [offset] = useState(() => new Date(st.server_now).getTime() - Date.now());
  const img = currentPromo(st.promos, offset);
  if (!st.promo && !img) return null;
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 10 }}>
      {st.promo ? <ThemedText type="smallBold" themeColor="amberInk">TONIGHT’S SPECIAL</ThemedText> : null}
      {st.promo ? <ThemedText>{st.promo}</ThemedText> : null}
      {img ? <Image source={{ uri: img.url }} contentFit="contain" accessibilityLabel={`Promotion from ${st.venue}`}
        style={{ width: '100%', aspectRatio: img.w && img.h ? Math.max(0.8, img.w / img.h) : 1.5, borderRadius: 8 }} /> : null}
    </Card>
  );
}

function Paused({ st, photo }: { st: DcState; photo: PhotoFn }) {
  return (
    <View style={{ gap: 12 }}>
      <QuestionCard st={st} photo={photo} />
      <ThemedText style={{ fontWeight: 800 }}>Paused by staff. The clock picks up where it stopped.</ThemedText>
    </View>
  );
}

function Final({ st, left, reload }: { st: DcState; left: number; reload: () => void }) {
  const me = st.me!;
  return (
    <View style={{ gap: 12 }}>
      <Rematch st={st} left={left} reload={reload} />
      {st.title && st.winner && (
        <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
          <ThemedText type="smallBold" themeColor="amberInk">{st.title.toUpperCase()}</ThemedText>
          <ThemedText style={{ fontSize: 26, lineHeight: 32, fontWeight: 800 }}>{st.winner}</ThemedText>
        </Card>
      )}
      {st.top?.map((t) => <ThemedText key={t.place} style={{ fontWeight: 700 }}>{['🥇', '🥈', '🥉'][t.place - 1]} {t.name} · {t.score.toLocaleString()}</ThemedText>)}
      <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 4 }}>
        <ThemedText style={{ fontWeight: 800 }}>You: {me.score.toLocaleString()} points{me.place ? ` · ${ordinal(me.place)} place` : ''}</ThemedText>
        {st.fooled && (
          <ThemedText>
            You fooled {st.fooled.tonight} tonight{st.fooled.test_venue ? '' : ` (${st.fooled.all.toLocaleString()} all time)`}.
          </ThemedText>
        )}
        {st.fooled?.passed ? <ThemedText themeColor="hop" style={{ fontWeight: 800 }}>You passed {st.fooled.passed} people fooled!</ThemedText> : null}
        {st.fooled?.test_venue && <ThemedText type="small" themeColor="textSecondary">Test brewery nights don’t count toward your all-time total.</ThemedText>}
        {st.best_lie && <ThemedText>Your best lie: “{st.best_lie.text}” fooled {st.best_lie.fooled} {st.best_lie.fooled === 1 ? 'player' : 'players'}.</ThemedText>}
        {st.badge_earned && <ThemedText themeColor="hop">Top 3 finish: it counts toward your Straight Face badge.</ThemedText>}
        {me.eligible === false && (
          <ThemedText type="small" themeColor="textSecondary">
            {st.staff
              // Staff (Crackem admins) play for fun and never take a place, whatever their check-in.
              ? 'You’re playing as Crackem staff, so your score stays on the board but doesn’t take a place.'
              : 'Your check-in here wasn’t confirmed by the end of the night, so your score stays on the board but doesn’t take a place.'}
          </ThemedText>
        )}
      </Card>
      {st.league && (
        <Pressable accessibilityRole="button" onPress={() => router.push('/dc-league')}>
          <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
            <ThemedText style={{ fontWeight: 800 }}>This month in {st.league.market}: #{st.league.rank} of {st.league.of}</ThemedText>
            <ThemedText type="small" themeColor="textSecondary">Your best 3 nights count. See the city league ›</ThemedText>
          </Card>
        </Pressable>
      )}
      {st.leaderboard && <Board rows={st.leaderboard} />}
      <Button kind="quiet" label="Close" onPress={() => router.back()} />
    </View>
  );
}

/** "Play again?" after the final screen. Yes voters move into the rematch lobby by themselves. */
function Rematch({ st, left, reload }: { st: DcState; left: number; reload: () => void }) {
  const r = st.rematch;
  const [busy, setBusy] = useState(false);
  const target = r?.state === 'created' && r.in_rematch ? r.night_id : null;
  useEffect(() => {
    if (target) router.replace({ pathname: '/dontcrack', params: { night: String(target) } });
  }, [target]);
  if (!r) return null;
  const vote = async (yes: boolean, ad: boolean | null = null) => {
    setBusy(true);
    try {
      const res = await dcRematchVote(st.night_id, yes, ad);
      if (!res.ok) Alert.alert('Couldn’t vote', DC_REASON[res.reason ?? ''] ?? 'Voting has closed.');
      feedback('tap');
      reload();
    } catch (e) {
      Alert.alert('Couldn’t vote', e instanceof Error ? e.message : String(e));
    } finally { setBusy(false); }
  };
  if (r.state === 'declined') {
    return (
      <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
        <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>Thanks for playing!</ThemedText>
        {r.reason === 'closing' && <ThemedText type="small" themeColor="textSecondary">No time for a rematch before closing.</ThemedText>}
      </Card>
    );
  }
  if (r.state === 'created') {
    return (
      <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 8 }}>
        <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>Rematch is on!</ThemedText>
        {r.night_id && !r.in_rematch && (
          <Button label="Join the rematch" onPress={() => router.replace({ pathname: '/dontcrack', params: { night: String(r.night_id) } })} />
        )}
      </Card>
    );
  }
  const pick = (on: boolean, label: string, yes: boolean, ad: boolean | null) => (
    <View style={{ flex: 1 }}><Button kind={on ? 'primary' : 'quiet'} label={on ? `✓ ${label}` : label} disabled={busy} onPress={() => vote(yes, ad)} /></View>
  );
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 10 }}>
      <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>Play again?</ThemedText>
      <ThemedText>
        {r.yes} of {r.need} needed want a rematch{left > 0 ? ` · decided in ${mmss(left)}` : ''}
      </ThemedText>
      {r.can_vote ? (
        <>
          <View style={{ flexDirection: 'row', gap: 10 }}>
            {pick(r.my_vote === true, 'Yes', true, r.my_after_dark)}
            {pick(r.my_vote === false, 'No', false, null)}
          </View>
          {r.my_vote === true && r.after_dark_allowed && (
            <>
              <ThemedText style={{ fontWeight: 700 }}>Make the rematch After dark?</ThemedText>
              <ThemedText type="small" themeColor="textSecondary">Everyone who says Yes has to agree, and staff approve it.</ThemedText>
              <View style={{ flexDirection: 'row', gap: 10 }}>
                {pick(r.my_after_dark === true, 'Yes', true, true)}
                {pick(r.my_after_dark === false, 'No', true, false)}
              </View>
            </>
          )}
        </>
      ) : (
        <ThemedText type="small" themeColor="textSecondary">Only players still in this game can vote.</ThemedText>
      )}
    </Card>
  );
}

const ordinal = (n: number) => `${n}${['th', 'st', 'nd', 'rd'][(n % 100 > 10 && n % 100 < 14) ? 0 : Math.min(n % 10, 4) % 4] ?? 'th'}`;
