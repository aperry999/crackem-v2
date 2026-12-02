import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useMemo, useState } from 'react';
import { Alert, Pressable, TextInput, View } from 'react-native';

import { ThemedText } from '@/components/themed-text';
import { Button, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { adminUpdateVenue, getVenue, isAdmin, type GroupFit, type Venue, type VenueEdit } from '@/lib/api';
import { dayHoursText, parseDayHours, WEEK_DAYS } from '@/lib/format';
import { useTheme } from '@/hooks/use-theme';

// Edit listing: Crackem staff fix a brewery's page. Saved edits stick through the nightly load
// (the server keeps them as overrides), and open suggestions for the brewery count as handled.

type Opt = [string, string];
const YES_NO: Opt[] = [['yes', 'Yes'], ['no', 'No'], ['unknown', 'Not sure']];
const FIT_ITEMS: { group: string; items: { key: keyof GroupFit; label: string; opts: Opt[] }[] }[] = [
  {
    group: 'Food', items: [
      { key: 'kitchen', label: 'Kitchen', opts: [['yes', 'Own kitchen'], ['food_hall', 'In a food hall'], ['no', 'No'], ['unknown', 'Not sure']] },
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

function fitValue(v: Venue, key: keyof GroupFit) {
  const f = v.group_fit?.[key];
  if (!f) return 'unknown';
  if (key === 'kitchen' && f.value === 'yes' && f.types?.includes('food_hall')) return 'food_hall';
  return key === 'kids' && f.value === 'welcome' && f.until ? `until ${f.until}` : f.value;
}

function textOf(v: Venue, key: (typeof TEXT_FIELDS)[number]['key']) {
  return ((v as Record<string, unknown>)[key] as string | null) ?? '';
}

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

  function load(v: Venue) {
    setVenue(v);
    setText(Object.fromEntries(TEXT_FIELDS.map((f) => [f.key, textOf(v, f.key)])));
    setStatus(v.status ?? 'active');
    setDays(dayHoursText(v.hours));
    setFit(Object.fromEntries(FIT_ITEMS.flatMap((g) => g.items).map((i) => [i.key, fitValue(v, i.key)])));
  }

  useEffect(() => {
    isAdmin().then(setAllowed);
    getVenue(id).then(load).catch((e) => Alert.alert('Couldn’t open it', e instanceof Error ? e.message : String(e)));
  }, [id]);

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
    if (!Object.keys(edit).length) return router.back();
    setBusy(true);
    try {
      await adminUpdateVenue(id, edit);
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

      <Button label={busy ? 'Saving…' : 'Save'} onPress={save} disabled={busy || badDays.length > 0} />
    </Screen>
  );
}
