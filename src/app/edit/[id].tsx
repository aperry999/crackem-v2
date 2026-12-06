import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useMemo, useState } from 'react';
import { Alert, Pressable, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { adminGetIncentive, adminGetSpin, adminSetIncentive, adminSetSpin, adminSetTriviaPrize, triviaStatus, type SpinPrize, adminUpdateVenue, getVenue, isAdmin, type GroupFit, type Venue, type VenueEdit } from '@/lib/api';
import { dayHoursText, parseDayHours, WEEK_DAYS } from '@/lib/format';
import { useTheme } from '@/hooks/use-theme';

// Edit listing: Crackem staff fix a brewery's page. Saved edits stick through the nightly load
// (the server keeps them as overrides), and open suggestions for the brewery count as handled.

type Opt = [string, string];
const YES_NO: Opt[] = [['yes', 'Yes'], ['no', 'No'], ['unknown', 'Not sure']];
const FIT_ITEMS: { group: string; items: { key: keyof GroupFit; label: string; opts: Opt[] }[] }[] = [
  {
    group: 'Food', items: [
      { key: 'kitchen', label: 'Kitchen', opts: [['yes', 'Own kitchen'], ['food_hall', 'In a food hall'], ['food_yes', 'Yes'], ['no', 'No'], ['unknown', 'Not sure']] },
      { key: 'food_trucks', label: 'Food trucks', opts: [['regular', 'Regular'], ['occasional', 'Sometimes'], ['none', 'None'], ['unknown', 'Not sure']] },
    ],
  },
  {
    group: 'Drinks besides beer', items: [
      { key: 'cocktails', label: 'Cocktails', opts: YES_NO },
      { key: 'wine', label: 'Wine', opts: YES_NO },
      { key: 'cider', label: 'Cider', opts: YES_NO },
      { key: 'seltzer', label: 'Seltzer', opts: YES_NO },
      { key: 'na_beer', label: 'NA beer', opts: YES_NO },
      { key: 'mocktails', label: 'Mocktails', opts: YES_NO },
      { key: 'low_abv', label: 'Low-ABV beer', opts: YES_NO },
    ],
  },
  {
    group: 'Seating', items: [
      { key: 'outdoor_seating', label: 'Outdoor seating', opts: YES_NO },
      { key: 'covered_outdoor', label: 'Covered outdoor', opts: YES_NO },
      { key: 'indoor_ac', label: 'Indoor A/C', opts: YES_NO },
    ],
  },
  {
    group: 'Who’s welcome', items: [
      { key: 'dogs', label: 'Dogs', opts: [['welcome', 'Inside'], ['patio_only', 'Patio only'], ['not_allowed', 'No'], ['unknown', 'Not sure']] },
      {
        key: 'kids', label: 'Kids', opts: [['welcome', 'All day'], ['until 17:00', 'Until 5pm'], ['until 18:00', 'Until 6pm'],
          ['until 19:00', 'Until 7pm'], ['until 20:00', 'Until 8pm'], ['until 21:00', 'Until 9pm'], ['adults_only', '21+'], ['unknown', 'Not sure']],
      },
    ],
  },
];

const TEXT_FIELDS: { key: 'name' | 'address' | 'town' | 'website' | 'instagram_handle'; label: string }[] = [
  { key: 'name', label: 'Name' },
  { key: 'address', label: 'Street address' },
  { key: 'town', label: 'Town' },
  { key: 'website', label: 'Website' },
  { key: 'instagram_handle', label: 'Instagram (without @)' },
];

// Incentive choices (Aubrey, Dec 5); "Other" lets staff type their own.
const INC_CHOICES = ['Buy one beer, Get one free', '$1 off your first beer', '$2 off your first beer', '5% off your tab', '10% off your tab'];
const NONE = 'No incentive', OTHER = 'Other';

function fitValue(v: Venue, key: keyof GroupFit) {
  const f = v.group_fit?.[key];
  if (!f) return 'unknown';
  if (key === 'kitchen' && f.value === 'yes' && f.types?.includes('food_hall')) return 'food_hall';
  if (key === 'kitchen' && f.value === 'yes' && f.types?.includes('food_yes')) return 'food_yes';
  return key === 'kids' && f.value === 'welcome' && f.until ? `until ${f.until}` : f.value;
}

function textOf(v: Venue, key: (typeof TEXT_FIELDS)[number]['key']) {
  return ((v as Record<string, unknown>)[key] as string | null) ?? '';
}


/** Starting prizes when a brewery turns Spin Day on; they can edit them before saving. */
const SPIN_DEFAULT = '$1 off | 4\nFree sticker | 4\nNext time! | 5 | no prize';
export default function EditListing() {
  const { id } = useLocalSearchParams<{ id: string }>();
  const theme = useTheme();
  const [allowed, setAllowed] = useState<boolean | null>(null);
  const [venue, setVenue] = useState<Venue | null>(null);
  const [text, setText] = useState<Record<string, string>>({});
  const [status, setStatus] = useState('active');
  const [days, setDays] = useState<Record<string, string>>({});
  const [fit, setFit] = useState<Record<string, string>>({});
  const [busy, setBusy] = useState(false);
  // The brewery's incentive (one per brewery). Empty title = none / turned off.
  const [inc, setInc] = useState({ title: '', details: '', days: '30' });
  const [incBefore, setIncBefore] = useState({ title: '', details: '', days: '30' });
  const [incPick, setIncPick] = useState(NONE);
  const [incOpen, setIncOpen] = useState(false);

  function load(v: Venue) {
    setVenue(v);
    setText(Object.fromEntries(TEXT_FIELDS.map((f) => [f.key, textOf(v, f.key)])));
    setStatus(v.status ?? 'active');
    setDays(dayHoursText(v.hours));
    setFit(Object.fromEntries(FIT_ITEMS.flatMap((g) => g.items).map((i) => [i.key, fitValue(v, i.key)])));
  }

  // Spin Day: on/off, the brewery's day, and its prizes, one per line: "label | weight | no prize".
  const [spinOn, setSpinOn] = useState(false);
  const [spinDays, setSpinDays] = useState<number[]>([2]);
  const [spinText, setSpinText] = useState('');
  const [spinBefore, setSpinBefore] = useState('');

  // Trivia: an optional weekly prize for the top player here (never alcohol).
  const [prize, setPrize] = useState('');
  const [prizeBefore, setPrizeBefore] = useState('');
  const [triviaOn, setTriviaOn] = useState(false);

  useEffect(() => {
    triviaStatus(id).then((t) => { setTriviaOn(!!t); setPrize(t?.prize ?? ''); setPrizeBefore(t?.prize ?? ''); }).catch(() => {});
    isAdmin().then(setAllowed);
    adminGetSpin(id).then((sp) => {
      const t = (sp?.prizes ?? []).map((p) => [p.label, p.weight ?? 1, p.no_prize ? 'no prize' : ''].filter((x) => x !== '').join(' | ')).join('\n');
      setSpinOn(!!sp?.active);
      const d = sp?.spin_days ?? [sp?.spin_dow ?? 2];
      setSpinDays(d);
      setSpinText(t);
      setSpinBefore(JSON.stringify([!!sp?.active, d, t]));
    }).catch(() => {});
    getVenue(id).then(load).catch((e) => Alert.alert('Couldn’t open it', e instanceof Error ? e.message : String(e)));
    adminGetIncentive(id).then((i) => {
      const v = i?.active ? { title: i.title, details: i.details ?? '', days: String(i.redeem_days) } : { title: '', details: '', days: '30' };
      setInc(v);
      setIncBefore(v);
      setIncPick(!v.title ? NONE : INC_CHOICES.includes(v.title) ? v.title : OTHER);
    }).catch(() => {});
  }, [id]);

  const incDays = Number(inc.days);
  const badIncDays = inc.title.trim() !== '' && !(Number.isInteger(incDays) && incDays >= 1 && incDays <= 365);
  const incChanged = inc.title.trim() !== incBefore.title || inc.details.trim() !== incBefore.details || inc.days.trim() !== incBefore.days;

  const spinPrizes: SpinPrize[] = spinText.split('\n').map((l) => l.trim()).filter(Boolean).map((l) => {
    const [label, w, flag] = l.split('|').map((x) => x.trim());
    return { label, weight: Number(w) > 0 ? Number(w) : 1, ...(/^no/i.test(flag ?? '') ? { no_prize: true } : {}) };
  });
  const spinChanged = JSON.stringify([spinOn, spinDays, spinText]) !== spinBefore;
  const badSpin = spinOn && (spinDays.length === 0 || spinPrizes.length < 3 || spinPrizes.length > 8 || spinPrizes.some((p) => !p.label));

  const badDays = useMemo(() => WEEK_DAYS.filter(([k]) => parseDayHours(days[k] ?? '') === null).map(([, d]) => d), [days]);

  function changes(): VenueEdit {
    if (!venue) return {};
    const edit: VenueEdit = {};
    for (const f of TEXT_FIELDS) {
      const now = (text[f.key] ?? '').trim().replace(/^@/, '');
      if (now !== textOf(venue, f.key)) edit[f.key] = now;
    }
    if (status !== (venue.status ?? 'active') && (status === 'active' || status === 'closed')) edit.status = status;
    const before = dayHoursText(venue.hours);
    if (WEEK_DAYS.some(([k]) => (days[k] ?? '').trim() !== (before[k] ?? ''))) {
      const all = WEEK_DAYS.map(([k]) => [k, parseDayHours(days[k] ?? '') ?? []] as const);
      edit.hours = WEEK_DAYS.every(([k]) => !(days[k] ?? '').trim()) ? null : Object.fromEntries(all);
    }
    const f: Record<string, string> = {};
    for (const i of FIT_ITEMS.flatMap((g) => g.items)) if (fit[i.key] !== fitValue(venue, i.key)) f[i.key] = fit[i.key];
    if (Object.keys(f).length) edit.fit = f;
    return edit;
  }

  async function save() {
    const edit = changes();
    if (!Object.keys(edit).length && !incChanged && !spinChanged && prize.trim() === prizeBefore) return router.back();
    setBusy(true);
    try {
      if (Object.keys(edit).length) await adminUpdateVenue(id, edit);
      if (incChanged) await adminSetIncentive(id, inc.title.trim(), inc.details.trim(), incDays || 30);
      if (prize.trim() !== prizeBefore) await adminSetTriviaPrize(id, prize.trim());
      if (spinChanged) await adminSetSpin(id, spinOn, spinDays.length ? spinDays : [2], spinPrizes.length >= 3 ? spinPrizes : null);
      router.back();
    } catch (e) {
      Alert.alert('Couldn’t save', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  const back = (
    <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
      <ThemedText themeColor="amberInk">‹ Back</ThemedText>
    </Pressable>
  );
  if (allowed === false) {
    return (
      <Screen tabs={false}>
        {back}
        <Title>Edit listing</Title>
        <ThemedText>Only Crackem staff can edit listings. Use Suggest an update instead.</ThemedText>
      </Screen>
    );
  }
  if (!venue || allowed === null) return <Screen tabs={false}>{back}<ThemedText>Loading…</ThemedText></Screen>;

  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 17, color: theme.text, backgroundColor: theme.backgroundElement };
  const chip = (selected: boolean) => ({
    minHeight: 40, paddingHorizontal: 12, borderRadius: 20, justifyContent: 'center' as const,
    backgroundColor: selected ? theme.amber : theme.backgroundSelected,
  });
  const chips = (opts: Opt[], value: string, set: (v: string) => void, label: string) => (
    <View accessibilityRole="radiogroup" accessibilityLabel={label} style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
      {opts.map(([v, l]) => (
        <Pressable key={v} accessibilityRole="radio" accessibilityState={{ selected: value === v }} onPress={() => set(v)} style={chip(value === v)}>
          <ThemedText type="smallBold">{l}</ThemedText>
        </Pressable>
      ))}
    </View>
  );

  return (
    <Screen tabs={false}>
      {back}
      <View style={{ gap: 4 }}>
        <Eyebrow>EDIT LISTING</Eyebrow>
        <Title>{venue.name}</Title>
        <ThemedText themeColor="textSecondary" type="small">Your changes stay put: the nightly update won’t overwrite them.</ThemedText>
      </View>

      <Heading>Details</Heading>
      {TEXT_FIELDS.map((f) => (
        <View key={f.key} style={{ gap: 4 }}>
          <ThemedText type="small" nativeID={`lbl-${f.key}`}>{f.label}</ThemedText>
          <TextInput accessibilityLabelledBy={`lbl-${f.key}`} style={input} value={text[f.key] ?? ''} autoCapitalize={f.key === 'website' || f.key === 'instagram_handle' ? 'none' : 'words'}
            autoCorrect={false} keyboardType={f.key === 'website' ? 'url' : 'default'} onChangeText={(t) => setText((s) => ({ ...s, [f.key]: t }))} />
        </View>
      ))}
      <View style={{ gap: 4 }}>
        <ThemedText type="small">Status</ThemedText>
        {status !== 'active' && status !== 'closed' && (
          <ThemedText themeColor="amberInk" type="small">Hidden from the app right now ({status.replace(/_/g, ' ')}). Pick Open to show it.</ThemedText>
        )}
        {chips([['active', 'Open'], ['closed', 'Closed for good']], status, setStatus, 'Status')}
      </View>

      <Heading>Hours</Heading>
      <ThemedText themeColor="textSecondary" type="small">
        Like 3pm-11pm, or 11am-2pm, 5pm-10pm. Leave a day blank or type Closed. Clear every day to go back to the hours on their website.
      </ThemedText>
      {WEEK_DAYS.map(([k, d]) => (
        <View key={k} style={{ flexDirection: 'row', alignItems: 'center', gap: 10 }}>
          <ThemedText style={{ width: 44 }} nativeID={`lbl-${k}`}>{d}</ThemedText>
          <TextInput accessibilityLabelledBy={`lbl-${k}`} style={[input, { flex: 1 }, parseDayHours(days[k] ?? '') === null && { borderColor: theme.amberInk }]}
            value={days[k] ?? ''} placeholder="Closed" placeholderTextColor={theme.textSecondary} autoCapitalize="none" autoCorrect={false}
            onChangeText={(t) => setDays((s) => ({ ...s, [k]: t }))} />
        </View>
      ))}
      {badDays.length > 0 && <ThemedText themeColor="amberInk" type="small">Can’t read the hours for {badDays.join(', ')}.</ThemedText>}

      {FIT_ITEMS.map((g) => (
        <View key={g.group} style={{ gap: 10 }}>
          <Heading>{g.group}</Heading>
          {g.items.map((i) => (
            <View key={i.key} style={{ gap: 4 }}>
              <ThemedText type="small">{i.label}</ThemedText>
              {chips(i.opts, fit[i.key] ?? 'unknown', (v) => setFit((s) => ({ ...s, [i.key]: v })), i.label)}
            </View>
          ))}
        </View>
      ))}

      <Heading>Incentive</Heading>
      <ThemedText themeColor="textSecondary" type="small">
        What the brewery offers Crackem members, like “$1 off your first pint”. Pick “No incentive” for none.
      </ThemedText>
      <View style={{ gap: 4 }}>
        <ThemedText type="small" nativeID="lbl-inc-pick">Incentive</ThemedText>
        <Pressable accessibilityRole="button" accessibilityLabelledBy="lbl-inc-pick" accessibilityState={{ expanded: incOpen }}
          onPress={() => setIncOpen((o) => !o)} style={[input, { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center' }]}>
          <ThemedText>{incPick}</ThemedText>
          <ThemedText themeColor="textSecondary">{incOpen ? '▴' : '▾'}</ThemedText>
        </Pressable>
        {incOpen && (
          <View accessibilityRole="radiogroup" style={{ borderWidth: 1, borderColor: theme.line, borderRadius: 12, overflow: 'hidden' }}>
            {[NONE, ...INC_CHOICES, OTHER].map((c) => (
              <Pressable key={c} accessibilityRole="radio" accessibilityState={{ selected: incPick === c }}
                onPress={() => {
                  setIncPick(c);
                  setIncOpen(false);
                  setInc((st) => ({ ...st, title: c === NONE ? '' : c === OTHER ? (INC_CHOICES.includes(st.title) ? '' : st.title) : c }));
                }}
                style={{ padding: 12, backgroundColor: incPick === c ? theme.backgroundSelected : theme.backgroundElement }}>
                <ThemedText style={{ fontWeight: incPick === c ? 700 : 400 }}>{c}</ThemedText>
              </Pressable>
            ))}
          </View>
        )}
      </View>
      {incPick === OTHER && (
        <View style={{ gap: 4 }}>
          <ThemedText type="small" nativeID="lbl-inc-title">Your incentive</ThemedText>
          <TextInput accessibilityLabelledBy="lbl-inc-title" style={input} value={inc.title} maxLength={80} autoFocus
            placeholder="e.g. Free koozie with your first pint" placeholderTextColor={theme.textSecondary}
            onChangeText={(t) => setInc((st) => ({ ...st, title: t }))} />
        </View>
      )}
      {incPick !== NONE && ([['details', 'Fine print (optional)', 'default'], ['days', 'Days before someone can use it again', 'number-pad']] as const).map(([k, label, kb]) => (
        <View key={k} style={{ gap: 4 }}>
          <ThemedText type="small" nativeID={`lbl-inc-${k}`}>{label}</ThemedText>
          <TextInput accessibilityLabelledBy={`lbl-inc-${k}`} style={[input, k === 'days' && badIncDays && { borderColor: theme.amberInk }]}
            value={inc[k]} keyboardType={kb} maxLength={k === 'details' ? 300 : 3}
            onChangeText={(t) => setInc((st) => ({ ...st, [k]: t }))} />
        </View>
      ))}
      {badIncDays && <ThemedText themeColor="amberInk" type="small">Days must be a number from 1 to 365.</ThemedText>}

      {triviaOn && (
        <>
          <Heading>Trivia prize</Heading>
          <ThemedText themeColor="textSecondary" type="small">
            Optional prize for this brewery’s top trivia player each week, like a T-shirt or a gift card. Not for alcohol.
          </ThemedText>
          <TextInput accessibilityLabel="Trivia prize" style={input} value={prize} onChangeText={setPrize} maxLength={120}
            placeholder="e.g. Brewery T-shirt" placeholderTextColor={theme.textSecondary} />
        </>
      )}

      <Heading>Spin Day</Heading>
      <ThemedText themeColor="textSecondary" type="small">
        One free spin of a prize wheel for anyone at the brewery on its spin days. The brewery picks the days and the prizes.
      </ThemedText>
      {chips([['on', 'On'], ['off', 'Off']], spinOn ? 'on' : 'off', (v: string) => {
        setSpinOn(v === 'on');
        if (v === 'on' && !spinText.trim()) setSpinText(SPIN_DEFAULT);   // start from the sample wheel
      }, 'Spin Day')}
      {spinOn && (
        <>
          <ThemedText type="small">Spin days (pick one or more). Spin Day only shows on these days.</ThemedText>
          <View accessibilityLabel="Spin days" style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
            {['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'].map((d, i) => {
              const on = spinDays.includes(i);
              return (
                <Pressable key={d} accessibilityRole="checkbox" accessibilityState={{ checked: on }} style={chip(on)}
                  onPress={() => setSpinDays((s) => (on ? s.filter((x) => x !== i) : [...s, i].sort((a, b) => a - b)))}>
                  <ThemedText type="smallBold">{d}</ThemedText>
                </Pressable>
              );
            })}
          </View>
          <ThemedText type="small" nativeID="lbl-spin">Prizes, one per line: name | how likely (1–10) | “no prize” for a miss</ThemedText>
          <TextInput accessibilityLabelledBy="lbl-spin" style={[input, { minHeight: 150, textAlignVertical: 'top' }, badSpin && { borderColor: theme.amberInk }]}
            multiline value={spinText} onChangeText={setSpinText} autoCorrect={false}
            placeholder={SPIN_DEFAULT} placeholderTextColor={theme.textSecondary} />
          {badSpin && <ThemedText themeColor="amberInk" type="small">{spinDays.length === 0 ? 'Pick at least one spin day.' : 'The wheel needs 3 to 8 prizes.'}</ThemedText>}
        </>
      )}

      <Button label={busy ? 'Saving…' : 'Save'} onPress={save} disabled={busy || badDays.length > 0 || badIncDays || badSpin || (incPick === OTHER && !inc.title.trim())} />
    </Screen>
  );
}
