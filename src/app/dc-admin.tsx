// Staff: Don't Crack game nights. Live board across cities (filter by city and status), schedule
// nights at one or more breweries in one step, and run a night: start, pause, resume, cancel,
// hide a fake. History shows player counts, bills and places. Admin-only in the pilot.
import { router, useLocalSearchParams } from 'expo-router';
import { Image } from 'expo-image';
import { useCallback, useEffect, useState } from 'react';
import { Alert, Pressable, Switch, TextInput, View } from 'react-native';

import { DcAvatar } from '@/components/dc-avatar';
import { Dot } from '@/components/dot-word';
import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Heading, Screen, Title } from '@/components/ui';
import { searchVenues, type SearchHit } from '@/lib/api';
import { dcHidePhoto, usePhotoUrls } from '@/lib/dcphotos';
import {
  dcAdminLists, dcAdminNight, dcAdminNights, dcApproveAfterDark, dcHideFake, dcPromosFor, dcSchedule, dcSetBreak, dcStaff, promoUrl, type DcAdminNight,
} from '@/lib/dontcrack';
import { useTheme } from '@/hooks/use-theme';

const STATUSES = ['scheduled', 'lobby', 'live', 'paused', 'finished', 'cancelled'] as const;

function localTime(iso: string, tz: string) {
  return new Date(iso).toLocaleString(undefined, { timeZone: tz, weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
}

export default function DcAdmin() {
  const { night } = useLocalSearchParams<{ night?: string }>();
  const [open, setOpen] = useState<number | null>(night ? Number(night) : null);
  return (
    <Screen tabs={false}>
      <View style={{ gap: 4 }}>
        <Eyebrow label="Staff · Liebation">STAFF · <Dot w="lie·bation" /></Eyebrow>
        <Title>Game nights</Title>
      </View>
      {open ? <NightControl id={open} onBack={() => setOpen(null)} /> : <Board onOpen={setOpen} />}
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

function Board({ onOpen }: { onOpen: (id: number) => void }) {
  const [rows, setRows] = useState<DcAdminNight[] | null>(null);
  const [market, setMarket] = useState<string | null>(null);
  const [status, setStatus] = useState<string | null>(null);
  const [scheduling, setScheduling] = useState(false);
  const load = useCallback(() => { dcAdminNights(null, null).then(setRows).catch(() => setRows([])); }, []);
  useEffect(() => { load(); const t = setInterval(load, 10000); return () => clearInterval(t); }, [load]);
  const markets = [...new Map((rows ?? []).map((r) => [r.market_id, r.market])).entries()];
  const shown = (rows ?? []).filter((r) => (!market || r.market_id === market) && (!status || r.status === status));
  const history = shown.filter((r) => r.status === 'finished' || r.status === 'cancelled');
  const current = shown.filter((r) => r.status !== 'finished' && r.status !== 'cancelled');
  return (
    <View style={{ gap: 12 }}>
      <Button label={scheduling ? 'Close' : 'Schedule a night'} kind={scheduling ? 'quiet' : 'primary'} onPress={() => setScheduling(!scheduling)} />
      {scheduling && <Schedule onDone={() => { setScheduling(false); load(); }} />}
      <Button kind="quiet" label="Liebrary, prompts, words and settings ›" onPress={() => router.push('/dc-pool')} />
      <Button kind="quiet" label="City league (every night's score) ›" onPress={() => router.push('/dc-league')} />
      <Button kind="quiet" label="Promo images for the TV ›" onPress={() => router.push('/dc-promos')} />
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
        <Chip label="All cities" on={!market} onPress={() => setMarket(null)} />
        {markets.map(([id, name]) => <Chip key={id} label={name} on={market === id} onPress={() => setMarket(id)} />)}
      </View>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
        <Chip label="Any status" on={!status} onPress={() => setStatus(null)} />
        {STATUSES.map((s) => <Chip key={s} label={s} on={status === s} onPress={() => setStatus(s)} />)}
      </View>
      {rows === null ? <ThemedText>Loading…</ThemedText> : null}
      {current.length > 0 && <Heading>Now and upcoming</Heading>}
      {current.map((r) => <NightRow key={r.id} r={r} onPress={() => onOpen(r.id)} reload={load} />)}
      {history.length > 0 && <Heading>History</Heading>}
      {history.map((r) => <NightRow key={r.id} r={r} onPress={() => onOpen(r.id)} reload={load} />)}
      {rows && !shown.length && <ThemedText themeColor="textSecondary">No nights match.</ThemedText>}
    </View>
  );
}

function NightRow({ r, onPress, reload }: { r: DcAdminNight; onPress: () => void; reload: () => void }) {
  const live = r.status === 'live' || r.status === 'paused';
  async function approve(ok: boolean) {
    try {
      const res = await dcApproveAfterDark(r.id, ok);
      if (!res.ok) Alert.alert('Not done', res.reason === 'started' ? 'The rematch has already started.' : 'Nothing to approve.');
      reload();
    } catch (e) { Alert.alert('Couldn’t do that', e instanceof Error ? e.message : String(e)); }
  }
  return (
    <View style={{ gap: 6 }}>
    <Pressable accessibilityRole="button" onPress={onPress}>
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 2 }}>
        <ThemedText style={{ fontWeight: 800 }}>{r.venue} · {r.market}{r.rematch_of ? ' · rematch' : ''}</ThemedText>
        <ThemedText type="small">{localTime(r.starts_at, r.tz)} · {r.mode === 'family' ? 'Family' : 'After Dark'} · code {r.room_code}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">
          {r.status}{live ? ` · round ${r.round} q${r.q} · ${r.phase}` : ''} · {r.players} {r.players === 1 ? 'player' : 'players'}
          {r.bill_cents != null ? ` · bill $${(r.bill_cents / 100).toFixed(2)}` : ''}{r.no_charge ? ' · no charge' : ''}
        </ThemedText>
        {r.problem && <ThemedText type="small" themeColor="brand">{r.problem}</ThemedText>}
      </Card>
    </Pressable>
    {r.after_dark_requested && (
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
        <ThemedText style={{ fontWeight: 700 }}>Every player who voted for this rematch asked for After dark.</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">It stays Family unless you approve before it starts.</ThemedText>
        <View style={{ flexDirection: 'row', gap: 8 }}>
          <View style={{ flex: 1 }}><Button label="Approve After dark" onPress={() => approve(true)} /></View>
          <View style={{ flex: 1 }}><Button kind="quiet" label="Keep Family" onPress={() => approve(false)} /></View>
        </View>
      </Card>
    )}
    </View>
  );
}

function Schedule({ onDone }: { onDone: () => void }) {
  const theme = useTheme();
  const [q, setQ] = useState('');
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [picked, setPicked] = useState<SearchHit[]>([]);
  const [date, setDate] = useState('');
  const [time, setTime] = useState('19:30');
  const [mode, setMode] = useState<'family' | 'after_dark'>('family');
  const [promo, setPromo] = useState('');
  const [noCharge, setNoCharge] = useState(true);
  const [rematch, setRematch] = useState(true);
  const [breakMins, setBreakMins] = useState('10');
  const [busy, setBusy] = useState(false);
  // Promo images: every active one (default), or only the ones ticked.
  const [promoList, setPromoList] = useState<Awaited<ReturnType<typeof dcPromosFor>>>([]);
  const [pickPromos, setPickPromos] = useState(false);
  const [promoPick, setPromoPick] = useState<number[]>([]);
  useEffect(() => {
    dcPromosFor(picked.map((p) => p.venue_id)).then(setPromoList).catch(() => setPromoList([]));
  }, [picked]);
  useEffect(() => {   // "Allow rematches" starts from the dc_rematch_on setting
    dcAdminLists().then((l) => {
      setRematch(l.settings.find((x) => x.key === 'dc_rematch_on')?.value !== '0');
      // The break starts from the shared setting (10 minutes unless changed).
      const b = Number(l.settings.find((x) => x.key === 'dc_break_secs')?.value);
      if (b > 0) setBreakMins(String(Math.round((b / 60) * 10) / 10));
    }).catch(() => {});
  }, []);
  useEffect(() => {
    if (q.trim().length < 2) return;
    const t = setTimeout(() => { searchVenues(q.trim()).then((h) => setHits(h.slice(0, 8))).catch(() => {}); }, 250);
    return () => clearTimeout(t);
  }, [q]);
  const input = { borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 12, fontSize: 16, color: theme.text, backgroundColor: theme.background };
  const ok = picked.length > 0 && /^\d{4}-\d{2}-\d{2}$/.test(date) && /^\d{1,2}:\d{2}$/.test(time)
    && Number(breakMins) >= 0.5 && Number(breakMins) <= 60;
  async function save() {
    setBusy(true);
    try {
      const r = await dcSchedule(picked.map((p) => p.venue_id), `${date} ${time}`, mode, promo, noCharge, rematch, pickPromos ? promoPick : null, Number(breakMins));
      Alert.alert('Scheduled', `${r.ids.length} ${r.ids.length === 1 ? 'night' : 'nights'} added. Each brewery’s own time zone is used.`);
      onDone();
    } catch (e) { Alert.alert('Couldn’t schedule', e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); }
  }
  return (
    <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}>
      <ThemedText type="smallBold" nativeID="lbl-v">Breweries (one night at each)</ThemedText>
      <TextInput accessibilityLabelledBy="lbl-v" style={input} value={q} onChangeText={setQ} placeholder="Search by name" placeholderTextColor={theme.textSecondary} />
      {(q.trim().length >= 2 ? hits : []).filter((h) => !picked.some((p) => p.venue_id === h.venue_id)).map((h) => (
        <Pressable key={h.venue_id} accessibilityRole="button" onPress={() => { setPicked([...picked, h]); setQ(''); }} style={{ minHeight: 40, justifyContent: 'center' }}>
          <ThemedText>+ {h.name}{h.town ? `, ${h.town}` : ''}</ThemedText>
        </Pressable>
      ))}
      {picked.map((p) => (
        <Pressable key={p.venue_id} accessibilityRole="button" accessibilityLabel={`Remove ${p.name}`} onPress={() => setPicked(picked.filter((x) => x !== p))} style={{ minHeight: 36, justifyContent: 'center' }}>
          <ThemedText style={{ fontWeight: 700 }}>✓ {p.name}{p.town ? `, ${p.town}` : ''}  ✕</ThemedText>
        </Pressable>
      ))}
      <ThemedText type="smallBold" nativeID="lbl-d">Date and start time (each brewery’s local time)</ThemedText>
      <View style={{ flexDirection: 'row', gap: 8 }}>
        <TextInput accessibilityLabelledBy="lbl-d" style={[input, { flex: 2 }]} value={date} onChangeText={setDate} placeholder="2027-01-14" placeholderTextColor={theme.textSecondary} />
        <TextInput accessibilityLabel="Start time" style={[input, { flex: 1 }]} value={time} onChangeText={setTime} placeholder="19:30" placeholderTextColor={theme.textSecondary} />
      </View>
      <View style={{ flexDirection: 'row', gap: 6 }}>
        <Chip label="Family" on={mode === 'family'} onPress={() => setMode('family')} />
        <Chip label="After Dark" on={mode === 'after_dark'} onPress={() => setMode('after_dark')} />
      </View>
      <ThemedText type="smallBold" nativeID="lbl-b">Break after round 2 (minutes)</ThemedText>
      <TextInput accessibilityLabelledBy="lbl-b" style={input} value={breakMins} onChangeText={setBreakMins} keyboardType="decimal-pad" placeholder="10" placeholderTextColor={theme.textSecondary} />
      {!(Number(breakMins) >= 0.5 && Number(breakMins) <= 60) && <ThemedText type="small" themeColor="brand">Between 0.5 and 60 minutes.</ThemedText>}
      <ThemedText type="smallBold" nativeID="lbl-p">Tonight’s special (optional)</ThemedText>
      <TextInput accessibilityLabelledBy="lbl-p" style={input} value={promo} onChangeText={setPromo} multiline placeholder="e.g. $5 pints of the IPA until 9" placeholderTextColor={theme.textSecondary} />
      {promoList.length ? (
        <>
          <ThemedText type="smallBold">Promo images on the TV</ThemedText>
          <View style={{ flexDirection: 'row', gap: 6 }}>
            <Chip label={`All active (${promoList.length})`} on={!pickPromos} onPress={() => setPickPromos(false)} />
            <Chip label="Pick" on={pickPromos} onPress={() => setPickPromos(true)} />
          </View>
          {pickPromos ? (
            <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 8 }}>
              {promoList.map((p) => {
                const on = promoPick.includes(p.id);
                const name = picked.find((v) => v.venue_id === p.venue_id)?.name ?? '';
                return (
                  <Pressable key={p.id} accessibilityRole="checkbox" accessibilityState={{ checked: on }} accessibilityLabel={`Promo image for ${name}`}
                    onPress={() => setPromoPick(on ? promoPick.filter((x) => x !== p.id) : [...promoPick, p.id])}
                    style={{ borderWidth: 3, borderColor: on ? theme.amber : 'transparent', borderRadius: 10 }}>
                    <Image source={{ uri: promoUrl(p.path) }} contentFit="cover" style={{ width: 88, height: 88, borderRadius: 7, opacity: on ? 1 : 0.5 }} />
                  </Pressable>
                );
              })}
            </View>
          ) : null}
        </>
      ) : null}
      <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', minHeight: 44 }}>
        <ThemedText nativeID="lbl-nc">No charge for this night</ThemedText>
        <Switch accessibilityLabelledBy="lbl-nc" value={noCharge} onValueChange={setNoCharge} trackColor={{ true: theme.amber }} />
      </View>
      <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', minHeight: 44 }}>
        <ThemedText nativeID="lbl-rm">Allow rematches</ThemedText>
        <Switch accessibilityLabelledBy="lbl-rm" value={rematch} onValueChange={setRematch} trackColor={{ true: theme.amber }} />
      </View>
      <Button label={busy ? 'Saving…' : 'Schedule'} disabled={!ok || busy} onPress={save} />
    </Card>
  );
}

/** This night's break between rounds. Saving during a break moves the clock by the difference. */
function BreakControl({ id, secs, onSaved }: { id: number; secs: number | null; onSaved: () => void }) {
  const theme = useTheme();
  const [shared, setShared] = useState<number | null>(null);
  const [val, setVal] = useState('');
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    dcAdminLists().then((l) => setShared(Number(l.settings.find((x) => x.key === 'dc_break_secs')?.value) || null)).catch(() => {});
  }, []);
  const current = secs ?? shared;
  const mins = Number(val);
  const ok = val.trim() !== '' && mins >= 0.5 && mins <= 60;
  async function save() {
    setBusy(true);
    try {
      const r = await dcSetBreak(id, mins);
      if (!r.ok) Alert.alert('Not saved', r.reason === 'range' ? 'Between 0.5 and 60 minutes.' : `The night is ${r.reason}.`);
      else { setVal(''); onSaved(); }
    } catch (e) { Alert.alert('Couldn’t save', e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); }
  }
  const input = { flex: 1, borderWidth: 1, borderColor: theme.line, borderRadius: 12, padding: 10, fontSize: 16, color: theme.text, backgroundColor: theme.background };
  return (
    <View style={{ gap: 6 }}>
      <ThemedText type="smallBold" nativeID={`lbl-brk-${id}`}>
        Break: {current ? `${Math.round((current / 60) * 10) / 10} min` : '…'}{secs == null ? ' (shared setting)' : ''}
      </ThemedText>
      <View style={{ flexDirection: 'row', gap: 8, alignItems: 'center' }}>
        <TextInput accessibilityLabelledBy={`lbl-brk-${id}`} style={input} value={val} onChangeText={setVal} keyboardType="decimal-pad"
          placeholder="New length in minutes" placeholderTextColor={theme.textSecondary} />
        <Button label={busy ? 'Saving…' : 'Save'} disabled={!ok || busy} onPress={save} />
      </View>
    </View>
  );
}

function NightControl({ id, onBack }: { id: number; onBack: () => void }) {
  const [d, setD] = useState<Awaited<ReturnType<typeof dcAdminNight>> | undefined>(undefined);
  const load = useCallback(() => { dcAdminNight(id).then(setD).catch(() => setD(null)); }, [id]);
  useEffect(() => { load(); const t = setInterval(load, 3000); return () => clearInterval(t); }, [load]);
  const photo = usePhotoUrls(id, d?.players.map((p) => p.photo) ?? []);
  async function act(fn: 'dc_cancel_night' | 'dc_start_now' | 'dc_pause' | 'dc_resume') {
    try {
      const r = await dcStaff(fn, id);
      if (!r.ok) Alert.alert('Not done', r.reason === 'not_enough_players' ? `Needs at least ${r.need} players.` : `The night is ${r.reason}.`);
      load();
    } catch (e) { Alert.alert('Couldn’t do that', e instanceof Error ? e.message : String(e)); }
  }
  if (d === undefined) return <ThemedText>Loading…</ThemedText>;
  if (d === null) return <><ThemedText>Not found.</ThemedText><Button kind="quiet" label="Back" onPress={onBack} /></>;
  const n = d.night;
  return (
    <View style={{ gap: 12 }}>
      <Button kind="quiet" label="‹ All nights" onPress={onBack} />
      <Card style={{ flexDirection: 'column', alignItems: 'stretch', gap: 4 }}>
        <ThemedText style={{ fontWeight: 800, fontSize: 18 }}>{d.venue}</ThemedText>
        <ThemedText>{n.status} · {n.phase}{n.round_no ? ` · round ${n.round_no} q${n.q_no}` : ''} · code {n.room_code}</ThemedText>
        <ThemedText type="small" themeColor="textSecondary">TV: {d.tv_url}</ThemedText>
        {n.problem && <ThemedText themeColor="brand">{n.problem}</ThemedText>}
      </Card>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 8 }}>
        {(n.status === 'scheduled' || n.status === 'lobby') && <Chip label="Start now" on={false} onPress={() => act('dc_start_now')} />}
        {n.status === 'live' && <Chip label="Pause" on={false} onPress={() => act('dc_pause')} />}
        {n.status === 'paused' && <Chip label="Resume" on={false} onPress={() => act('dc_resume')} />}
        {!['finished', 'cancelled'].includes(n.status) && (
          <Chip label="Cancel night" on={false} onPress={() => Alert.alert('Cancel this night?', 'Players see it’s cancelled and the event listing comes down.', [
            { text: 'Keep it', style: 'cancel' }, { text: 'Cancel night', style: 'destructive', onPress: () => act('dc_cancel_night') }])} />
        )}
        <Chip label="Open game screen" on={false} onPress={() => router.push({ pathname: '/dontcrack', params: { night: String(id) } })} />
      </View>
      {!['finished', 'cancelled'].includes(n.status) && <BreakControl id={id} secs={n.break_secs} onSaved={load} />}
      {d.question && (
        <>
          <Heading>Current question</Heading>
          <ThemedText>{d.question.text}</ThemedText>
          <ThemedText type="small" themeColor="textSecondary">Truth: {d.question.truth}</ThemedText>
          {d.fakes.filter((f) => f.kind !== 'truth').map((f) => (
            <View key={f.id} style={{ flexDirection: 'row', alignItems: 'center', gap: 8, minHeight: 40 }}>
              <ThemedText style={{ flex: 1, textDecorationLine: f.hidden ? 'line-through' : 'none' }}>
                {f.text} <ThemedText type="small" themeColor="textSecondary">{f.kind === 'house' ? '(house lie)' : `by ${f.by}`}{f.merged ? ' (merged)' : ''}</ThemedText>
              </ThemedText>
              {!f.hidden && f.kind === 'player' && <Chip label="Hide" on={false} onPress={() => dcHideFake(f.id).then(load)} />}
            </View>
          ))}
        </>
      )}
      {d.players.some((p) => p.photo) && (
        <>
          <Heading>Photos</Heading>
          <ThemedText type="small" themeColor="textSecondary">Hiding a photo takes it off the TV and every phone right away. The player shows as initials.</ThemedText>
          <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 12 }}>
            {d.players.filter((p) => p.photo).map((p) => (
              <View key={p.photo!} style={{ alignItems: 'center', gap: 4, width: 96, opacity: p.photo_hidden ? 0.4 : 1 }}>
                <DcAvatar name={p.name} url={photo(p.photo)} size={72} />
                <ThemedText type="small" numberOfLines={1}>{p.name}</ThemedText>
                <Chip label={p.photo_hidden ? 'Show' : 'Hide photo'} on={false}
                  onPress={() => dcHidePhoto(id, p.photo!, !p.photo_hidden).then(load).catch((e) => Alert.alert('Not done', String(e)))} />
              </View>
            ))}
          </View>
        </>
      )}
      <Heading>Players ({d.players.length})</Heading>
      {d.players.map((p, i) => (
        <ThemedText key={i} type="small">
          {p.place ? `#${p.place} ` : ''}{p.name} · {p.score.toLocaleString()}{p.staff ? ' · staff' : ''}{p.left ? ' · left' : ''}{p.opted_in ? ' · prompt answered' : ''}
          {' · '}{p.method === 'room_code' ? 'code' : p.method === 'web' ? 'browser' : 'location'}{p.checked_in ? ' · checked in' : ' · not checked in'}
        </ThemedText>
      ))}
      {d.bill && (
        <ThemedText>Bill: {d.bill.player_count} players · ${(d.bill.amount_cents / 100).toFixed(2)}{d.bill.no_charge ? ' (no charge)' : ''} · recorded, not charged</ThemedText>
      )}
    </View>
  );
}
