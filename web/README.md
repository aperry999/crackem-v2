# Support pages (Cloudflare Pages project `crackem-support`)

- `reopen/` — the "turn it back on" link in reported-closed emails to support@crackem.beer.
  Calls the public RPCs `reopen_info` / `reopen_venue` with the publishable key; the token in
  the link is the only thing that grants anything.
- `tv/?v=<venue id>` — Anytime Trivia board for a taproom TV (public RPC `trivia_tv`, refreshes
  every minute, QR to `get/`).
- `get/` — sends phones to the App Store or Google Play.

Deploy: `npx wrangler pages deploy web --project-name crackem-support --branch main`
(needs CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID).
