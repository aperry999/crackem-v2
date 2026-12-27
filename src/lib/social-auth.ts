// Apple and Google sign-in, beside the emailed code (Aubrey, Dec 25 2026).
//
// - Apple: native sheet on iPhone/iPad only (expo-apple-authentication, needs a build made after
//   Dec 25). Supabase checks Apple's id token; no Apple secret is involved, so nothing expires.
//   Right after signing in, the one-time Apple code goes to the apple-token Edge Function, which
//   keeps a refresh token so Apple access can be revoked when the account is deleted (Apple's
//   rule for apps with Sign in with Apple).
// - Google: Supabase's web sign-in in the system browser sheet (expo-web-browser, already in
//   every build), so it works on today's builds after an update.
//
// Each button only shows when its switch is on (flags sign_in_apple / sign_in_google), so nothing
// appears before the providers are set up in Supabase. On iPhone, Google only shows next to Apple
// (App Store guideline 4.8: offering Google needs a private option like Sign in with Apple).
import { requireOptionalNativeModule } from 'expo';
import Constants from 'expo-constants';
import * as Linking from 'expo-linking';
import * as WebBrowser from 'expo-web-browser';
import { Platform } from 'react-native';

import { supabase } from '@/lib/supabase';

/** False on builds made before Sign in with Apple was added, and everywhere except iOS. */
export const appleBuilt = Platform.OS === 'ios' && !!requireOptionalNativeModule('ExpoAppleAuthentication');

export type SocialOptions = { apple: boolean; google: boolean };

/** Which buttons to show on this phone right now. */
export async function socialOptions(): Promise<SocialOptions> {
  const flag = async (key: string) => {
    const { data, error } = await supabase.rpc('flag_on', { p_key: key });
    return !error && data === true;
  };
  const [appleOn, googleOn] = await Promise.all([flag('sign_in_apple'), flag('sign_in_google')]);
  let apple = false;
  if (appleOn && appleBuilt) {
    const A = await import('expo-apple-authentication');
    apple = await A.isAvailableAsync();
  }
  const google = googleOn && (Platform.OS !== 'ios' || apple);
  return { apple, google };
}

function cancelled(e: unknown) {
  return typeof e === 'object' && e !== null && (e as { code?: string }).code === 'ERR_REQUEST_CANCELED';
}

/** Resolves false if the person backs out. */
export async function signInWithApple(): Promise<boolean> {
  const A = await import('expo-apple-authentication');
  let cred;
  try {
    cred = await A.signInAsync({
      requestedScopes: [A.AppleAuthenticationScope.FULL_NAME, A.AppleAuthenticationScope.EMAIL],
    });
  } catch (e) {
    if (cancelled(e)) return false;
    throw e;
  }
  if (!cred.identityToken) throw new Error('Apple didn’t send a sign-in token. Please try again.');
  const { error } = await supabase.auth.signInWithIdToken({ provider: 'apple', token: cred.identityToken });
  if (error) throw new Error(error.message);
  // Apple sends the name only the first time; keep it for the account page.
  const name = [cred.fullName?.givenName, cred.fullName?.familyName].filter(Boolean).join(' ');
  if (name) await supabase.auth.updateUser({ data: { full_name: name } }).catch(() => undefined);
  if (cred.authorizationCode) {
    // Best effort: signing in never waits on this or fails because of it.
    supabase.functions.invoke('apple-token', {
      body: { code: cred.authorizationCode, client_id: Constants.expoConfig?.ios?.bundleIdentifier ?? 'com.reviox.reviox' },
    }).catch(() => undefined);
  }
  return true;
}

/** Where Google's sign-in page sends the person back: crackem://auth-callback (store app). */
export const authRedirect = () => Linking.createURL('auth-callback');

/** Reads the tokens Supabase puts after # (or ?) in the return link and signs in with them. */
export async function sessionFromUrl(url: string): Promise<boolean> {
  const part = url.includes('#') ? url.slice(url.indexOf('#') + 1) : url.includes('?') ? url.slice(url.indexOf('?') + 1) : '';
  const p: Record<string, string> = {};
  for (const kv of part.split('&')) {
    const i = kv.indexOf('=');
    if (i > 0) p[decodeURIComponent(kv.slice(0, i))] = decodeURIComponent(kv.slice(i + 1).replace(/\+/g, ' '));
  }
  if (p.error_description || p.error) throw new Error(p.error_description || p.error);
  if (!p.access_token || !p.refresh_token) return false;
  const { error } = await supabase.auth.setSession({ access_token: p.access_token, refresh_token: p.refresh_token });
  if (error) throw new Error(error.message);
  return true;
}

/** Resolves false if the person closes the sheet. */
export async function signInWithGoogle(): Promise<boolean> {
  const redirectTo = authRedirect();
  const { data, error } = await supabase.auth.signInWithOAuth({
    provider: 'google',
    options: { redirectTo, skipBrowserRedirect: true, queryParams: { prompt: 'select_account' } },
  });
  if (error || !data?.url) throw new Error(error?.message ?? 'Google sign-in isn’t available right now.');
  const res = await WebBrowser.openAuthSessionAsync(data.url, redirectTo);
  if (res.type !== 'success') {
    // Android sometimes closes the sheet before handing back the link; the auth-callback screen
    // finishes the sign-in in that case.
    const { data: s } = await supabase.auth.getSession();
    return !!s.session;
  }
  return sessionFromUrl(res.url);
}

export const HIDDEN_APPLE_EMAIL = /@privaterelay\.appleid\.com$/i;

export type LinkResult = { ok: true } | { ok: false; reason: 'bad_email' | 'same' | 'in_use' | 'too_many' | 'wrong' | 'expired' | 'not_set_up' };

/** Hide My Email accounts: email a code to the address they used Crackem with before. */
export async function linkEmailStart(email: string): Promise<LinkResult> {
  const { data, error } = await supabase.rpc('link_email_start', { p_email: email });
  if (error) throw new Error(error.message);
  return data as LinkResult;
}

/** On success the account's email becomes the linked one, so history and Plus match it. */
export async function linkEmailFinish(code: string): Promise<LinkResult> {
  const { data, error } = await supabase.rpc('link_email_finish', { p_code: code });
  if (error) throw new Error(error.message);
  const r = data as LinkResult;
  if (r.ok) await supabase.auth.refreshSession().catch(() => undefined);
  return r;
}
