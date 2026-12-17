// Liebation pilot: add new signups to MailerLite (Aubrey, Dec 17). Joining group 207118992459957652
// starts the automation "Liebation pilot – signup confirmation", which sends the email.
// Called by Postgres (pg_net) right after a new signup, with {id}, and every 10 minutes with {} to
// retry rows not yet synced. No sign-in: it only ever syncs rows already in dc_pilot_signups, and
// MailerLite's subscriber call is an upsert, so calling it twice does no harm.
// Secret: MAILERLITE_API_KEY (Edge Function secret). Failures are kept on the row and logged.
import { createClient } from 'npm:@supabase/supabase-js@2';

const GROUP = '207118992459957652';
const MAX_TRIES = 5;

function secretKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch { /* fall back */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
}
const admin = createClient(Deno.env.get('SUPABASE_URL')!, secretKey(), { auth: { persistSession: false } });

type Row = { id: string; email: string; first_name: string; last_name: string; phone_type: string; source: string; mailerlite_attempts: number };

Deno.serve(async (req) => {
  let id: string | null = null;
  try { id = (await req.json())?.id ?? null; } catch { /* no body: retry every pending row */ }

  let q = admin.from('dc_pilot_signups')
    .select('id, email, first_name, last_name, phone_type, source, mailerlite_attempts')
    .eq('mailerlite_synced', false).lt('mailerlite_attempts', MAX_TRIES).is('unsubscribed_at', null)
    .order('created_at').limit(50);
  if (id) q = q.eq('id', id);
  const { data: rows, error } = await q;
  if (error) {
    console.error('dc-pilot-mailerlite: read failed', error.message);
    return Response.json({ ok: false, error: error.message }, { status: 500 });
  }

  const key = Deno.env.get('MAILERLITE_API_KEY');
  let synced = 0;
  const failed: string[] = [];
  for (const r of (rows ?? []) as Row[]) {
    if (!key) {
      // Not a failed try: nothing was sent. The retry job sends it once the key is added.
      await admin.from('dc_pilot_signups').update({ mailerlite_error: 'MAILERLITE_API_KEY is not set' }).eq('id', r.id);
      failed.push(r.id);
      continue;
    }
    let err: string | null = null;
    try {
      const res = await fetch('https://connect.mailerlite.com/api/subscribers', {
        method: 'POST',
        headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json', Accept: 'application/json' },
        body: JSON.stringify({
          email: r.email,
          fields: { name: r.first_name, last_name: r.last_name, phone_type: r.phone_type, signup_source: r.source },
          groups: [GROUP],
        }),
      });
      if (!res.ok) err = `HTTP ${res.status}: ${(await res.text()).slice(0, 400)}`;
    } catch (e) {
      err = e instanceof Error ? e.message : String(e);
    }
    if (err) {
      console.error('dc-pilot-mailerlite: sync failed', r.id, err);
      await admin.from('dc_pilot_signups')
        .update({ mailerlite_attempts: r.mailerlite_attempts + 1, mailerlite_error: err }).eq('id', r.id);
      failed.push(r.id);
    } else {
      await admin.from('dc_pilot_signups')
        .update({ mailerlite_synced: true, mailerlite_synced_at: new Date().toISOString(),
                  mailerlite_attempts: r.mailerlite_attempts + 1, mailerlite_error: null }).eq('id', r.id);
      synced++;
    }
  }
  return Response.json({ ok: failed.length === 0, synced, failed: failed.length });
});
