import { router, useFocusEffect } from 'expo-router';
import { useCallback, useEffect, useState } from 'react';
import { Alert, Pressable, Switch, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { breweriesSupported, deleteMyAccount, myBoardName, nicknameAvailable, setBoardName, type BoardName, flagOn, isAdmin, myBadges, placeTestVenue, sendCode, verifyCode, yearInReview, type MyBadges, type YearReview } from '@/lib/api';
import { BadgeCap } from '@/components/badge-cap';
import { dcLeagueMarkets, dcMyLiebation } from '@/lib/dontcrack';
import { arrivalsOn, disableArrivals, enableArrivals } from '@/lib/arrivals';

import { supabase } from '@/lib/supabase';
import { currentFix } from '@/lib/use-location';
import { useSession } from '@/lib/use-session';
import { LinkEmail } from '@/components/link-email';
import { SocialSignIn } from '@/components/social-sign-in';
import { HIDDEN_APPLE_EMAIL } from '@/lib/social-auth';
import { useTheme } from '@/hooks/use-theme';
import { setSoundsOn, soundsAvailable, useSoundsOn } from '@/lib/feedback';

export default function You() {
  const { session } = useSession();
  return (
    <Screen>
      <View style={{ gap: 4 }}>
        <Eyebrow>YOU</Eyebrow>
        <Title>{session ? 'Your account' : 'Sign in'}</Title>
      </View>
      {session ? <Account email={session.user.email ?? ''} /> : <><Settings /><SignIn /></>}
    </Screen>
  );
}

function SignIn() {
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

  return (
    <View style={{ gap: 12 }}>
      <ThemedText themeColor="textSecondary">
        Already used Crackem? Sign in with the same email you used before and your history comes with you.
      </ThemedText>
      <SocialSignIn busy={busy} setBusy={setBusy} />
      <ThemedText type="smallBold" nativeID="email-label">Email</ThemedText>
      <TextInput accessibilityLabelledBy="email-label" style={input} value={email} onChangeText={setEmail}
        autoCapitalize="none" autoComplete="email" keyboardType="email-address" editable={!sent} />
      {sent && (
        <>
          <ThemedText type="small" themeColor="hop">Code sent to {email.trim()}. It can take a minute; check spam too.</ThemedText>
          <ThemedText type="smallBold" nativeID="code-label">Code</ThemedText>
          <TextInput accessibilityLabelledBy="code-label" style={input} value={code} onChangeText={setCode}
            keyboardType="number-pad" autoComplete="one-time-code" maxLength={10} />
        </>
      )}
      <Button
        disabled={busy}
        label={sent ? 'Sign in' : 'Email me a code'}
        onPress={() => run(async () => {
          if (!sent) { await sendCode(email.trim()); setSent(true); }
          else await verifyCode(email.trim(), code.trim());
        })}
      />
      <ThemedText type="small" themeColor="textSecondary">You must be 21 or older to use Crackem.</ThemedText>
    </View>
  );
}

function Account({ email }: { email: string }) {
  const [supported, setSupported] = useState<number | null>(null);
  // Refresh whenever the tab comes back into view (after a check-in elsewhere).
  // Plus only shows while brewery incentives are switched on (it's what Plus unlocks).
  const [plusOn, setPlusOn] = useState(false);
  const [admin, setAdmin] = useState(false);
  const [year, setYear] = useState<YearReview | null>(null);
  const [badges, setBadges] = useState<MyBadges | null>(null);
  const [league, setLeague] = useState(false);
  const [lie, setLie] = useState<Awaited<ReturnType<typeof dcMyLiebation>>>(null);
  useFocusEffect(useCallback(() => {
    dcLeagueMarkets().then((m) => setLeague(m.length > 0)).catch(() => {});
    dcMyLiebation().then(setLie).catch(() => {});
    myBadges().then(setBadges).catch(() => {});
    isAdmin().then(setAdmin);
    yearInReview().then(setYear).catch(() => {});
    breweriesSupported().then(setSupported).catch(() => {});
    flagOn('brewery_incentives').then(setPlusOn).catch(() => {});
  }, []));
  return (
    <View style={{ gap: 12 }}>
      <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
        <ThemedText type="code" themeColor="amberInk" style={{ fontSize: 40, lineHeight: 48 }}>{supported ?? '–'}</ThemedText>
        <ThemedText style={{ fontWeight: 700 }}>{supported === 1 ? 'brewery supported' : 'breweries supported'}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">Each brewery you check into counts once.</ThemedText>
      </Card>
      {HIDDEN_APPLE_EMAIL.test(email) && <LinkEmail />}
      {badges && <BadgesRow b={badges} />}
      {year && year.visits > 0 && <YearCard y={year} />}
      {lie && lie.played > 0 && (
        // Liebation: people you've fooled, all time (real breweries), and the next milestone.
        <Card style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2 }}>
          <ThemedText type="smallBold" themeColor="amberInk">LIEBATION</ThemedText>
          <ThemedText style={{ fontSize: 22, lineHeight: 28, fontWeight: 800 }}>People you’ve fooled: {lie.fooled.toLocaleString()}</ThemedText>
          <ThemedText type="small" themeColor="textSecondary">{lie.to_next} more to {lie.next}</ThemedText>
        </Card>
      )}
      {league && <Button kind="quiet" label="Liebation city league ›" onPress={() => router.push('/dc-league')} />}
      <BoardNameSetting />
      <Settings />
      {plusOn && <Button kind="quiet" label="Crackem Plus ›" onPress={() => router.push('/plus')} />}
      {admin && <Button kind="quiet" label="Put my test brewery here" onPress={() => putTestBrewery()} />}
      {admin && <Button kind="quiet" label="Test brewery testers ›" onPress={() => router.push('/testers')} />}
      {admin && !year && <Button kind="quiet" label="Preview year in review" onPress={() => router.push('/year')} />}
      {admin && <Button kind="quiet" label="Opening screen quotes ›" onPress={() => router.push('/splash-admin')} />}
      {admin && <Button kind="quiet" label="Trivia questions ›" onPress={() => router.push('/trivia-admin')} />}
      {admin && <Button kind="quiet" label="Trivia activity ›" onPress={() => router.push('/trivia-activity')} />}
      {admin && <Button kind="quiet" label="Off-hours check-ins ›" onPress={() => router.push('/offhours')} />}
      {admin && <Button kind="quiet" label="Liebation game nights ›" onPress={() => router.push('/dc-admin')} />}
      <ThemedText>{email}</ThemedText>
      <Button kind="quiet" label="Sign out" onPress={() => supabase.auth.signOut()} />
      <Button kind="quiet" label="Delete my account" onPress={() =>
        Alert.alert('Delete your account?', 'Your check-ins and rewards are deleted, and a Crackem Plus membership is cancelled. Stripe keeps its own record of past payments. This can’t be undone.', [
          { text: 'Cancel', style: 'cancel' },
          { text: 'Delete', style: 'destructive', onPress: () => deleteMyAccount().catch(() => {}) },
        ])} />
    </View>
  );
}

function Settings() {
  return (
    <View style={{ gap: 12 }}>
      <ArrivalSetting />
      {soundsAvailable() && <SoundSetting />}
    </View>
  );
}

function SoundSetting() {
  const theme = useTheme();
  const on = useSoundsOn();
  return (
    <Card style={{ flexDirection: 'column', gap: 4 }}>
      <View style={{ flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', minHeight: 44 }}>
        <ThemedText nativeID="sound-label" style={{ flex: 1 }}>Sounds</ThemedText>
        <Switch accessibilityLabelledBy="sound-label" value={on} onValueChange={setSoundsOn} trackColor={{ true: theme.amber }} />
      </View>
      <ThemedText type="small" themeColor="textSecondary">A short chime when you check in or use an incentive. Stays quiet when your phone is on silent.</ThemedText>
    </Card>
  );
}

function ArrivalSetting() {
  const theme = useTheme();
  const [on, setOn] = useState(false);
  useEffect(() => { arrivalsOn().then(setOn); }, []);
  async function toggle(v: boolean) {
    if (!v) { await disableArrivals(); setOn(false); return; }
    const ok = await enableArrivals().catch(() => false);
    setOn(ok);
    if (!ok) Alert.alert('Location set to “While using”', 'To be checked in automatically, set location to “Always” in your phone’s settings.');
  }
  return (
    <>
      <Heading>Check-ins</Heading>
      <Card style={{ flexDirection: 'column', gap: 4 }}>
        <View style={{ flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', minHeight: 44 }}>
          <ThemedText nativeID="arrive-label" style={{ flex: 1 }}>Check me in automatically</ThemedText>
          <Switch accessibilityLabelledBy="arrive-label" value={on} onValueChange={toggle} trackColor={{ true: theme.amber }} />
        </View>
        <ThemedText type="small" themeColor="textSecondary">
          A check-in counts after 15 minutes at a brewery. With this on, you don’t need to open the app: after
          15 minutes at a brewery we check you in and send you a notification. It only notices arriving at and
          leaving breweries, never where else you go. Needs location set to “Always”.
        </ThemedText>
      </Card>
    </>
  );
}

/** Shows on the You tab from the Monday after December's first weekend to January 31. */
function YearCard({ y }: { y: YearReview }) {
  const top = y.top[0];
  return (
    <Pressable accessibilityRole="button" onPress={() => router.push('/year')}
      style={({ pressed }) => ({ gap: 6, padding: 20, borderRadius: 20, backgroundColor: '#1f1a14', opacity: pressed ? 0.85 : 1 })}>
      <ThemedText type="code" style={{ color: '#f0b85e' }}>YOUR {y.year} ON CRACKEM</ThemedText>
      <ThemedText style={{ color: '#f7f5ef', fontSize: 24, lineHeight: 28, fontWeight: 800 }}>
        {top ? `Your #1: ${top.name}` : `${y.breweries} breweries`}
      </ThemedText>
      <ThemedText style={{ color: '#d9cfbf' }}>
        {y.visits} {y.visits === 1 ? 'visit' : 'visits'} to {y.breweries} {y.breweries === 1 ? 'brewery' : 'breweries'} this year. See your year ›
      </ThemedText>
    </Pressable>
  );
}

/** Staff: a private brewery where you're standing, to try check-ins and incentives without travelling. */
async function putTestBrewery() {
  try {
    const fix = await currentFix();
    const id = await placeTestVenue(fix.lat, fix.lon);
    Alert.alert('Test brewery is here', 'Only you and your testers can see it. Move it any time with this button.', [
      { text: 'Open it', onPress: () => router.push({ pathname: '/venue/[id]', params: { id } }) },
      { text: 'OK', style: 'cancel' },
    ]);
  } catch (e) {
    Alert.alert('Couldn’t place it', e instanceof Error ? e.message : String(e));
  }
}

/** Badge count with the three latest caps; opens the badges page. Shows your title too. */
function BadgesRow({ b }: { b: MyBadges }) {
  const theme = useTheme();
  const latest = b.badges.filter((x) => x.level > 0)
    .sort((x, y) => (y.level_at ?? '').localeCompare(x.level_at ?? '')).slice(0, 3);
  const hasNew = b.badges.some((x) => x.new);
  return (
    <Card href="/badges" style={{ alignItems: 'center' }}>
      <View style={{ flex: 1, gap: 2 }}>
        {b.title && <ThemedText type="smallBold" themeColor="amberInk">{b.title}</ThemedText>}
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 6 }}>
          <ThemedText style={{ fontWeight: 700 }}>Badges · {b.earned} of {b.total}</ThemedText>
          {hasNew && <View accessibilityLabel="new badge" style={{ width: 9, height: 9, borderRadius: 5, backgroundColor: theme.brand }} />}
        </View>
        {b.earned === 0 && <ThemedText type="small" themeColor="textSecondary">See how to earn them</ThemedText>}
      </View>
      <View style={{ flexDirection: 'row' }}>
        {latest.map((x, i) => <View key={x.key} style={{ marginLeft: i ? -12 : 0 }}><BadgeCap k={x.key} earned size={40} /></View>)}
      </View>
      <ThemedText themeColor="textSecondary" style={{ fontSize: 22 }}>›</ThemedText>
    </Card>
  );
}

/** How you appear on leaderboards: a unique nickname, first name + last initial, or hidden. */
function BoardNameSetting() {
  const theme = useTheme();
  const [saved, setSaved] = useState<BoardName | null>(null);
  const [mode, setMode] = useState<BoardName['mode']>('name');
  const [nick, setNick] = useState('');
  const [name, setName] = useState('');
  const [msg, setMsg] = useState<{ text: string; bad: boolean } | null>(null);
  const [busy, setBusy] = useState(false);
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 17, color: theme.text, backgroundColor: theme.background };

  useFocusEffect(useCallback(() => {
    myBoardName().then((b) => { setSaved(b); setMode(b.mode); setNick(b.nickname ?? ''); setName(b.name ?? ''); }).catch(() => {});
  }, []));

  const changed = !!saved && (mode !== saved.mode || nick.trim() !== (saved.nickname ?? '') || name.trim() !== (saved.name ?? ''));

  async function checkNick() {
    const n = nick.trim();
    if (!n || n === (saved?.nickname ?? '')) { setMsg(null); return; }
    const ok = await nicknameAvailable(n).catch(() => null);
    if (ok === true) setMsg({ text: `“${n}” is available.`, bad: false });
    else if (ok === false) setMsg({ text: `“${n}” is taken or can’t be used. Try another.`, bad: true });
  }

  async function save() {
    setBusy(true); setMsg(null);
    try {
      const b = await setBoardName(mode, nick.trim() || null, name.trim() || null);
      setSaved(b); setNick(b.nickname ?? ''); setName(b.name ?? '');
      setMsg({ text: b.shown_as ? `Saved. You’ll show as “${b.shown_as}”.` : 'Saved. Your name is hidden on leaderboards.', bad: false });
    } catch (e) {
      setMsg({ text: e instanceof Error ? e.message : String(e), bad: true });
    } finally { setBusy(false); }
  }

  if (!saved) return null;
  const options: { key: BoardName['mode']; label: string }[] = [
    { key: 'nickname', label: 'Nickname' }, { key: 'name', label: 'Name and initial' }, { key: 'hidden', label: 'Hidden' },
  ];
  return (
    <>
      <Heading>Leaderboard name</Heading>
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
        <ThemedText type="smallBold" nativeID="lbl-nick">Nickname</ThemedText>
        <TextInput accessibilityLabelledBy="lbl-nick" style={input} value={nick} onChangeText={(t) => { setNick(t); setMsg(null); }}
          onBlur={checkNick} placeholder="Pick a nickname" placeholderTextColor={theme.textSecondary}
          autoCapitalize="none" autoCorrect={false} maxLength={20} />
        <ThemedText type="small" themeColor="textSecondary">3 to 20 letters or numbers. No one else can use it.</ThemedText>
        <ThemedText type="smallBold" nativeID="lbl-realname">Your name</ThemedText>
        <TextInput accessibilityLabelledBy="lbl-realname" style={input} value={name} onChangeText={(t) => { setName(t); setMsg(null); }}
          placeholder="First and last name" placeholderTextColor={theme.textSecondary} autoCapitalize="words" maxLength={40} />
        <ThemedText type="smallBold" nativeID="lbl-show">Show me on leaderboards as</ThemedText>
        <View accessibilityRole="radiogroup" accessibilityLabelledBy="lbl-show" style={{ flexDirection: 'row', gap: 8, flexWrap: 'wrap' }}>
          {options.map((o) => {
            const on = mode === o.key;
            return (
              <Pressable key={o.key} accessibilityRole="radio" accessibilityState={{ checked: on }} onPress={() => { setMode(o.key); setMsg(null); }}
                style={{ minHeight: 44, paddingHorizontal: 14, justifyContent: 'center', borderRadius: 22, borderWidth: 1,
                  borderColor: on ? theme.amber : theme.line, backgroundColor: on ? theme.amber : 'transparent' }}>
                <ThemedText type="smallBold" style={on ? { color: '#1f1a14' } : undefined}>{o.label}</ThemedText>
              </Pressable>
            );
          })}
        </View>
        <ThemedText type="small" themeColor="textSecondary">
          {mode === 'nickname' ? `Boards show “${nick.trim() || 'your nickname'}”.`
            : mode === 'name' ? 'Boards show your first name and last initial, like “Ana R.”'
            : 'Your scores still count, but boards don’t show your name.'}
        </ThemedText>
        {msg && <ThemedText type="small" themeColor={msg.bad ? 'brand' : 'hop'}>{msg.text}</ThemedText>}
        {changed && <Button label="Save" disabled={busy} onPress={save} />}
      </Card>
    </>
  );
}
