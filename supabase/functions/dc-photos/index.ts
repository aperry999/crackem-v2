// Don't Crack selfies: trade photo keys for short-lived signed links.
//
// POST { night }  with the player's sign-in (Authorization: Bearer <access token>): photos for a
//                 night they joined (staff: any night, hidden photos included so they can be shown again).
// POST { code }   from the TV page: photos for the open night with that room code.
// Either may add keys: [..] to sign only those (screens keep links until they nearly expire and ask
// only for new ones).
// Answer: { ok, ttl, urls: { <key>: <signed url> } }. Who may see what is decided in the database
// (dc_photo_paths); this function only checks the sign-in and signs the links.
import { createClient } from 'npm:@supabase/supabase-js@2';

const TTL = 600; // seconds; screens fetch again before links expire
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

function secretKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch { /* fall back */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
}
const admin = createClient(Deno.env.get('SUPABASE_URL')!, secretKey(), { auth: { persistSession: false } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors });
  if (req.method !== 'POST') return json({ ok: false, reason: 'method' }, 405);
  let body: { night?: number; code?: string; keys?: unknown } = {};
  try { body = await req.json(); } catch { return json({ ok: false, reason: 'bad_request' }, 400); }

  let user: string | null = null;
  const code = typeof body.code === 'string' ? body.code.trim().toUpperCase() : '';
  if (!code) {
    const token = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
    if (!token) return json({ ok: false, reason: 'signed_out' }, 401);
    const { data, error } = await admin.auth.getUser(token);
    if (error || !data.user) return json({ ok: false, reason: 'signed_out' }, 401);
    user = data.user.id;
    if (!Number.isInteger(body.night)) return json({ ok: false, reason: 'bad_request' }, 400);
  }

  const { data: res, error } = await admin.rpc('dc_photo_paths', {
    p_night: code ? null : body.night, p_user: user, p_code: code || null,
  });
  if (error) return json({ ok: false, reason: 'error' }, 500);
  if (!res?.ok) return json({ ok: false, reason: res?.reason ?? 'not_allowed' }, 403);
  let items = (res.items ?? []) as { key: string; path: string }[];
  if (Array.isArray(body.keys)) {
    const want = new Set(body.keys.filter((k): k is string => typeof k === 'string').slice(0, 200));
    items = items.filter((i) => want.has(i.key));
  }
  if (!items.length) return json({ ok: true, ttl: TTL, urls: {} });

  const { data: signed, error: e2 } = await admin.storage.from('dc-photos').createSignedUrls(items.map((i) => i.path), TTL);
  if (e2 || !signed) return json({ ok: false, reason: 'error' }, 500);
  const urls: Record<string, string> = {};
  signed.forEach((s, i) => { if (s.signedUrl && !s.error) urls[items[i].key] = s.signedUrl; });
  return json({ ok: true, ttl: TTL, urls });
});
