# Production

How Nidus runs on the PC: the stack, the one public address, the data move, backups, and the way back. [ADR 0008](adr/0008-self-hosted-on-the-household-pc.md) records the decision and [spec 0021](specs/0021-the-pc-as-production.md) the design.

Production runs from its own clone of the repo, `E:\nidus-prod`, which stays on `master` and is never used for development. The running containers read files straight out of the folder they were started from, so switching branches in that folder would pull files out from under the live app.

Every command here runs from `E:\nidus-prod`, in Windows PowerShell 5.1, unless the step says Git Bash. Work top to bottom the first time.

Every value in `deploy/.env` is a secret. Keep it out of commits, logs and chat, and do not type one onto a command line: the scripts read them from that file. The one exception is the anon key, which the app sends from every browser, so the smoke check commands take it typed in.

## 1. First set-up

1. Clone the repo and install its packages:
   ```
   git clone https://github.com/andydarknessb/Nidus.git E:\nidus-prod
   cd E:\nidus-prod
   corepack pnpm install --frozen-lockfile
   ```
   If `pnpm` is not found in the steps below, run `corepack enable` once.
2. Make the settings file, if there is none. An existing file is never overwritten:
   `if (-not (Test-Path deploy/.env)) { Copy-Item deploy/.env.example deploy/.env }`
3. Generate the Supabase keys. In Git Bash, run these. Git Bash does not open in the repo, so the first line goes to the folder by its full path:
   ```
   cd /e/nidus-prod/deploy
   sh utils/generate-keys.sh --update-env
   rm -f .env.old
   cd ..
   ```
   The script must run from the `deploy` folder, because it writes to the `.env` file in the folder you run it from. It prints every key it makes. With `--update-env` it writes the ones this stack reads into `deploy/.env`: `POSTGRES_PASSWORD`, `JWT_SECRET`, `ANON_KEY`, `SERVICE_ROLE_KEY`, `DASHBOARD_PASSWORD`, `SECRET_KEY_BASE`, `VAULT_ENC_KEY`, `REALTIME_DB_ENC_KEY` and `PG_META_CRYPTO_KEY`. The LOGFLARE, S3 and MINIO values it prints have no line in `deploy/.env`, so they are not written. The `.env.old` file is a copy of `deploy/.env` from before the change, so delete it. Run the script once. Running it again rewrites the database password and the keys, and the stack would no longer match its data.
4. Open `deploy/.env` in a text editor (Notepad is fine) and fill in the values below. Every key in `deploy/.env.example` is listed here. Write each value in full, with no quotes (except the single quotes around `VAPID_KEYS`) and no comment after a value. No value may contain `example.com`, or the scripts refuse to run. `pnpm deploy:prod` also refuses a line or value written in a form compose would read differently, such as a key written twice, and names the key; the rules are in the header of `deploy/.env.example`.

   | Key | Where the value comes from |
   | --- | --- |
   | `PUBLIC_URL` | Type it: `https://nidus.<domain>`, with no trailing slash. |
   | `SITE_URL`, `SUPABASE_PUBLIC_URL` | The same value as `PUBLIC_URL`. |
   | `API_EXTERNAL_URL` | `PUBLIC_URL` with `/auth/v1` added at the end. |
   | `ADDITIONAL_REDIRECT_URLS` | `PUBLIC_URL` with `/**` added at the end. |
   | `VAULT_ROOT_KEY` | Git Bash: `openssl rand -hex 32`. Paste the 64 characters in. This key encrypts every calendar connection. Losing it loses every calendar connection in every backup, so keep a copy in a password manager. |
   | `CALENDAR_STATE_SECRET`, `CALENDAR_SYNC_SECRET`, `PUSH_NOTIFY_SECRET` | Git Bash: `openssl rand -hex 20`, run once for each, so each one is different. Each gives 40 characters. |
   | `GOOGLE_CLIENT_ID`, `GOOGLE_SECRET` | The sign-in Google client. The hosted project has them as `SUPABASE_AUTH_EXTERNAL_GOOGLE_CLIENT_ID` and `_SECRET`. Find them in the Google Cloud console, under APIs and Services, Credentials. |
   | `GOOGLE_CALENDAR_CLIENT_ID`, `GOOGLE_CALENDAR_CLIENT_SECRET` | The calendar Google client, in the same place. The hosted project has them as `GOOGLE_CALENDAR_CLIENT_ID` and `_SECRET`. |
   | `ANTHROPIC_API_KEY` | The Anthropic console. It may be left empty, which turns the shopper off. |
   | `VAPID_KEYS`, `VAPID_SUBJECT` | From the `push.env` file made in `docs/go-live.md`, step 12. Keep the single quotes around the `VAPID_KEYS` value, as that file has them. `VAPID_SUBJECT` is `mailto:` followed by your address. If `push.env` is lost, make a new pair with the VAPID lines of that step, in Git Bash, and use its output. Every phone subscribes again after the move anyway. |
   | `TUNNEL_TOKEN` | Empty until section 2. It may stay empty until then. |
   | `GATEWAY_INTERNAL_URL` | Keep `http://api-gw:8000`. |
   | `BACKUP_DIR` | Keep `E:\nidus-backups`. |

   Keep these as they are, unless you have a reason to change them. Phone and email sign-up stay off.
   `APP_PORT=8088`, `GATEWAY_PORT=8100`, `DB_PORT=5442`, `POOLER_PORT=6553`, `DASHBOARD_USERNAME=supabase` (the name you sign in to Studio with; you may choose another), `GOOGLE_ENABLED=true`, `ENABLE_ANONYMOUS_USERS=true`, `DISABLE_SIGNUP=false`, `ENABLE_EMAIL_SIGNUP=false`, `ENABLE_EMAIL_AUTOCONFIRM=false`, `ENABLE_PHONE_SIGNUP=false`, `ENABLE_PHONE_AUTOCONFIRM=false`, `JWT_EXPIRY=3600`, `MAILER_URLPATHS_CONFIRMATION`, `MAILER_URLPATHS_INVITE`, `MAILER_URLPATHS_RECOVERY` and `MAILER_URLPATHS_EMAIL_CHANGE` (all `/auth/v1/verify`), `POSTGRES_HOST=db`, `POSTGRES_DB=postgres`, `POSTGRES_PORT=5432`, `PGRST_DB_SCHEMAS=public,graphql_public`, `POOLER_TENANT_ID=nidus`, `POOLER_DEFAULT_POOL_SIZE=20`, `POOLER_MAX_CLIENT_CONN=100`, `POOLER_DB_POOL_SIZE=5`, `STUDIO_DEFAULT_ORGANIZATION=Nidus`, `STUDIO_DEFAULT_PROJECT=Nidus`, `FUNCTIONS_VERIFY_JWT=false`.

   Studio is Supabase's own admin page for the database. Section 11 says how to reach it.
5. Copy the finished `deploy/.env` into a password manager now. Section 8 says why.
6. Run the first deploy: `pnpm deploy:prod` (section 6). It starts the stack and applies the migrations. Answer `y` when it asks to push them. It stops and names any key that is still empty or still says `example.com`.

## 2. The tunnel (Cory's Cloudflare account)

1. Add the domain to Cloudflare, if it is not there yet.
2. In Cloudflare Zero Trust, open Networks, then Tunnels, and create a tunnel of the Cloudflared type.
3. Copy the token shown under "Install and run a connector". Cloudflare shows it once, when the tunnel is created, so copy it before you leave that page. Put it in `TUNNEL_TOKEN` in `deploy/.env`.
4. Add a public hostname with these fields: Subdomain `nidus`, Domain `<domain>`, Type `HTTP`, URL `caddy:80`. Save.
5. Do not start the tunnel yet. Step 5 of section 4 starts it, after the data has moved. Set `TUNNEL_TOKEN` (step 3) before the tunnel starts: with it empty, `cloudflared` restarts in a loop.

## 3. The Google addresses (Cory's Google account)

1. In the Google Cloud console, open APIs and Services, then Credentials.
2. Open the sign-in client. Under Authorised JavaScript origins, add `https://nidus.<domain>`. Under Authorised redirect URIs, add `https://nidus.<domain>/auth/v1/callback`. Save.
3. Open the calendar client. Under Authorised redirect URIs, add `https://nidus.<domain>/functions/v1/calendar-connect/callback`. Save.
4. If one client serves both, add every address above to it.
5. If Google no longer shows a client's secret, add a new secret to that client. Put the sign-in client's secret in `GOOGLE_SECRET`, or the calendar client's in `GOOGLE_CALENDAR_CLIENT_SECRET`, in `deploy/.env`, then run `pnpm deploy:prod`.
6. Leave the hosted project's addresses in place. The way back (section 5) needs them.

## 4. The cutover, in one sitting

Before step 2, tell the family to stop using the app, and switch the Wall tablets off, until step 9 is done. Anything written on the old address after the copy time (step 2 prints it) is not carried over.

Nobody signs in at the new address before step 2 has finished. A sign-in creates a new empty household, and the migration then refuses to run.

1. Run `pnpm deploy:prod` (section 6). Answer `y` when it asks to push the migrations. The migration needs every migration applied.
2. Migrate the data:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1
   ```
   The script asks `Hosted database connection string (typing is hidden, nothing is saved)`. In the Supabase dashboard, choose Connect, and copy the Session pooler string. Replace `[YOUR-PASSWORD]` in it with the hosted database password, then paste the string at the prompt. If you do not know the password, reset it under Project Settings, Database. If the new password has any character other than a letter or a digit, reset it again until it has only letters and digits. The string needs `sslmode=require`; if it names no `sslmode`, the script requires TLS. Nothing appears on screen while you type.

   Read the output in this order:
   - `Step 1: checking the source. Nothing is written to this PC.` The script prints a table of row counts, then `Preflight passed: ... Nothing has been written.` If it says `Refused: ... calendar secrets do not decrypt on the source`, connect that calendar again on the old address in Settings, then run step 2 again. If it says the source has no household, stop and check the connection string.
   - `Step 2` checks that this PC's database is empty and that every migration is applied. A refusal there changes nothing.
   - `Step 3` compares the columns of `auth.users` and `auth.identities`, and copies nothing. `Step 4` copies the rows, the calendar secrets and the four named cron secrets in one transaction. The script creates the named secrets itself; you do not write them by hand. Step 4 prints `Copy taken at <time> UTC`. Write that time down.
   - `Step 5: the report` prints a table with the columns Table, Source, ThisPc, Checksum and Result. `match` is good. `left out on purpose` is expected for `push_subscriptions` and `push_deliveries`. `NOTE` on `synced_events` is fine: calendar sync wrote on the old side after the copy, and syncs again here. `MISMATCH` is a failure.
   - The report then prints `Calendar secrets: match`, four lines `Named secret ...: present, matches deploy/.env`, and the last line `Every count and value matches. The data is on this PC.` The script exits 0 then. Any line starting `The report does not match:` means it exits 1.

   If it fails:
   - Before anything is kept, nothing needs wiping. Any `Refused:` or `Stopped:` line in step 1 or step 2, and any `The load stopped on this PC. Nothing was kept` line, means the PC's database is still empty. Fix the cause and run step 2 again.
   - If the report fails after a load was kept, do not wipe anything. Fix the cause, then run:
     ```
     powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1 -ReportOnly
     ```
   - If the last line says the temporary directory in the database container is still there, the script exits 1. Remove it with `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml exec -T -u root db rm -rf /tmp/nidus-migrate /tmp/nidus-migrate.sh`.
3. Check the report says `Every count and value matches` (exit 0). Do not go on otherwise. If only a calendar's Vault secret is the trouble, connect each calendar again in Settings instead: Google through its consent screen, an iPhone calendar by pasting its public link again.
4. Register the nightly backup, and back up once by hand:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1
   powershell -ExecutionPolicy Bypass -File deploy/backup.ps1
   ```
   Check that a `nidus-*.dump` file is in `E:\nidus-backups` and that `E:\nidus-backups\backup.log` has an `OK` line. Then copy `deploy/.env` into the password manager again, now that `TUNNEL_TOKEN` is filled in.
5. Start the tunnel:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml --profile tunnel up -d
   ```
6. Run the smoke check on the public address:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl https://nidus.<domain> -AnonKey <ANON_KEY>
   ```
   Every line must say `PASS`, and the last line must be `All checks passed.`
7. On one phone, install the app from `https://nidus.<domain>` as `docs/go-live.md`, step 10 says, then sign in. Check that events show, that the calendars show as connected in Settings, and that the shopper runs. Turn notifications on and tap "Send a test", as `docs/go-live.md`, step 12, item 8 says.
8. Pause the hosted project: in the Supabase dashboard, open Project Settings, General, and choose Pause project. Stop Netlify's builds: in Netlify, open Site configuration, then Build & deploy, then Build settings, and choose Stop builds. Do this before any phone moves, so no phone is notified twice.
9. Move the phones and the Wall tablets. Each phone opens `https://nidus.<domain>`, installs the app from there, signs in and turns notifications on again, because push subscriptions do not move. On each Wall, set the start URL to `https://nidus.<domain>/` and pair it again, as `docs/go-live.md`, step 11, says. In Settings, under Wall tablets, unpair the old ones.

Starting over. Until step 8 is done, and only to start the whole cutover again, you may wipe the PC's database:
```
docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml down -v
```
That deletes the PC's database and nothing else; the hosted project is not touched. Then begin this section again at step 1. After step 8, this command deletes the household's data. It must never be run then.

## 5. The way back, within 14 days

1. Stop the PC stack:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml stop
   ```
   If the tunnel is running, put `--profile tunnel` before `stop`.
2. In the Supabase dashboard, open the paused hosted project and restore it.
3. The old Netlify address, `https://<site>`, still serves its last build, so nothing is rebuilt. Leave Netlify's builds stopped.
4. Set each Wall's start URL back to `https://<site>`, and pair it again. Each phone opens the old address and installs the app again.
5. Anything written on the PC in between is not carried back.
6. After 14 days, delete the hosted project and the Netlify site. Do this only once section 8 has the date of a passed restore drill written in it.

## 6. Deploying

Production deploys only from `E:\nidus-prod`, on project `nidus-prod`. A linked git worktree can never deploy `nidus-prod`; the deploy refuses to run from one.

1. Get the latest code: `git pull`.
2. Check the folder has no changes. The deploy refuses while any tracked file is modified, or while there are untracked files under `src`, `public` or `supabase`. Commit or stash them, or use `-AllowDirty` in step 5.
3. Run `pnpm deploy:prod`. It prints the branch and commit it is deploying, and warns if the branch is not `master`. It then installs packages from the lock file, builds the app for `PUBLIC_URL`, starts the stack, and loads `deploy/Caddyfile` into Caddy. Then it checks for pending migrations, copies the site and the functions, restarts the functions, checks the served app is the new build, and runs the smoke check. It ends with `Deploy finished: every smoke check passed.` and exits 0 only if every check passed.
4. When it lists migrations and asks `Push these to production? (y/n)`, answer `y` to push them. Answering `n` stops the deploy. Nothing else is changed, but if `deploy/Caddyfile` changed, Caddy already has the new file.
5. Switches go on the same line, with no `--`:
   - `pnpm deploy:prod -AllowDirty` deploys with uncommitted changes. Use it only on purpose.
   - `pnpm deploy:prod -SkipMigrations` skips the migration check.
6. A change to `deploy/Caddyfile` needs no separate step. Right after the stack is up, and before the migrations, the deploy copies the file into the `caddy` container, checks it with `caddy validate`, and reloads Caddy. A file Caddy cannot load stops the deploy with Caddy's own reason, and the previous settings keep serving; that file must then be fixed or reverted before the next restart, because a restart reads the file on disk.

## 7. Start and stop

1. Start Docker Desktop first, and wait until it says it is running.
2. Start the stack:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml up -d
   ```
   To start the tunnel too, put `--profile tunnel` before `up`.
3. Stop the stack:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml stop
   ```
   If the tunnel is running, put `--profile tunnel` before `stop`.
4. After a PC restart, the services come back by themselves, unless the stack was stopped with the command in step 3. A stopped stack stays stopped until you start it.

## 8. Backups and the restore drill

1. Register the nightly task, once, from `E:\nidus-prod`. The task runs the copy of `backup.ps1` in the folder it was registered from:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1
   ```
   It prints `Registered 'Nidus backup': daily at 03:30 as <your user name>`. Running it again replaces the task. Cutover step 4 also does this.
2. Back up now:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/backup.ps1
   ```
   A good run prints `Backed up nidus-yyyyMMdd-HHmm.dump (N bytes). Kept N; removed M older.`
3. What a run leaves behind:
   - A dump in `E:\nidus-backups`, named `nidus-yyyyMMdd-HHmm.dump`. A dump is written under a `.part` name and renamed only after it checks out. A `.part` file left by an interrupted run is removed by the next run. The newest 14 dumps are kept, and older ones are removed after a good dump.
   - The log is `E:\nidus-backups\backup.log`. Each line starts with the time, and there are five kinds: `OK nidus-....dump <bytes> bytes; kept N, removed M` for a good backup; `FAILED <reason>`, one for each failed attempt; `RETRY in 600 s (attempt 2 of 3)`, after a failed attempt when another attempt will run; `WARN could not remove old dump <name>.dump: <reason>`; and `WARN could not list the dumps for retention: <reason>`. A WARN means the new backup is good: only the cleanup failed, and the run still counts as a success.
   - If the env file or the backup folder is the problem, the backup cannot write its log there, so the line goes to `%LOCALAPPDATA%\Nidus\backup.log`.
   - Some failures stop a run at once, and the older backups are kept: no household yet, a Vault key that is not the `VAULT_ROOT_KEY` in `deploy/.env`, and a dump that is missing a table. The reason is in the log.
4. The scheduled task runs `backup.ps1` every day at 03:30, with `-Retries 2`. A night gets up to three attempts, ten minutes apart. An attempt is tried again only when waiting can change the result: the database container is not running or not ready yet (for example, Docker Desktop is not ready), or a dump or copy step fails. A bad env file or `BACKUP_DIR` stops the run before any attempt. If the three attempts all fail, the log has a `FAILED` line for each, and the older backups are kept. The task runs only while you are signed in, which is why section 10 sets automatic sign-in.
5. The restore drill. Do it once after the first backup, and again after any change to the backup or restore scripts. It restores a dump into a second, separate database, so production is not touched.
   1. Make the drill's settings file. It is a copy of `deploy/.env` with the four port keys changed:
      ```
      Copy-Item deploy/.env deploy/.env.drill
      (Get-Content deploy/.env.drill) -replace '^APP_PORT=.*', 'APP_PORT=8188' -replace '^GATEWAY_PORT=.*', 'GATEWAY_PORT=8200' -replace '^DB_PORT=.*', 'DB_PORT=5542' -replace '^POOLER_PORT=.*', 'POOLER_PORT=6653' | Set-Content deploy/.env.drill -Encoding utf8
      ```
   2. Start only the drill's database and its Auth service:
      ```
      docker compose -p nidus-drill --env-file deploy/.env.drill -f deploy/docker-compose.yml up -d --wait db auth
      ```
      Nothing else runs in the drill, so it cannot sync a calendar or send a notification.
   3. Push the migrations into the drill's database. The password is read from the file and is never printed:
      ```
      $pw = (Get-Content deploy/.env.drill | Where-Object { $_ -like 'POSTGRES_PASSWORD=*' } | Select-Object -First 1) -replace '^POSTGRES_PASSWORD=', ''
      $env:PGPASSWORD = $pw
      try { corepack pnpm exec supabase db push --agent no --db-url "postgresql://postgres@127.0.0.1:5542/postgres?sslmode=disable" --yes } finally { Remove-Item Env:PGPASSWORD; $pw = $null }
      ```
   4. Restore the newest dump into the drill. Use the name of the dump with the latest date in `E:\nidus-backups`:
      ```
      powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File E:\nidus-backups\<newest nidus-*.dump> -Project nidus-drill -EnvFile deploy/.env.drill -Drill
      ```
   5. A good result, all of these:
      - `The transaction committed.` is printed, and then the row count of each table.
      - `Calendar Account secrets that decrypt: N of N`, with the two numbers equal.
      - `Named Vault secrets that decrypt: 4 of 4`.
      - `pg_cron jobs active: 0`.
      - The command exits with no `warning:` line and no error.
      Compare the row counts with production's: in a psql session on production (the command is in section 12, step 2), run `select count(*) from public.<table>;` for each table the restore printed. The numbers should match.
   6. Tear down the drill only:
      ```
      docker compose -p nidus-drill --env-file deploy/.env.drill -f deploy/docker-compose.yml down -v
      ```
      The `-v` deletes the drill's volumes. Only ever run it for `nidus-drill`, never for `nidus-prod`.
6. Keep a copy of `deploy/.env` in a password manager. A backup's calendar secrets open only with the `VAULT_ROOT_KEY` in that file. Without it, a restored backup cannot read its calendar connections.

Last restore drill: not yet run. When it passes, write the date here: ____________

## 9. Restore for real (a new PC or a lost disk)

1. Install Docker Desktop, Git and Node.js 22 (Node comes with corepack). Set up the PC as section 10 says.
2. Clone the repo and install its packages, as section 1, step 1 says:
   ```
   git clone https://github.com/andydarknessb/Nidus.git E:\nidus-prod
   cd E:\nidus-prod
   corepack pnpm install --frozen-lockfile
   ```
3. Put the saved `deploy/.env` back before anything is started. Copy it from the password manager to `E:\nidus-prod\deploy\.env`. On a new disk the database takes its Vault key from `VAULT_ROOT_KEY` in this file when it first starts. If the database's key file and `VAULT_ROOT_KEY` ever differ, the stack refuses to start the database.
4. Run `pnpm deploy:prod`. It starts the whole stack and applies the migrations. Answer `y` when it asks to push them.
5. Restore the newest backup, with no `-Drill`:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File E:\nidus-backups\<newest nidus-*.dump>
   ```
   If `E:\nidus-backups` is gone, use the copy of the newest dump. The restore refuses to run unless the database has no household and no migration is pending. It exits 0 only when every Calendar Account secret and the four named secrets decrypt. If some do not decrypt, the `VAULT_ROOT_KEY` in `deploy/.env` is not the one the backup was made with. Calendar connections come back only with the same `VAULT_ROOT_KEY`; otherwise connect each calendar again in Settings.
6. Start the tunnel:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml --profile tunnel up -d
   ```
7. Register the nightly task again: `powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1`.
8. Every Wall pairs again and every phone signs in again, because sessions are not in a backup.

## 10. The PC

1. Stop the PC from sleeping on mains power: `powercfg /change standby-timeout-ac 0`
2. Turn hibernate off: `powercfg /hibernate off`, in an administrator PowerShell.
3. Sign in automatically at startup. Download Autologon from learn.microsoft.com/sysinternals (Microsoft Sysinternals), run it, enter the account's user name, domain and password, and choose Enable.
4. In Docker Desktop, open Settings, then General, and turn on Start Docker Desktop when you sign in to your computer.
5. Set Windows Update active hours: Settings, Windows Update, Advanced options, Active hours. Set them to the hours the PC is in use, so Windows does not restart it for updates during them.

## 11. When it breaks

1. Docker hangs: its commands stop answering, or Docker Desktop stays stuck. In PowerShell, run `wsl --shutdown`. Start Docker Desktop from the Start menu and wait until it says it is running. The services come back by themselves.
2. Read a service's log:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml logs functions
   ```
   Use `db`, `auth`, `caddy` or `cloudflared` in place of `functions` for the others.
3. Check the stack from the PC:
   ```
   powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl http://127.0.0.1:8088 -AnonKey <ANON_KEY>
   ```
   If this passes and `https://nidus.<domain>` does not, the fault is in the tunnel: read the `cloudflared` log in step 2.
4. Open Studio at `http://127.0.0.1:8100` on the PC, and sign in with `DASHBOARD_USERNAME` and `DASHBOARD_PASSWORD` from `deploy/.env`. Studio is reachable from this PC only.

## 12. Rotating a secret

1. A value that a function reads, such as `CALENDAR_STATE_SECRET`, `CALENDAR_SYNC_SECRET`, `PUSH_NOTIFY_SECRET`, `GOOGLE_CALENDAR_CLIENT_SECRET` or `ANTHROPIC_API_KEY`: change it in `deploy/.env`, then run `pnpm deploy:prod`. The functions read these from `deploy/.env` when the stack starts, and the deploy restarts them. Never change `VAPID_KEYS`: a new pair ends every phone's notifications. Run the deploy after any edit to `deploy/.env`, even one that is not a function value: the nightly backup reads the same file, and it stops on a value the deploy would refuse.
2. `CALENDAR_SYNC_SECRET` and `PUSH_NOTIFY_SECRET` also have a copy in Vault, which the cron jobs send. After step 1, update that copy in a psql session on the database. Open it with:
   ```
   docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml exec db psql -n -U supabase_admin -d postgres
   ```
   The `-n` flag turns off line editing and the command history. Type the statements below at the `postgres=#` prompt, and type `\q` to leave. Find the id first:
   ```
   select id from vault.secrets where name = 'calendar_sync_secret';
   ```
   Then, with the id it returned, and with the new value from `deploy/.env` typed in place of `<the new value>`:
   ```
   select vault.update_secret('<id>', '<the new value>', 'calendar_sync_secret', 'The shared secret the calendar sync cron job sends.');
   ```
   For `PUSH_NOTIFY_SECRET`, use the name `push_notify_secret` and the description `The shared secret the push notify cron job sends.`
3. `JWT_SECRET` change: this signs out every phone and unpairs every Wall tablet. In Git Bash, run `cd /e/nidus-prod/deploy`, then `sh utils/generate-keys.sh`, then `cd ..`. Do not add `--update-env`, which rewrites every key. Without it the script only prints the keys. If it asks whether to update `.env`, answer `n`. Copy only `JWT_SECRET`, `ANON_KEY` and `SERVICE_ROLE_KEY` from its output into `deploy/.env`, and leave every other value as it is. Then run `pnpm deploy:prod`. Each phone signs in again, and each Wall tablet pairs again, as `docs/go-live.md`, step 11 says.
4. Never change `VAULT_ROOT_KEY`. The database's Vault key is fixed when the database first starts. The `vault-key` service refuses to start the database if the key file and `VAULT_ROOT_KEY` differ, and calendar connections and backups depend on that key.
5. Changing `POSTGRES_PASSWORD` in `deploy/.env` alone breaks the stack, because the database keeps the password it was made with. Changing it is not covered here. Changing `VAULT_ENC_KEY` or `REALTIME_DB_ENC_KEY` is not covered here either.
