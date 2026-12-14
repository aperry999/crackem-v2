// Don't Crack selfies: delete each finished night's photos through the Storage API, and any photo
// no player points to any more (they left the night or removed it).
// Called hourly by pg_cron (dc_photo_cleanup_tick). No sign-in needed: it only ever deletes files
// the database says are due (dc_photo_nights_due), so calling it early or often does no harm.
import { createClient } from 'npm:@supabase/supabase-js@2';

function secretKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch { /* fall back */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
}
const admin = createClient(Deno.env.get('SUPABASE_URL')!, secretKey(), { auth: { persistSession: false } });

Deno.serve(async () => {
  const { data: due, error } = await admin.rpc('dc_photo_nights_due');
  if (error) return Response.json({ ok: false, error: error.message }, { status: 500 });
  const done: number[] = [];
  const failed: { night: number; error: string }[] = [];
  for (const night of (due ?? []) as number[]) {
    try {
      for (;;) {
        const { data: files, error: e1 } = await admin.storage.from('dc-photos').list(String(night), { limit: 1000 });
        if (e1) throw e1;
        if (!files?.length) break;
        const { error: e2 } = await admin.storage.from('dc-photos').remove(files.map((f) => `${night}/${f.name}`));
        if (e2) throw e2;
      }
      const { error: e3 } = await admin.rpc('dc_photos_purged', { p_night: night });
      if (e3) throw e3;
      done.push(night);
    } catch (e) {
      failed.push({ night, error: e instanceof Error ? e.message : String(e) });
    }
  }
  let orphans = 0;
  const { data: names, error: e4 } = await admin.rpc('dc_photo_orphans');
  if (e4) failed.push({ night: 0, error: e4.message });
  else if (names?.length) {
    const { error: e5 } = await admin.storage.from('dc-photos').remove(names as string[]);
    if (e5) failed.push({ night: 0, error: e5.message }); else orphans = names.length;
  }
  if (failed.length) console.error('dc-photo-cleanup failed', failed);
  return Response.json({ ok: failed.length === 0, purged: done, orphans, failed });
});
