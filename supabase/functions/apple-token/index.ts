// Sign in with Apple tokens, so Apple access can be revoked when an account is deleted
// (App Store guideline 5.1.1(v)). Two jobs, no Supabase sign-in check at the gateway:
//
// - POST { code, client_id } with the member's Authorization header, right after they sign in
//   with Apple: trades Apple's one-time code for a refresh token and keeps it in apple_tokens.
// - POST {} (from the database when an account is deleted, and hourly): revokes every token in
//   apple_revoke_queue with Apple and removes the ones that worked. Nothing else, so calling it
//   early or often does no harm.
//
// Secrets (Supabase > Edge Functions > Secrets): APPLE_SIWA_KEY_ID and APPLE_SIWA_KEY (the
// contents of the Sign in with Apple .p8 key from Apple Developer > Keys). Team 8MKR74249J.
import { createClient } from 'npm:@supabase/supabase-js@2';

const TEAM_ID = Deno.env.get('APPLE_TEAM_ID') ?? '8MKR74249J';
// Store app and the "Crackem (test)" app.
const CLIENT_IDS = ['com.reviox.reviox', 'com.reviox.reviox.preview'];

function secretKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch { /* fall back */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
}
const admin = createClient(Deno.env.get('SUPABASE_URL')!, secretKey(), { auth: { persistSession: false } });

const b64url = (b: Uint8Array | string) =>
  btoa(typeof b === 'string' ? b : String.fromCharCode(...b)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

/** Apple's client_secret: an ES256 JWT signed with the .p8 key, made fresh for each call. */
async function clientSecret(clientId: string): Promise<string | null> {
  const kid = Deno.env.get('APPLE_SIWA_KEY_ID');
  const pem = Deno.env.get('APPLE_SIWA_KEY');
  if (!kid || !pem) return null;
  const der = Uint8Array.from(atob(pem.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '')), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(JSON.stringify({ alg: 'ES256', kid }));
  const body = b64url(JSON.stringify({ iss: TEAM_ID, iat: now, exp: now + 300, aud: 'https://appleid.apple.com', sub: clientId }));
  // WebCrypto returns the raw r||s signature, which is what a JWT wants.
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, new TextEncoder().encode(`${head}.${body}`)));
  return `${head}.${body}.${b64url(sig)}`;
}

async function apple(path: 'token' | 'revoke', form: Record<string, string>) {
  const res = await fetch(`https://appleid.apple.com/auth/${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(form),
  });
  const text = await res.text();
  return { ok: res.ok, status: res.status, text };
}

async function store(req: Request, code: string, clientId: string) {
  const jwt = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
  const { data: { user } } = await admin.auth.getUser(jwt);
  if (!user) return Response.json({ ok: false, reason: 'not_signed_in' }, { status: 401 });
  if (!CLIENT_IDS.includes(clientId)) return Response.json({ ok: false, reason: 'bad_client' }, { status: 400 });
  const secret = await clientSecret(clientId);
  if (!secret) return Response.json({ ok: false, reason: 'not_set_up' });
  const r = await apple('token', { client_id: clientId, client_secret: secret, code, grant_type: 'authorization_code' });
  if (!r.ok) return Response.json({ ok: false, reason: 'apple', status: r.status, detail: r.text.slice(0, 200) });
  const refresh = (JSON.parse(r.text) as { refresh_token?: string }).refresh_token;
  if (!refresh) return Response.json({ ok: false, reason: 'no_refresh_token' });
  const { error } = await admin.from('apple_tokens').upsert(
    { user_id: user.id, client_id: clientId, refresh_token: refresh, updated_at: new Date().toISOString() });
  if (error) return Response.json({ ok: false, reason: 'save', detail: error.message }, { status: 500 });
  return Response.json({ ok: true });
}

async function revokeQueued() {
  const { data: rows, error } = await admin.from('apple_revoke_queue')
    .select('id, client_id, refresh_token, tries').lt('tries', 30).order('id').limit(50);
  if (error) return Response.json({ ok: false, error: error.message }, { status: 500 });
  let revoked = 0;
  for (const row of rows ?? []) {
    const secret = await clientSecret(row.client_id);
    const r = secret
      ? await apple('revoke', { client_id: row.client_id, client_secret: secret, token: row.refresh_token, token_type_hint: 'refresh_token' })
      : { ok: false, status: 0, text: 'APPLE_SIWA_KEY / APPLE_SIWA_KEY_ID not set' };
    if (r.ok) {
      await admin.from('apple_revoke_queue').delete().eq('id', row.id);
      revoked++;
    } else {
      await admin.from('apple_revoke_queue').update({ tries: row.tries + 1, last_error: `${r.status} ${r.text}`.slice(0, 300) }).eq('id', row.id);
    }
  }
  return Response.json({ ok: true, revoked, pending: (rows?.length ?? 0) - revoked });
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('POST only', { status: 405 });
  const body = await req.json().catch(() => ({})) as { code?: string; client_id?: string };
  if (body.code) return store(req, body.code, body.client_id ?? '');
  return revokeQueued();
});
