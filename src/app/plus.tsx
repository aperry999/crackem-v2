import { router, useFocusEffect } from 'expo-router';
import { useCallback, useState } from 'react';
import { Alert, Pressable, View } from 'react-native';
import * as WebBrowser from 'expo-web-browser';

import { ThemedText } from '@/components/themed-text';
import { Button, Card, Eyebrow, Screen, Title } from '@/components/ui';
import { appConfig, plusStale, plusStatus, refreshPlus, type PlusStatus } from '@/lib/api';
import { useSession } from '@/lib/use-session';

// Crackem Plus: what unlocks brewery incentives you redeem at the bar. Payment and managing the
// membership happen on Stripe's pages (incentives are services used at the brewery, so App Store
// and Google Play rules allow paying outside their billing). Members are matched by sign-in email.

const dateFmt = new Intl.DateTimeFormat('en-US', { month: 'long', day: 'numeric' });

export default function Plus() {
  const { session } = useSession();
  const [s, setS] = useState<PlusStatus | null>(null);
  const [cfg, setCfg] = useState<Record<string, string>>({});
  const [checking, setChecking] = useState(false);

  const check = useCallback(async (force: boolean) => {
    setChecking(true);
    try {
      const now = await plusStatus();
      setS(now);
      if (force || plusStale(now)) setS(await refreshPlus());
    } catch {
      // offline: keep what we have
    } finally {
      setChecking(false);
    }
  }, []);

  useFocusEffect(useCallback(() => {
    appConfig().then(setCfg).catch(() => {});
    if (session) check(false);
  }, [session, check]));

  async function open(url: string | undefined, join: boolean) {
    if (!url) return Alert.alert('Almost ready', 'Plus sign-up opens soon.');
    const email = session?.user.email ?? '';
    const full = join
      ? `${url}${url.includes('?') ? '&' : '?'}client_reference_id=${session?.user.id}&prefilled_email=${encodeURIComponent(email)}`
      : `${url}${url.includes('?') ? '&' : '?'}prefilled_email=${encodeURIComponent(email)}`;
    await WebBrowser.openBrowserAsync(full).catch(() => {});
    check(true);   // back from Stripe: look again
  }

  const back = (
    <Pressable accessibilityRole="button" accessibilityLabel="Back" onPress={() => router.back()} style={{ minHeight: 44, justifyContent: 'center' }}>
      <ThemedText themeColor="amberInk">‹ Back</ThemedText>
    </Pressable>
  );
  const price = cfg.plus_price_label ?? '$5.99 a month';

  if (!session) {
    return (
      <Screen tabs={false}>
        {back}
        <Eyebrow>CRACKEM PLUS</Eyebrow>
        <Title>Brewery incentives, {price}</Title>
        <ThemedText>Sign in on the You tab first. If you already have Plus, sign in with the same email and it’s there.</ThemedText>
        <Button label="Go to sign in" onPress={() => router.push('/you')} />
      </Screen>
    );
  }

  return (
    <Screen tabs={false}>
      {back}
      <View style={{ gap: 4 }}>
        <Eyebrow>CRACKEM PLUS</Eyebrow>
        <Title>{s?.plus ? 'You’re a Plus member' : 'Unlock brewery incentives'}</Title>
      </View>
      {s?.plus ? (
        <Card style={{ flexDirection: 'column', alignItems: 'flex-start' }}>
          <ThemedText style={{ fontWeight: 700 }}>🎁 Incentives are yours to use</ThemedText>
          {s.valid_until && (
            <ThemedText type="small" themeColor="textSecondary">
              {s.status === 'past_due' ? 'Your last payment didn’t go through. Update your card to keep Plus. ' : ''}
              Paid through {dateFmt.format(new Date(s.valid_until))}.
            </ThemedText>
          )}
        </Card>
      ) : (
        <Card style={{ flexDirection: 'column', alignItems: 'flex-start' }}>
          <ThemedText>Breweries offer Plus members incentives, like a dollar off a pint, that you redeem at the bar. Look for 🎁 on a brewery.</ThemedText>
          <ThemedText style={{ fontWeight: 700 }}>{price}. Cancel anytime.</ThemedText>
        </Card>
      )}
      {s?.plus
        ? <Button kind="quiet" label="Manage or cancel membership" onPress={() => open(cfg.plus_portal_link, false)} />
        : <Button label={`Join Plus · ${price}`} onPress={() => open(cfg.plus_payment_link, true)} />}
      {!s?.plus && (
        <>
          <ThemedText type="small" themeColor="textSecondary">
            Payment is handled by Stripe. Use {session.user.email} so your membership finds you.
          </ThemedText>
          <Button kind="quiet" label={checking ? 'Checking…' : 'Already a member? Check again'} onPress={() => check(true)} disabled={checking} />
        </>
      )}
    </Screen>
  );
}
