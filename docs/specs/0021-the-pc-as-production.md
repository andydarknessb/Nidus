# 0021: The PC as production

Status: approved 2026-11-19.

## Intent

Nidus runs in production on Cory's own PC. The built app, the database, sign-in, Realtime, the Edge Functions and the scheduled jobs all run there. Netlify and the hosted Supabase project are retired. Phones and the Wall reach the PC through a Cloudflare Tunnel at one HTTPS address.

Cory asked for this directly ("I want my pc as production") and did not give a reason. Nothing below assumes one.

## Goals

- Everything Nidus does today keeps working from the new address: the Wall, the phones away from home, Google sign-in, Google and iPhone calendar sync, Household Invites, Web Push, the shopper.
- The household's data moves over. Nobody re-enters events, lists, Meals, Routines or Usuals.
- The PC comes back by itself after a restart, with no command typed.
- A nightly backup exists and has been restored once.
- The test suite and CI keep working unchanged, and can never touch production data.

## Non-goals

- No change to any screen, table, policy or function behaviour.
- No replacement for Supabase. The same parts run, self-hosted (this amends ADR 0001, it does not reverse it).
- No high availability. One PC. When it is off, Nidus is off.
- No monitoring or alerting service in this spec.

## Anti-goals

- Production sharing a database with the tests. `supabase db reset` runs in the test loop and would wipe the household.
- Production running on the Supabase CLI's default keys, which are public.
- An open port on the home router, or the database or Studio reachable from the internet.
- Secrets committed to the repo.

## Constraints

- The PC is the dev machine (Windows 11 Home, Docker Desktop on WSL2). Docker Desktop has hung on it before; recovery is `wsl --shutdown`.
- Development stays in `E:\nidus`. Production runs from its own clone at `E:\nidus-prod`, which stays on `master`: the running containers read tracked files straight from the folder they were started in, so a branch switch there would pull files from under the live app.
- The hosted database is Postgres 17 (`supabase/config.toml` `major_version = 17`). The self-hosted database must be the same major version, or the restore is a downgrade.
- Vault secrets (Google refresh tokens, iCloud feed links, the two cron URLs and their shared secrets) are encrypted with a key the hosted project does not hand out. A raw dump of `vault.secrets` will not decrypt on the PC.
- The phone apps, their sign-ins and their push subscriptions belong to the Netlify address. A new address means each phone installs and signs in again, and each Wall pairs again.
- Cloudflare's free certificate covers `name.domain`, not `a.b.domain`.
- Cory runs anything that needs his accounts (Cloudflare, Google Cloud console, the hosted Supabase dashboard, the domain registrar).

## Approaches

1. **The Supabase CLI stack as production.** Already running. Rejected: the tests reset it, its keys are the published defaults, and it is a dev tool.
2. **The official self-hosted Supabase Docker Compose, as a second stack. Chosen.** Same parts as hosted, so no code changes. Its own ports, volume and secrets keep it apart from the tests.
3. **Plain Postgres plus hand-written replacements for Auth, Realtime and functions.** Rejected: rewrites what ADR 0001 chose Supabase to avoid.

For reaching the PC from outside: Cloudflare Tunnel (chosen by Cory), Tailscale Funnel (free, no domain, beta, ugly address) and home wifi only (phones stop working away from home, certificates by hand) were offered.

## Design

### The stack

A new folder in the repo, `deploy/`, holds:

- `docker-compose.yml`: Supabase's official self-hosting compose file, pinned to a release, with the database image on Postgres 17. Compose project name `nidus-prod`. Every container `restart: unless-stopped`.
- Two services added to it: `caddy` (serves the built app and fronts the API) and `cloudflared` (the tunnel, run with a tunnel token).
- `Caddyfile`.
- `.env.example`, listing every secret with no values. The real `.env` sits beside it and is git-ignored.

Data lives in a named Docker volume. Ports published to the host bind to `127.0.0.1` only and avoid the test stack's 54320 to 54329. Studio is reachable at localhost only and is not routed through the tunnel.

### One address

`https://nidus.<domain>` is the only public hostname. The tunnel sends it to Caddy. Caddy sends `/auth/v1/*`, `/rest/v1/*`, `/realtime/v1/*` and `/functions/v1/*` to the Supabase gateway and serves everything else from the built app. The app never calls `/graphql/v1/`, so that prefix is not routed.

Caddy carries what `netlify.toml` did: every unknown path serves `index.html`, `manifest.webmanifest` is `application/manifest+json`, and `/join/*` carries `Referrer-Policy: no-referrer`. `netlify.toml` is deleted at the end.

The app is built with `VITE_SUPABASE_URL=https://nidus.<domain>` and the new anon key.

### Secrets

Generated fresh for production: the Postgres password, the JWT secret, the anon and service-role keys made from it, the vault key, the dashboard password, `CALENDAR_SYNC_SECRET`, `PUSH_NOTIFY_SECRET` and `CALENDAR_STATE_SECRET`. Carried over from hosted: both Google OAuth pairs (`SUPABASE_AUTH_EXTERNAL_GOOGLE_*` for sign-in, `GOOGLE_CALENDAR_CLIENT_*` for calendars), `ANTHROPIC_API_KEY`, `VAPID_KEYS` and `VAPID_SUBJECT`. Set to the new address: `APP_URL=https://nidus.<domain>` and `CALENDAR_CONNECT_URL=https://nidus.<domain>/functions/v1/calendar-connect` (the function's own `SUPABASE_URL` is the gateway's name inside Docker, which no browser can reach). `supabase/.env.example` is the full list of what the functions read. All in `deploy/.env`.

`supabase/config.toml` does not reach a self-hosted stack, so the Auth service's settings are copied from it by hand into the compose environment: anonymous sign-ins on (Devices depend on it), sign-up on, the Google provider, and the site URL and redirect allow-list set to `https://nidus.<domain>`. Rate limits are the Auth service's defaults; the compose file exposes no setting for them.

The functions runner has one import map for every function, where the CLI and hosted read each function's own `deno.json`. The deploy merges the four maps into that one file and refuses a name mapped two ways, so no function code changes.

Inside Vault on the PC, `calendar_sync_url` and `push_notify_url` point at the gateway by its name on the Docker network, so the cron jobs never leave the PC.

The functions check their own callers (`verify_jwt = false` on all four in `supabase/config.toml`), so the self-hosted functions gateway is set not to demand a JWT. That setting is one switch for all functions, which suits Nidus since all four are off. The gateway must also not demand an `apikey` header on `/functions/v1`: pg_cron, Google's redirect and a consent link opened on a phone send none.

### Moving the data

A script, `deploy/migrate-from-hosted`, run once:

1. Applies every migration in `supabase/migrations/` to the empty production database (`supabase db push --db-url`).
2. Copies the rows of the `public` schema and of `auth.users` and `auth.identities` from hosted, data only, leaving out `push_subscriptions` (a subscription belongs to the old address), with triggers off for the load (`session_replication_role = replica`). The rows are already as the triggers left them; firing them again could re-anchor Native Events, merge Synced Events or delete Vault secrets.
3. Re-creates each Vault secret on the PC with `vault.create_secret` from hosted's decrypted view, then points `calendar_accounts.vault_secret_id` at the new id (the column has no foreign key). The two cron URLs and their secrets are created fresh, not copied.
4. Prints row counts per table, hosted beside local, and for `native_events` and `synced_events` a checksum of the rows as well.

Household Accounts keep their ids, so their Households, Profiles and everything else stay attached. Old Device rows are left for Cory to remove from Settings after the Walls pair again.

If step 3 fights back, the fallback is to connect each calendar again from Settings: Google by its consent screen, an iPhone calendar by pasting its public link again.

### Cutover

1. Cory buys or picks the domain, adds it to Cloudflare, creates the tunnel and hands over the token.
2. Cory adds the new address in the Google Cloud console: `https://nidus.<domain>/auth/v1/callback` on the sign-in client and `https://nidus.<domain>/functions/v1/calendar-connect/callback` on the calendar client (the same client if one serves both).
3. Bring the stack up, run the migration script, check the counts.
4. Verify on one phone and the Wall: sign in, see events, connect check on a calendar, send a test notification, run the shopper.
5. Pause the hosted Supabase project and stop Netlify's builds, before any phone moves, so nobody is notified twice. Keep both for 14 days as the way back, then delete them.
6. Each phone installs the app from the new address and turns notifications on. Each Wall pairs again.

### Staying up

- Windows: never sleep on mains power, active hours set for updates, sign in automatically at boot so Docker Desktop starts, Docker Desktop set to start at sign-in.
- A scheduled task at 03:30 runs `pg_dump` in the database container and writes a dated file to `E:\nidus-backups`, keeping the last 14. The database's own files sit in a Docker volume (Postgres cannot keep them safely on a Windows folder), which Docker Desktop stores on C:. The cutover in "Moving the data" proves a dump restores; a second restore from the first nightly file is done once and noted in the runbook.

### Deploying after this

One command, `pnpm deploy:prod`, replaces Netlify's build and `supabase functions deploy`: build the app with the production env, hand the new `dist` to Caddy, push any new migrations with `--db-url`, copy the functions and restart the functions container. It asks before pushing a migration.

### Tests and CI

Unchanged. They use the CLI stack on its own ports. `.env.local` never holds the production URL; the production build reads `deploy/.env`.

### Documents

- ADR 0008: Nidus self-hosts Supabase on the household's PC behind a Cloudflare Tunnel; Netlify is gone. Amends ADR 0001.
- `docs/production.md`: the runbook. Start, stop, deploy, back up, restore, recover a hung Docker, rotate a secret.
- `CLAUDE.md` and `docs/PLAN.md`: the opening line and wherever Netlify or the hosted project is named.
- `docs/windows-kiosk.md` and `docs/google-sign-in.md`: the new address.

## Left to the builder

- The exact compose release to pin, and how that release takes a Postgres 17 image, the functions' environment and the no-JWT setting. Read Supabase's current self-hosting guide first; the notes above are from memory of it.
- How the four functions and `_shared/` sit under the compose file's single functions folder and its `main` router, which reads neither `config.toml` nor its `entrypoint` lines. If this needs a change to function code, stop and say so: the spec promises none.
- Which of the compose file's services Nidus does not use and can be dropped (Storage, image proxy), if dropping is clean.
- How Caddy receives a new `dist` (a bind mount is the obvious way).
- The form of the scripts (PowerShell, since the PC is Windows).
- How the VAPID keys and the Google client reach the functions today, and the matching entries in `deploy/.env`.

## Open, for Cory

- The domain name. Cory is buying one (2026-11-19); the build can start before it exists, and only the cutover waits on it.

Settled 2026-11-19: the PC is the dev machine.
