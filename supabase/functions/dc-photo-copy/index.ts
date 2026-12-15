// Don't Crack rematch: copy each Yes voter's join selfie from the night before to the rematch's
// own path (<rematch night>/<user>.jpg), through the Storage API.
// Called by dc_rematch_decide (pg_net) when the rematch is created. No sign-in needed: it only
// copies what dc_rematch_photo_jobs lists, so calling it again or early does no harm.
import { createClient } from 'npm:@supabase/supabase-js@2';

function secretKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch { /* fall back */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
}
const admin = createClient(Deno.env.get('SUPABASE_URL')!, secretKey(), { auth: { persistSession: false } });

type Job = { user_id: string; from: string; to: string };

Deno.serve(async (req) => {
  let night = 0;
  try { night = Number((await req.json())?.night) || 0; } catch { /* no body */ }
  if (!night) return Response.json({ ok: false, error: 'night required' }, { status: 400 });
  const { data: jobs, error } = await admin.rpc('dc_rematch_photo_jobs', { p_night: night });
  if (error) return Response.json({ ok: false, error: error.message }, { status: 500 });
  const copied: string[] = [];
  const failed: { user_id: string; error: string }[] = [];
  for (const j of (jobs ?? []) as Job[]) {
    try {
      const { error: e1 } = await admin.storage.from('dc-photos').copy(j.from, j.to);
      if (e1 && !/exists/i.test(e1.message)) throw e1;
      const { error: e2 } = await admin.rpc('dc_rematch_photo_done', { p_night: night, p_user: j.user_id });
      if (e2) throw e2;
      copied.push(j.user_id);
    } catch (e) {
      failed.push({ user_id: j.user_id, error: e instanceof Error ? e.message : String(e) });
    }
  }
  if (failed.length) console.error('dc-photo-copy failed', night, failed);
  return Response.json({ ok: failed.length === 0, copied: copied.length, failed });
});
