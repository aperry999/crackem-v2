# Support pages (Cloudflare Pages project `crackem-support`)

- `reopen/` — the "turn it back on" link in reported-closed emails to support@crackem.beer.
  Calls the public RPCs `reopen_info` / `reopen_venue` with the publishable key; the token in
  the link is the only thing that grants anything.
- `tv/?v=<venue id>` — Anytime Trivia board for a taproom TV (public RPC `trivia_tv`, refreshes
  every minute, QR to `get/`).
- `dc/?code=<room code>` — Liebation game night TV (public RPC `dc_tv`, polls every 2 s, calls
  `dc_advance` when its countdown ends so a night keeps moving with every phone closed).
- `play/?v=<venue id>` or `play/?code=<room code>` — play Liebation in a phone's browser, no app.
  Players are Supabase anonymous users; the server lets them in only inside the venue's 150 m
  geofence (`dc_web_join`). Add `&check=1` for a location test page that joins nobody.
  Before it works: apply `20270204000000_dc_web_play.sql`; turn on Authentication > Providers >
  Anonymous sign-ins; raise Authentication > Rate Limits > anonymous sign-ins (30 an hour per IP
  by default, and a taproom's Wi-Fi is one IP). Then set `dc_web_play` to 1, or
  `dc_web_play:venue:<venue id>` for one brewery (test breweries are always on, by room code).
  Set `dc_web_app_ready` to 1 once the new app is in both stores; until then the page doesn't
  send anyone to the stores.
- `get/` — sends phones to the App Store or Google Play.

Deploy: `npx wrangler pages deploy web --project-name crackem-support --branch main`
(needs CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID).
