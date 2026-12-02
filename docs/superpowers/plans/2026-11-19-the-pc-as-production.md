# The PC as Production Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run Nidus in production on Cory's PC: self-hosted Supabase in Docker Compose, the built app served by Caddy, reached through a Cloudflare Tunnel at one address.

**Architecture:** A vendored, pinned copy of Supabase's official `docker/` folder lives in `deploy/`, edited as listed in Task 1, plus two services (`caddy`, `cloudflared`). PowerShell scripts in `deploy/` deploy, migrate the hosted data, back up and restore. Nothing under `src/`, `supabase/functions/` or `supabase/migrations/` changes.

**Tech Stack:** Docker Desktop (WSL2), Supabase self-hosting compose (Postgres 17.6, Envoy gateway, edge-runtime), Caddy 2, cloudflared, Windows PowerShell 5.1, Supabase CLI 2.45 (`db push --db-url`), Vitest for the one pure function.

**Spec:** `docs/specs/0021-the-pc-as-production.md`

## Who does what

- Implementation: Haiku, effort xhigh, one agent per task, each in its own worktree branched from `owner/v20`.
- Code review: Sonnet, effort xhigh, one per task branch, before it merges into `owner/v20`.
- QA: Opus, effort xhigh, Task 6, on `owner/v20` with every task merged.
- Research and graph lookups: the `researcher` agent, Haiku, effort medium.
- The architect session plans, rules, triages, diagnoses, merges task branches into `owner/v20`, commits, opens the PRs and writes the attestation on each.
- Cory merges the PRs, runs every step that needs his accounts, and does the cutover.

Order: Task 1 and Task 5 in parallel. Then Tasks 2, 3 and 4 in parallel. Then Task 6. PR 1 is `owner/v20` into `master`. Task 7 is PR 2, opened after the cutover.

## Global Constraints

- No file under `src/`, `supabase/functions/` or `supabase/migrations/` changes. If a task cannot be done without one, stop and report to the architect.
- `netlify.toml` stays until Task 7. Netlify builds `master` until the cutover.
- Compose project name: `nidus-prod`. No `container_name` lines in the compose file, so a second project (`nidus-drill`) can run beside it.
- Every published port binds `127.0.0.1` and comes from `deploy/.env`: `APP_PORT=8088` (Caddy), `GATEWAY_PORT=8100`, `DB_PORT=5442`, `POOLER_PORT=6553`. None in 54320 to 54329.
- Database image: Postgres 17 (`supabase/postgres:17.6.1.136` or the tag the pinned commit carries). Database data in a named Docker volume, never a bind mount to NTFS.
- Secrets only in `deploy/.env` (already git-ignored by `.env`). `deploy/.env.example` lists every name with no value. No secret is echoed to the console or written to a log.
- Scripts are Windows PowerShell 5.1: no `&&`, `||`, `?:`, `??`; `$ErrorActionPreference = 'Stop'`; check `$LASTEXITCODE` after every native command.
- Words a person reads (script prompts, runbook) are plain and carry no em-dashes.
- Vendored files under `deploy/volumes/` are excluded from ESLint and `tsc`.

## Review Focus

1. A request to `/functions/v1/*` with no `apikey` header (pg_cron, Google's redirect, a consent link on a phone) must reach the function. Pinned in Task 1's smoke check.
2. A function that imports a bare name through `_shared/` (`ical.js` from `_shared/ics-expand.ts`) must resolve under the runner's single import map. Pinned in Task 2's test and Task 6's call to `calendar-sync`.
3. Loading the hosted rows must not fire triggers: no Native Event re-anchored, no Vault secret deleted, no Groceries list seeded twice. Pinned in Task 3's checksum and Task 6's rehearsal.
4. A production build made on a machine whose `.env.local` points at the test stack must still carry the production address. Pinned in Task 2's build guard.
5. After Docker Desktop restarts, every service returns with no command typed, and Realtime's WebSocket upgrades through Caddy. Pinned in Task 6.

---

### Task 1: The stack

**Files:**
- Create: `deploy/docker-compose.yml`, `deploy/volumes/**` (vendored: `api/envoy`, `db/*.sql`, `functions/main`, and whatever else the compose file mounts), `deploy/utils/generate-keys.sh` (vendored), `deploy/UPSTREAM.md`, `deploy/Caddyfile`, `deploy/.env.example`, `deploy/lib.ps1`, `deploy/smoke.ps1`
- Modify: `.gitignore`, `eslint.config.*` and `tsconfig*.json` only as far as excluding `deploy/volumes`

**Interfaces:**
- Produces, in `deploy/lib.ps1`:
  - `Read-DeployEnv [-Path <string>]` returns a hashtable of `deploy/.env` (default path) and throws naming any key in `.env.example` that is missing or empty.
  - `Invoke-Compose [-Project <string>] [-EnvFile <string>] <args...>` runs `docker compose -p <project, default nidus-prod> --env-file <file, default deploy/.env> -f deploy/docker-compose.yml <args>` and throws on a non-zero exit.
- Produces, service names in the compose file: `db`, `auth`, `functions`, `caddy`, `cloudflared` (the last under the compose profile `tunnel`).
- Produces, keys in `deploy/.env.example`: upstream's own (`POSTGRES_PASSWORD`, `JWT_SECRET`, `ANON_KEY`, `SERVICE_ROLE_KEY`, `DASHBOARD_USERNAME`, `DASHBOARD_PASSWORD`, `VAULT_ENC_KEY`, `SITE_URL`, `API_EXTERNAL_URL`, `SUPABASE_PUBLIC_URL`, `ADDITIONAL_REDIRECT_URLS`, `ENABLE_ANONYMOUS_USERS`, `DISABLE_SIGNUP`, `GOOGLE_ENABLED`, `GOOGLE_CLIENT_ID`, `GOOGLE_SECRET`, and the rest it requires) plus ours: `PUBLIC_URL`, `APP_PORT`, `GATEWAY_PORT`, `DB_PORT`, `POOLER_PORT`, `GATEWAY_INTERNAL_URL` (the gateway as other containers reach it, for example `http://<gateway service>:8000`), `TUNNEL_TOKEN`, `BACKUP_DIR` (default `E:\nidus-backups`), `GOOGLE_CALENDAR_CLIENT_ID`, `GOOGLE_CALENDAR_CLIENT_SECRET`, `CALENDAR_STATE_SECRET`, `CALENDAR_SYNC_SECRET`, `PUSH_NOTIFY_SECRET`, `VAPID_KEYS`, `VAPID_SUBJECT`, `ANTHROPIC_API_KEY`.

- [ ] **Step 1: Vendor upstream.** Copy `docker/` from `github.com/supabase/supabase` at one commit of `master` into `deploy/`. Record the commit hash, the date and the list of edits below in `deploy/UPSTREAM.md`. Keep only files the compose file mounts or the plan names.

- [ ] **Step 2: Write `deploy/smoke.ps1 -BaseUrl <url> -AnonKey <key>`.** Each check prints PASS or FAIL with its name; exit 1 on any FAIL.
  - `GET /` is 200, `text/html`.
  - `GET /calendar/2026-11-19` returns the same body as `/`.
  - `GET /manifest.webmanifest` has `Content-Type: application/manifest+json`.
  - `GET /join/abc` has `Referrer-Policy: no-referrer`.
  - `GET /sw.js` is 200 with a JavaScript content type.
  - `GET /auth/v1/health` is 200.
  - `GET /auth/v1/settings` with the `apikey` header reports `external.google` true and `external.anonymous_users` true.
  - `GET /rest/v1/households?select=id` with the `apikey` header is 200.
  - `GET /functions/v1/push-notify/key` with no `apikey` header is 200.
  - `GET /functions/v1/calendar-sync` with no headers is the function's own refusal (401 or 403 from the function), not 404, 500 or 502.
  - A WebSocket request to `/realtime/v1/websocket?apikey=<key>&vsn=1.0.0` answers 101.
  - `GET /project/default` (Studio) through Caddy is the app's `index.html`, not Studio.

- [ ] **Step 3: Edit the compose file.** Each edit goes in `UPSTREAM.md`.
  - Remove every `container_name`.
  - Add `restart: unless-stopped` to every service that lacks it.
  - Database data on a named volume `db-data`.
  - Ports as in Global Constraints, host side only, bound to `127.0.0.1`.
  - Remove `storage` and `imgproxy` and what depends only on them, after `rg "\.storage\b" src supabase/functions` confirms no use. If it finds a use, keep them and report.
  - `auth`: uncomment the three `GOTRUE_EXTERNAL_GOOGLE_*` lines and their redirect line.
  - `functions`: add to `environment` the eight function variables from `.env.example` plus `APP_URL: ${PUBLIC_URL}` and `CALENDAR_CONNECT_URL: ${PUBLIC_URL}/functions/v1/calendar-connect`. Leave `FUNCTIONS_VERIFY_JWT=false`.
  - Add `caddy` (`caddy:2`, mounts `./Caddyfile` and `./volumes/site` read-only, publishes `127.0.0.1:${APP_PORT}:80`).
  - Add `cloudflared` (`cloudflare/cloudflared`, command `tunnel run`, env `TUNNEL_TOKEN`, profile `tunnel`).

- [ ] **Step 4: Write `deploy/Caddyfile`.** One site on `:80`. `/auth/v1/*`, `/rest/v1/*`, `/realtime/v1/*`, `/functions/v1/*`, `/graphql/v1/*` reverse-proxy to the gateway service. Everything else: `root /srv/site`, `try_files {path} /index.html`, `file_server`. `manifest.webmanifest` gets `Content-Type: application/manifest+json`; `/join/*` gets `Referrer-Policy: no-referrer`; `/index.html` and `/sw.js` get `Cache-Control: no-cache`. Caddy never routes to Studio.

- [ ] **Step 5: Write `deploy/.env.example` and `deploy/lib.ps1`** to the Interfaces above. In `.env.example`, `SITE_URL`, `API_EXTERNAL_URL`, `SUPABASE_PUBLIC_URL` and `ADDITIONAL_REDIRECT_URLS` are written in terms of the public address, with a comment that all four equal `PUBLIC_URL` (the last with `/**` appended as well), `ENABLE_ANONYMOUS_USERS=true`, `DISABLE_SIGNUP=false`.

- [ ] **Step 6: `.gitignore`.** Add `deploy/volumes/site/`, `deploy/volumes/functions/*`, `!deploy/volumes/functions/main/`.

- [ ] **Step 7: Bring it up and run the smoke check.** Make a throwaway `deploy/.env`: `sh deploy/utils/generate-keys.sh` for the keys, `PUBLIC_URL=http://127.0.0.1:8088`, any 40-character strings for the function secrets, `VAPID_KEYS` left as upstream docs allow or a made-up pair. Put a one-line `index.html`, `manifest.webmanifest` and `sw.js` in `deploy/volumes/site/`. Run `Invoke-Compose up -d --wait`, then `supabase db push --db-url postgresql://postgres:<password>@127.0.0.1:5442/postgres` from the repo root.
  Run: `powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl http://127.0.0.1:8088 -AnonKey <key>`
  Expected: the static, auth, rest and WebSocket checks PASS. The two `/functions/v1` checks FAIL until Task 2 copies the functions in; say so in the report.
  Also expected: `select jobname from cron.job` lists `calendar-sync`, `push-notify`, `nightly-prune`.

- [ ] **Step 8: `pnpm ci` passes** (lint, typecheck, test against the CLI stack). Then `Invoke-Compose down -v`, delete the throwaway `.env`, commit.

### Task 2: The deploy command

**Files:**
- Create: `deploy/import-map.mjs`, `deploy/deploy.ps1`
- Modify: `package.json` (script `"deploy:prod": "powershell -ExecutionPolicy Bypass -File deploy/deploy.ps1"`)
- Test: `tests/deploy-import-map.test.ts`

**Interfaces:**
- Consumes: `Read-DeployEnv`, `Invoke-Compose`, service `functions`, `deploy/volumes/site`, `deploy/volumes/functions`.
- Produces: `mergeImportMaps(maps: Record<string, string>[]): Record<string, string>`; `pnpm deploy:prod`.

- [ ] **Step 1: Write the failing test.**

```ts
import { describe, expect, it } from 'vitest';
import { mergeImportMaps } from '../deploy/import-map.mjs';

describe('mergeImportMaps', () => {
  it('unions the maps', () => {
    expect(mergeImportMaps([{ a: 'npm:a@1' }, { a: 'npm:a@1', b: 'jsr:b@2' }])).toEqual({ a: 'npm:a@1', b: 'jsr:b@2' });
  });
  it('refuses one name mapped two ways', () => {
    expect(() => mergeImportMaps([{ a: 'npm:a@1' }, { a: 'npm:a@2' }])).toThrow(/a/);
  });
  it('covers every import the four functions declare', async () => {
    const { readFunctionMaps } = await import('../deploy/import-map.mjs');
    const merged = mergeImportMaps(readFunctionMaps('supabase/functions'));
    expect(Object.keys(merged).sort()).toEqual(['@anthropic-ai/sdk', '@negrel/webpush', '@supabase/supabase-js', 'ical.js']);
  });
});
```

- [ ] **Step 2: Run `pnpm vitest run tests/deploy-import-map.test.ts`.** Expected: FAIL, module not found.

- [ ] **Step 3: Implement `deploy/import-map.mjs`.** `mergeImportMaps` as above; `readFunctionMaps(dir: string): Record<string, string>[]` reads the `imports` block of each `<dir>/*/deno.json`. Run as a script with `node deploy/import-map.mjs <functionsDir> <outFile>`, it writes `{ "imports": merged }`, keeping any `imports` already in the vendored `deno.jsonc` beside `main/`.

- [ ] **Step 4: Run the test.** Expected: PASS.

- [ ] **Step 5: Write `deploy/deploy.ps1`.** In this order, stopping at the first failure:
  1. `Read-DeployEnv`. Refuse if `git status --porcelain` shows changes under `src/`, `public/` or `supabase/`, unless `-AllowDirty`.
  2. Build: set `$env:VITE_SUPABASE_URL = PUBLIC_URL` and `$env:VITE_SUPABASE_ANON_KEY = ANON_KEY`, run `pnpm build`.
  3. Guard: fail if any file under `dist/assets` contains `127.0.0.1:54321`, or if none contains `PUBLIC_URL`.
  4. Site: build the new copy in `deploy/volumes/site.new`, then swap it with `deploy/volumes/site`, so Caddy never serves a half-copied folder.
  5. Functions: mirror `supabase/functions/*` (the four functions and `_shared`) into `deploy/volumes/functions/`, leaving `main/` alone, then `node deploy/import-map.mjs supabase/functions deploy/volumes/functions/deno.jsonc`.
  6. Migrations: `supabase db push --db-url <from POSTGRES_PASSWORD and DB_PORT> --dry-run`; if it lists any, show them and ask "Push these to production? (y/n)"; push on `y`. `-SkipMigrations` skips this.
  7. `Invoke-Compose up -d --wait`, then `Invoke-Compose restart functions`.
  8. Run `deploy/smoke.ps1` against `http://127.0.0.1:<APP_PORT>` and exit with its code.

- [ ] **Step 6: Verify.** With Task 1's stack up on a throwaway `.env`, run `pnpm deploy:prod -- -AllowDirty`. Expected: every smoke check PASS, including both `/functions/v1` checks. Then set `VITE_SUPABASE_URL=http://127.0.0.1:54321` in a scratch `.env.production.local`, re-run, and confirm the build still carries `PUBLIC_URL` (process env wins); delete the scratch file.

- [ ] **Step 7: `pnpm ci` passes. Commit.**

### Task 3: Moving the data

**Files:**
- Create: `deploy/migrate-from-hosted.ps1`

**Interfaces:**
- Consumes: `Read-DeployEnv`, `Invoke-Compose`, service `db`, `GATEWAY_INTERNAL_URL`, `CALENDAR_SYNC_SECRET`, `PUSH_NOTIFY_SECRET`.
- Produces: `deploy/migrate-from-hosted.ps1 -SourceUrl <postgres url> [-Project <name>] [-EnvFile <path>]`. The source URL is a parameter so Task 6 can rehearse against the CLI test stack (`postgresql://postgres:postgres@host.docker.internal:54322/postgres`).

- [ ] **Step 1: Preconditions.** Refuse unless `public.households` in the target is empty and `supabase db push --db-url <target> --dry-run` reports nothing pending. The source URL is never printed.

- [ ] **Step 2: Copy rows.** Run `pg_dump` inside the target's `db` container against the source: `--data-only`, schema `public` plus tables `auth.users` and `auth.identities`, excluding the data of `public.push_subscriptions` (a subscription belongs to the old address). `public.push_deliveries` is copied, so a reminder already sent is not sent again. Load into the target as the superuser in one transaction that begins with `set session_replication_role = replica`. If `auth.users` or `auth.identities` on the source has a column the target lacks, fail with the column names; do not drop columns silently.

- [ ] **Step 3: Vault.** In the target, one statement over `dblink` (extension created for the run and dropped after): for each `public.calendar_accounts` row, read `name, decrypted_secret` from the source's `vault.decrypted_secrets` by the row's old `vault_secret_id`, call `vault.create_secret(secret, name)`, and set `vault_secret_id` to the new id. Triggers stay off for this update. Then create the four named secrets fresh: `calendar_sync_url = GATEWAY_INTERNAL_URL/functions/v1/calendar-sync`, `calendar_sync_secret`, `push_notify_url = GATEWAY_INTERNAL_URL/functions/v1/push-notify`, `push_notify_secret`. If one exists, update it.

- [ ] **Step 4: The report.** For every `public` table plus `auth.users` and `auth.identities`: row count on the source beside the target. For `native_events` and `synced_events`: `md5(string_agg(t::text, '' order by id))` on both. Then the number of `calendar_accounts` rows whose `vault_secret_id` resolves in `vault.decrypted_secrets`, which must equal the number of rows. Exit 1 on any mismatch other than `push_subscriptions`.

- [ ] **Step 5: Verify by rehearsal.** `pnpm db:reset`, then run two or three test files that leave a Household, Native Events and a Calendar Account behind (or insert them with the service key). Bring Task 1's stack up empty on a throwaway `.env`, push migrations, run the script with the CLI stack as source. Expected: every count and checksum matches, vault count matches, exit 0. Run it a second time. Expected: refusal at Step 1. Tear down with `down -v`.

- [ ] **Step 6: Commit.**

### Task 4: Backup and restore

**Files:**
- Create: `deploy/backup.ps1`, `deploy/restore.ps1`, `deploy/install-tasks.ps1`

**Interfaces:**
- Consumes: `Read-DeployEnv`, `Invoke-Compose`, service `db`, `BACKUP_DIR`.
- Produces: `backup.ps1 [-Project] [-EnvFile]`; `restore.ps1 -File <path> [-Project] [-EnvFile]`; `install-tasks.ps1`.

- [ ] **Step 1: `backup.ps1`.** `pg_dump -Fc --data-only` inside `db` of schema `public` plus `auth.users`, `auth.identities` and `vault.secrets`, written to `BACKUP_DIR\nidus-yyyyMMdd-HHmm.dump`. Fail if the file is under 1 KB. Then delete all but the newest 14 `nidus-*.dump`. Append one line (time, file, size, or the error) to `BACKUP_DIR\backup.log`.

- [ ] **Step 2: `restore.ps1`.** Refuse unless the target's `public.households` is empty and migrations are fully applied. `pg_restore --data-only --single-transaction` as the superuser with `session_replication_role = replica`, then print the row count of every `public` table and the count of `calendar_accounts` whose secret decrypts. A raw `vault.secrets` row decrypts only under the same `VAULT_ENC_KEY`; the script says so when the decrypt count is short.

- [ ] **Step 3: `install-tasks.ps1`.** Registers the scheduled task `Nidus backup`, daily at 03:30, running `backup.ps1` as the current user, replacing a task of that name.

- [ ] **Step 4: Verify by drill.** With a stack up and holding rehearsal data (as in Task 3 Step 5, or seeded by hand): run `backup.ps1`. Bring up a second project (`-Project nidus-drill -EnvFile deploy/.env.drill`, same secrets, ports 8188, 8200, 5542, 6653), push migrations into it, run `restore.ps1` into it. Expected: counts equal the first stack's, every Calendar Account's secret decrypts. Make 16 dummy `nidus-*.dump` files and run `backup.ps1`. Expected: 14 remain, the newest among them. Tear both down.

- [ ] **Step 5: Commit.**

### Task 5: The decision and the runbook

**Files:**
- Create: `docs/adr/0008-self-hosted-on-the-household-pc.md`, `docs/production.md`
- Modify: `docs/specs/0021-the-pc-as-production.md` (status line only, to "approved 2026-11-19")

No code. Written in the repo's voice: read `docs/adr/0001-supabase-over-custom-backend.md`, `docs/adr/0007-*.md` and `docs/go-live.md` first and match them.

- [ ] **Step 1: ADR 0008.** Front matter as ADR 0001 (`status: accepted`, `date: 2026-11-19`). One paragraph: Nidus self-hosts the same Supabase parts on the household's PC behind a Cloudflare Tunnel; Netlify and the hosted project are retired; ADR 0001 stands except for where it runs. Consequences: when the PC is off Nidus is off; backups and updates are ours; the Supabase CLI stack is the test stack and never production; a new address ends every phone's install and subscription once.

- [ ] **Step 2: `docs/production.md`.** Sections, each a short numbered list of exact commands:
  1. First set-up: copy `.env.example`, `sh deploy/utils/generate-keys.sh`, which values come from the hosted project and where to find each, `pnpm deploy:prod`.
  2. The tunnel (Cory): create the tunnel in Cloudflare Zero Trust, public hostname `nidus.<domain>` to `http://caddy:80`, put the token in `TUNNEL_TOKEN`, `docker compose ... --profile tunnel up -d`.
  3. Google (Cory): the two redirect URIs from the spec's Cutover step 2.
  4. The cutover, in one sitting: migrate, read the report, smoke check on the public address, sign in on one phone, pause the hosted project and stop Netlify's builds, then move the phones and Walls. Pausing comes before the phones move, so no phone is notified twice.
  5. The way back within 14 days: restore the hosted project, re-enable Netlify.
  6. Deploying.
  7. Backups, the restore drill, and a line that `deploy/.env` must also be kept in a password manager, because a backup's calendar secrets need its `VAULT_ENC_KEY`.
  8. The PC: never sleep on mains (`powercfg /change standby-timeout-ac 0`, hibernate off), automatic sign-in (Sysinternals Autologon), Docker Desktop "Start when you sign in", Windows Update active hours.
  9. When it breaks: a hung Docker (`wsl --shutdown`, start Docker Desktop), reading a service's log, Studio at `http://127.0.0.1:8100`.
  10. Rotating a secret.

- [ ] **Step 3: Commit.**

### Task 6: QA on the whole branch (Opus)

Run on `owner/v20` with Tasks 1 to 5 merged. Report findings ranked; change nothing. The architect triages.

- [ ] Follow `docs/production.md` section 1 literally on this PC, with made-up values for the Google, Anthropic and VAPID entries. Every place the runbook is wrong or missing a step is a finding.
- [ ] `pnpm deploy:prod`: every smoke check PASS.
- [ ] Rehearse the migration from the CLI stack (Task 3 Step 5), including a Household whose timezone differs from UTC, a repeating Native Event, an iCloud and a Google Calendar Account. Counts, checksums and vault count match; no second Groceries list; no Native Event moved.
- [ ] Call `calendar-sync` and `push-notify` through `GATEWAY_INTERNAL_URL` from inside the `db` container with the right secret header. Expected: each runs to its summary; no module-resolution error in `Invoke-Compose logs functions`. Wait six minutes and confirm `cron.job_run_details` shows both jobs succeeding and `net._http_response` shows 200s.
- [ ] Pair a Device and sign in an anonymous session through the public port; write a Native Event as the Device; confirm a Household Account's Realtime subscription hears it.
- [ ] If the test helpers take the stack's URL and keys from the environment, run `pnpm test` against the self-hosted stack on an empty volume and report the result. If they do not, say so and skip; do not edit the tests.
- [ ] Backup, then the restore drill (Task 4 Step 4).
- [ ] Quit and restart Docker Desktop. Expected: every service healthy and the smoke check passing with no command typed.
- [ ] Confirm nothing listens beyond loopback: `netstat -ano | findstr LISTENING` shows 8088, 8100, 5442 and 6553 on `127.0.0.1` only.
- [ ] Confirm `pnpm test` against the CLI stack still passes with the production stack up beside it.
- [ ] Tear down with `down -v` and delete the made-up `.env`. Production's real `.env` is made by Cory from the runbook.

### Task 7: After the cutover (PR 2)

Opened only when Cory says the phones and Walls are on the new address.

**Files:**
- Delete: `netlify.toml`
- Modify: `.gitignore` (drop the Netlify lines), `CLAUDE.md` (opening line, a "Read first" entry for spec 0021 and ADR 0008, the Conventions line on deploys), `docs/PLAN.md:10,11,48`, `docs/go-live.md` (a note at the top that `docs/production.md` replaces it), `docs/windows-kiosk.md:48` (the new address), `docs/google-sign-in.md` (unchanged unless it names a hosted address)

- [ ] Make the edits, `pnpm ci`, commit, PR.

---

## Rulings made while planning (spec amended to match)

1. The current Supabase compose file uses an Envoy gateway, not Kong, and ships no analytics services. The spec now says "the gateway".
2. The runner has one import map for all functions. The deploy merges the four `deno.json` maps into it, so no function code changes.
3. Database data sits in a Docker volume (Postgres cannot keep its files on a Windows folder safely), so backups go to `E:\nidus-backups`.
4. Phone push subscriptions are not copied: they belong to the old address.
5. The hosted project is paused before the phones move, not after, so nobody is notified twice.
6. Sign-in rate limits are the Auth service's defaults; the compose file exposes no setting for them.
7. One PR for the build (`owner/v20` into `master`) and one after the cutover, not a PR per task. The build can only be verified whole.

## Rulings after Task 5's review (these override the tasks above where they differ)

8. The Supabase CLI is always run as `pnpm supabase ...`, never bare `supabase`.
9. `Read-DeployEnv` allows `TUNNEL_TOKEN` and `ANTHROPIC_API_KEY` to be empty. Every other key is required.
10. No secret is typed on a command line. `migrate-from-hosted.ps1` makes `-SourceUrl` optional and, without it, asks for the connection string with `Read-Host -AsSecureString`. Scripts read the database password from the env file.
11. Task 3's report also checks that the four named Vault secrets exist (`calendar_sync_url`, `calendar_sync_secret`, `push_notify_url`, `push_notify_secret`) and exits 1 if one is missing.
12. The restore drill brings up only the `db` service of the second project (`up -d --wait db`), so a restored copy can never sync a calendar or send a notification. `restore.ps1` and Task 4's drill must work with only `db` running.
13. The tunnel is first started inside the cutover, after the migration report is clean. Before that the new address serves nothing, so nobody can sign in and create an empty Household ahead of the migration.
14. A backup, the scheduled task and a saved copy of `deploy/.env` come before the hosted project is paused. Hosted and Netlify are deleted only after a restore drill date is written in `docs/production.md`.

## Rulings after Task 1 (these override the tasks above where they differ)

15. The repo's check is `corepack pnpm run ci`. Bare `pnpm ci` is pnpm's own clean install and tests nothing. Scripts call `corepack pnpm`, never bare `pnpm`.
16. The direct database URL is `postgresql://postgres:<POSTGRES_PASSWORD>@127.0.0.1:<DB_PORT>/postgres?sslmode=disable`. Without `sslmode=disable` the CLI refuses the loopback database.
17. The smoke check: `/auth/v1/health` is asked with the `apikey` header (the gateway requires it on `/auth/v1/`); the REST check is `GET /rest/v1/` with the `apikey` header (anon may not read `households`); and one more check, `GET /auth/v1/authorize?provider=google` with no `apikey` header and redirects not followed answers 302 or 303 with a `Location` on `accounts.google.com`, because a browser starting Google sign-in sends no header.
18. `deploy.ps1` takes `-Project` and `-EnvFile` like the other scripts, and reads every port from the env file.
19. `API_EXTERNAL_URL` is `<PUBLIC_URL>/auth/v1`, as upstream defines it. The gateway service is `api-gw`; `GATEWAY_INTERNAL_URL` is `http://api-gw:8000`.

## Rulings after Task 1's review (these override everything above where they differ)

20. The Vault root key comes from `deploy/.env` (`VAULT_ROOT_KEY`, 64 hex characters), written into the database's config volume by a one-shot service before the database first starts, and never overwritten. One saved copy of `deploy/.env` is then enough to read every backup's calendar secrets. `VAULT_ENC_KEY` is the pooler's own key and has nothing to do with Vault.
21. `Invoke-Compose` has no param block: it takes `-Project` and `-EnvFile` out of its arguments and passes every other argument to docker compose untouched. Its error names only the subcommand. No password or URL is ever an argument to it; they travel through the container's environment.
22. Production sign-up surface: Google and anonymous only. Phone sign-up, phone autoconfirm and email sign-up are off.
23. Auth refresh tokens rotate with a 10 second reuse interval, as `supabase/config.toml` has. Auth rate limits are per caller address, read from Cloudflare's `Cf-Connecting-Ip` header. This replaces ruling 6.
24. Caddy matches the five API prefixes case-sensitively, and sends `Cache-Control: no-cache` on everything it serves from the site folder except `/assets/`.
25. The smoke check's REST check is `GET /rest/v1/households?select=id` with the anon key, passing on a JSON answer from PostgREST (200, or 401/403 with a `code`). This replaces that part of ruling 17. The WebSocket check uses `ClientWebSocket` so it works over https.
26. `deploy.ps1` mirrors `dist/` into `deploy/volumes/site` in place (`robocopy /MIR`), with no folder rename and no Caddy restart.

## Rulings after the reviews of Tasks 2, 3 and 4 (these override everything above where they differ)

27. `push_deliveries` is not copied either. A delivery is keyed on its subscription's id, and every phone gets a new subscription on the new address, so a copied delivery prevents nothing.
28. The hosted project stays live until it is paused. A difference in `synced_events` between the copy and the report is a note, not a mismatch: calendar sync wrote on the old side and syncs again on the PC. Every other table is compared strictly. `migrate-from-hosted.ps1 -ReportOnly` runs the report again on a loaded database.
29. The migration starts with a source preflight (readable tables, at least one Household, every calendar secret decrypts, TLS) before anything is written. A source URL without `sslmode` means `require`.
30. The Vault check compares values (one hash over all calendar secrets, source against target), never mere existence.
31. Pending migrations are found by `Get-PendingMigrations` in `deploy/lib.ps1`, which compares `supabase/migrations/*.sql` with `supabase_migrations.schema_migrations` through `psql` in the `db` container. Only `deploy.ps1` uses the Supabase CLI, for the push itself.
32. Production deploys only from the main checkout, with project `nidus-prod` and `deploy/.env`. A linked worktree may never deploy to `nidus-prod`. Every project started from one checkout shares that checkout's site and functions folders.
33. The site is copied assets first, then the page. A missing file under `/assets/` answers 404. Functions are mirrored without deleting first.
34. A backup of a database with no Household fails and rotates nothing. A dump is written under a temporary name and renamed once verified. A restore that would skip a table stops before loading. `restore.ps1 -Drill` switches the restored cron jobs off.
35. The restore drill brings up `db` and `auth` only. This replaces ruling 12's "db only": without `auth` the sign-in tables are incomplete.
36. The `vault-key` service refuses to start the database when the key file differs from `VAULT_ROOT_KEY`. The backup checks the same thing nightly.
37. `Read-DeployEnv` refuses a value that still contains `example.com`.
38. Production runs from its own clone at `E:\nidus-prod`, which stays on `master` and is never used for development. The running containers read tracked files straight from the folder they were started in, so a branch switch there would pull files from under the live app. `deploy.ps1` refuses to deploy a project from any folder other than the one its stack was started in.

## Rulings after the QA round on Task 5 (these override everything above where they differ)

39. `restore.ps1` sets its default `-EnvFile` after the param block. In PowerShell 5.1 a default that used `$PSScriptRoot` beside a mandatory parameter came out empty. `restore.ps1 -File <dump>` with no `-EnvFile` now works.
40. `Read-DeployEnv` refuses a value that compose would read differently: a space or tab at either end; a `$`, or a `#` after a space, unless the value is in single quotes; a backslash or an inner double quote inside double quotes; unbalanced quotes. QA put `X # rotated` in the env file, the migration stored that whole string in Vault, and pg_cron got 401 on every run.
41. `backup.ps1` retries a failed run itself (`-Retries 2`, ten minutes apart), passed by the scheduled task. Task Scheduler's restart setting never re-ran a failed run.
42. A bad `BACKUP_DIR` is named in the error.
43. `deploy/volumes/snippets/` is git-ignored. Rotating a secret goes through `psql`, not Studio's SQL editor, because Studio saves its snippets to disk inside the repo.
44. Caddy sends four prefixes to the gateway: `/auth/v1/`, `/rest/v1/`, `/realtime/v1/` and `/functions/v1/`. `/graphql/v1/` is not routed, because the app never calls it. This replaces the five prefixes of ruling 24.
45. The functions router answers 404, before it boots a worker, for a name that starts with `_` or `.`, or that is `main`.
46. `deploy.ps1` removes its temporary import map when it fails.
47. Accepted as they are: raw PowerShell error text; raw pgsodium lines on a wrong-key restore; `--profile tunnel` with an empty `TUNNEL_TOKEN` restarts in a loop (the runbook says to set the token first); one Realtime test is timing-sensitive against a self-hosted stack (the suite never runs against production); anonymous sign-in is unlimited without `Cf-Connecting-Ip`, which only loopback callers can omit.
48. The deploy loads `deploy/Caddyfile` into the running Caddy, so a changed file needs no step by hand.
49. How: right after the stack is up and before the migration step, the deploy copies the Caddyfile into the `caddy` container, runs `caddy validate`, then `caddy reload`. A file Caddy cannot load stops the deploy with Caddy's own reason, before anything else has changed, and the previous settings keep serving. The first form (compare the mounted file, restart on a difference) is gone: a restart with a bad file would loop Caddy and take the site down.
50. The smoke check for `/graphql` probes `/graphql/v1/x`; the first form probed a path the old matcher never matched, so it could not fail.
51. `Read-DeployEnv` also refuses: any whitespace at either end of a value, including a non-breaking space pasted from a web page; a single-quoted value ending in a backslash; any line that is not blank, a comment, or `KEY=` at the start of the line (no leading spaces, no `export`, no spaces around `=`); a key written twice.
52. The functions router accepts only names matching `^[a-z0-9][a-z0-9-]*$` other than `main`; anything else is 404 before a worker boots. This replaces ruling 45's three-part test.
53. In `backup.ps1` a failure to remove an old dump is a WARN line; the run that wrote a good dump still logs OK and exits 0. Failures before the attempts start (the env file, BACKUP_DIR) are not retried.
54. Failure messages in `deploy.ps1` say only what is true once Caddy has loaded the Caddyfile: "nothing else was changed", and Caddy keeps its previous settings only if it was running; a rejected Caddyfile must be fixed or reverted before the next restart. `Read-DeployEnv` requires `POSTGRES_PASSWORD` to be letters and digits, because it sits inside database addresses. No retry around the reload: running the deploy again covers it.
