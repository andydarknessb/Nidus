# Production

How Nidus runs on the PC at `E:\nidus`: the stack, the one public address, the data move, backups, and the way back. [ADR 0008](adr/0008-self-hosted-on-the-household-pc.md) records the decision and [spec 0021](specs/0021-the-pc-as-production.md) the design.

Work top to bottom the first time. Commands run in Windows PowerShell 5.1 from the repo root, except the steps marked Git Bash. The Supabase CLI is always run as `pnpm supabase`. Every value in `deploy/.env` is a secret: keep it out of commits, logs and chat, and do not type one onto a command line.

## 1. First set-up

1. Make the settings file, if there is none. An existing file is never overwritten:
   `if (-not (Test-Path deploy/.env)) { Copy-Item deploy/.env.example deploy/.env }`
2. In Git Bash, from the repo root, run `sh deploy/utils/generate-keys.sh`. Copy every value it prints into `deploy/.env`, under the matching key.
3. Set `DASHBOARD_USERNAME` to the name you will sign in to Studio with. Studio is Supabase's own admin page for the database; section 11 says how to reach it.
4. Set `PUBLIC_URL=https://nidus.<domain>`, with no trailing slash. Set `SITE_URL`, `API_EXTERNAL_URL` and `SUPABASE_PUBLIC_URL` to that same address. Set `ADDITIONAL_REDIRECT_URLS` to that address with `/**` added. Leave `ENABLE_ANONYMOUS_USERS=true` and `DISABLE_SIGNUP=false` as they are.
5. Set the ports: `APP_PORT=8088`, `GATEWAY_PORT=8100`, `DB_PORT=5442`, `POOLER_PORT=6553`. Set `GATEWAY_INTERNAL_URL=http://<gateway service>:8000`, using the gateway's service name in `deploy/docker-compose.yml`. Leave `BACKUP_DIR` as `E:\nidus-backups`.
6. Carry these values over from the hosted project. The hosted project does not show its secrets again, so take each value from its source:
   - `GOOGLE_CLIENT_ID` and `GOOGLE_SECRET` for sign-in, and `GOOGLE_ENABLED=true`: the sign-in OAuth client in the Google Cloud console, under APIs and Services, Credentials.
   - `GOOGLE_CALENDAR_CLIENT_ID` and `GOOGLE_CALENDAR_CLIENT_SECRET` for calendars: the calendar OAuth client, in the same place. If one client serves both, use its values for both pairs.
   - `ANTHROPIC_API_KEY`: the Anthropic console.
   - `VAPID_KEYS` and `VAPID_SUBJECT`: the `push.env` file made for production in `docs/go-live.md`, step 12. `VAPID_SUBJECT` is `mailto:` followed by your address. Keep the single quotes around the `VAPID_KEYS` value, as that step shows. If `push.env` is lost, make a new pair with the VAPID lines of that step (Git Bash) and put its output in `VAPID_KEYS`. Every phone subscribes again after the move anyway.
7. Make three new values, which are not carried over: `CALENDAR_STATE_SECRET`, `CALENDAR_SYNC_SECRET` and `PUSH_NOTIFY_SECRET`. Each is a new random string of 40 letters and digits, for example one from a password manager's generator set to letters and digits only.
8. Do section 2 first, to get `TUNNEL_TOKEN`. Then run `pnpm deploy:prod` (section 6). It stops at the first empty key and names the keys that are empty. Step 1 of section 4 runs the same command again, which is harmless.

## 2. The tunnel (Cory's Cloudflare account)

1. Add the domain to Cloudflare, if it is not there yet.
2. In Cloudflare Zero Trust, open Networks, then Tunnels, and create a tunnel of the Cloudflared type.
3. The token is shown once, when the tunnel is created, under "Install and run a connector". Copy it into `TUNNEL_TOKEN` in `deploy/.env`.
4. Add a public hostname with these fields: Subdomain `nidus`, Domain `<domain>`, Type `HTTP`, URL `caddy:80`. Save.
5. Do not start the tunnel yet. Step 5 of section 4 starts it, after the data has moved.

## 3. The Google addresses (Cory's Google account)

1. In the Google Cloud console, open APIs and Services, then Credentials.
2. Open the sign-in OAuth client. Under Authorised JavaScript origins, add `https://nidus.<domain>`. Under Authorised redirect URIs, add `https://nidus.<domain>/auth/v1/callback`. Save.
3. If Google no longer shows the sign-in client's secret, add a new secret on that client and put it in `GOOGLE_SECRET` in `deploy/.env`. Do the same for the calendar client, and put its new secret in `GOOGLE_CALENDAR_CLIENT_SECRET`. The deploy in section 4 picks them up.
4. Open the calendar OAuth client. Under Authorised redirect URIs, add `https://nidus.<domain>/functions/v1/calendar-connect/callback`. Save.
5. If one client serves both, add all the addresses above to it.
6. Leave the hosted project's addresses in place. The way back (section 5) needs them.

## 4. The cutover, in one sitting

Nobody signs in at the new address before step 3 has finished. A sign-in creates a new empty household, and the migration then refuses to run.

The migration needs every migration applied and a production database with no household in it. Step 1 applies the migrations.

1. Run `pnpm deploy:prod`. When it asks `Push these to production? (y/n)`, answer `y`.
2. Migrate the data: `powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1`. Run it with no `-SourceUrl`. It then asks for the hosted connection string. In the Supabase dashboard, choose Connect, copy the Session pooler string, and paste it at the prompt with `[YOUR-PASSWORD]` replaced by the hosted database password. If you do not know that password, reset it under Project Settings, Database. If the new password has any character other than a letter or a digit, reset it again until it has only letters and digits. The script never prints the string.
3. Read the report. Each table's row count matches its hosted count, the two checksums match, and the Vault count matches the number of Calendar Accounts. Push subscriptions are left out on purpose and may differ. Then, in Studio's SQL editor, run `select name from vault.secrets where name in ('calendar_sync_url', 'calendar_sync_secret', 'push_notify_url', 'push_notify_secret');`. It must return all four names. For any that is missing, create it with `select vault.create_secret('<value>', '<name>');`, using these values from `deploy/.env`: `calendar_sync_url` is `<GATEWAY_INTERNAL_URL>/functions/v1/calendar-sync`; `calendar_sync_secret` is `CALENDAR_SYNC_SECRET`; `push_notify_url` is `<GATEWAY_INTERNAL_URL>/functions/v1/push-notify`; `push_notify_secret` is `PUSH_NOTIFY_SECRET`. If the migration fails or was refused, see "Starting over" below the list. If only the Vault step fails, connect each calendar again in Settings instead: Google through its consent screen, an iPhone calendar by pasting its public link again.
4. Register the nightly backup: `powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1`. Then back up once by hand: `powershell -ExecutionPolicy Bypass -File deploy/backup.ps1`. Check that a `nidus-*.dump` file is now in `E:\nidus-backups`. Save a copy of `deploy/.env` in a password manager.
5. Start the tunnel: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml --profile tunnel up -d`
6. Run the smoke check on the public address: `powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl https://nidus.<domain> -AnonKey <ANON_KEY>`. Every check must say PASS. `ANON_KEY` is the one key here the app already sends from every browser, so it is public by design.
7. On one phone, install the app from `https://nidus.<domain>` as `docs/go-live.md`, step 10, describes, then sign in. Check that events show, that the calendars show as connected in Settings, and that the shopper runs. Turn notifications on and tap "Send a test", as `docs/go-live.md`, step 12, item 8, says.
8. In the Supabase dashboard, open Project Settings, General, and choose Pause project. In Netlify, open the site's Site configuration, then Build & deploy, then Build settings, and choose Stop builds. Do this before any phone moves, so no phone is notified twice.
9. Move the phones and the Wall tablets. Each phone opens `https://nidus.<domain>`, installs the app from there, signs in and turns notifications on again, because push subscriptions do not move. Set each Wall's start URL to `https://nidus.<domain>/`, and pair the Wall again as `docs/go-live.md`, step 11, says. In Settings, under Wall tablets, unpair the old ones.

Starting over. Until step 8 is done, if the migration fails or is refused, run `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml down -v`. That wipes the PC's database and nothing else; the hosted project is not touched. Then start this section again at step 1. After step 8, this command destroys the household's data and must never be run.

## 5. The way back, within 14 days

1. Stop the PC stack: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml stop`. If the tunnel is running, put `--profile tunnel` before `stop`.
2. In the Supabase dashboard, open the paused hosted project and restore it.
3. The old Netlify address, `https://<site>`, still serves its last build, so nothing is rebuilt. Leave Netlify's builds stopped.
4. Set each Wall's start URL back to `https://<site>`, and pair it again. Each phone opens the old address and installs the app again.
5. Anything written on the PC in between is not carried back.
6. After 14 days, delete the hosted project and the Netlify site. Do this only once section 8 has the date of a passed restore drill written in it.

## 6. Deploying

1. Commit any changes under `src/`, `public/` and `supabase/`. The deploy stops while there are uncommitted changes in those folders.
2. Run `pnpm deploy:prod`. It builds the app, copies the site and the functions, restarts the functions and runs the smoke check. It exits with 0 only if every check passes.
3. If it lists migrations and asks `Push these to production? (y/n)`, answer `y` only for migrations you expect.
4. To deploy with uncommitted changes, run `pnpm deploy:prod -- -AllowDirty`. To skip the migration step, run `pnpm deploy:prod -- -SkipMigrations`. Use either only on purpose.

## 7. Start and stop

1. Start Docker Desktop first, and wait until it says it is running.
2. Start the stack: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml up -d`. To start the tunnel too, put `--profile tunnel` before `up`.
3. Stop the stack: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml stop`. If the tunnel is running, put `--profile tunnel` before `stop`.
4. After a PC restart, the services come back by themselves, unless the stack was stopped with the command above. A stopped stack stays stopped until you start it.

## 8. Backups and the restore drill

1. Register the nightly backup, once: `powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1`. This makes the Windows task "Nidus backup", which runs `deploy/backup.ps1` every day at 03:30.
2. Back up now: `powershell -ExecutionPolicy Bypass -File deploy/backup.ps1`.
3. Backups are written to `E:\nidus-backups` as `nidus-yyyyMMdd-HHmm.dump`. The newest 14 are kept. Each run adds a line to `E:\nidus-backups\backup.log`.
4. Make the drill's settings file, once: `if (-not (Test-Path deploy/.env.drill)) { Copy-Item deploy/.env deploy/.env.drill }`. Then open `deploy/.env.drill` in a text editor and set `APP_PORT=8188`, `GATEWAY_PORT=8200`, `DB_PORT=5542` and `POOLER_PORT=6653`. Keep every other value.
5. Start only the drill's database: `docker compose -p nidus-drill --env-file deploy/.env.drill -f deploy/docker-compose.yml up -d --wait db`. Nothing else runs in the drill, so it cannot sync calendars or send notifications.
6. Push the migrations into the drill's database. The password is read from the file, so you do not type it. If the CLI asks to confirm, answer `y`:
   ```
   $pw = (Get-Content deploy/.env.drill | Where-Object { $_ -like 'POSTGRES_PASSWORD=*' }) -replace '^POSTGRES_PASSWORD=', ''
   pnpm supabase db push --db-url "postgresql://postgres:$pw@127.0.0.1:5542/postgres"
   ```
7. Restore the newest backup into the drill: `powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File E:\nidus-backups\<newest backup file> -Project nidus-drill -EnvFile deploy/.env.drill`. The restore prints each table's row count and how many calendar secrets decrypt. Compare the counts with the same tables in production, in Studio (section 11). Every calendar secret should decrypt. If the count is short, the script says so: stored secrets open only with the `VAULT_ENC_KEY` they were saved under.
8. Tear the drill down: `docker compose -p nidus-drill --env-file deploy/.env.drill -f deploy/docker-compose.yml down -v`. This is the drill project only. Never run `down -v` against `nidus-prod`.
9. Keep `deploy/.env` in a password manager too (section 4, step 4). A backup's calendar secrets open only with the `VAULT_ENC_KEY` in that file.

Last restore drill: not yet run. When it passes, write the date here: ____________

## 9. Restore for real (a new PC or a lost disk)

1. Install Docker Desktop, Node.js and pnpm. Set the PC up as section 10 says.
2. Clone the Nidus repo from GitHub into `E:\nidus`, then run `pnpm install` in it.
3. Put the saved `deploy/.env` back, from the password manager, as `deploy/.env` in the repo.
4. Run `pnpm deploy:prod`. The database is empty, so answer `y` when it asks to push the migrations.
5. Restore the newest backup: `powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File E:\nidus-backups\<newest nidus-*.dump file, or its copy>`. The restore refuses to run unless the database has no household in it and every migration is applied.
6. Start the tunnel: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml --profile tunnel up -d`
7. Calendar connections come back only if `deploy/.env` has the same `VAULT_ENC_KEY` as the stack that made the backup. Otherwise, connect each calendar again in Settings.

## 10. The PC

1. Stop the PC from sleeping on mains power: `powercfg /change standby-timeout-ac 0`
2. Turn hibernate off: `powercfg /hibernate off`, in an administrator PowerShell.
3. Sign in automatically at startup. Download Autologon from learn.microsoft.com/sysinternals (Microsoft Sysinternals), run it, enter the account's user name, domain and password, and choose Enable.
4. In Docker Desktop, open Settings, then General, and turn on Start Docker Desktop when you sign in to your computer.
5. Set Windows Update active hours: Settings, Windows Update, Advanced options, Active hours. Set them to the hours the PC is in use, so Windows does not restart it for updates during them.

## 11. When it breaks

1. Docker hangs: its commands stop answering, or Docker Desktop stays stuck. In PowerShell, run `wsl --shutdown`. Start Docker Desktop from the Start menu and wait until it says it is running. The services come back by themselves.
2. Read a service's log: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml logs functions`. Use `db`, `auth`, `caddy` or `cloudflared` in place of `functions` for the others.
3. Check the stack from the PC: `powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl http://127.0.0.1:8088 -AnonKey <ANON_KEY>`. If this passes and `https://nidus.<domain>` does not, the fault is in the tunnel: read the `cloudflared` log in step 2.
4. Open Studio, Supabase's own admin page for the database, at `http://127.0.0.1:8100` on the PC. Sign in with `DASHBOARD_USERNAME` and `DASHBOARD_PASSWORD` from `deploy/.env`. Studio is reachable from this PC only.

## 12. Rotating a secret

1. To change a value that a function reads (such as `CALENDAR_STATE_SECRET`, or a Google or Anthropic key), change it in `deploy/.env`, then run `pnpm deploy:prod`. Never change `VAPID_KEYS`: a new pair ends every phone's notifications.
2. For `CALENDAR_SYNC_SECRET` or `PUSH_NOTIFY_SECRET`, also change its Vault copy. In Studio's SQL editor, find the id: `select id from vault.secrets where name = 'calendar_sync_secret';` (or `'push_notify_secret'`). Then run `select vault.update_secret('<id>', '<the new value>');`, using the value now in `deploy/.env`.
3. To change `JWT_SECRET`, make a new `JWT_SECRET`, `ANON_KEY` and `SERVICE_ROLE_KEY` with `sh deploy/utils/generate-keys.sh` in Git Bash, and copy only those three into `deploy/.env`. Keep every other value. Then run `pnpm deploy:prod`, which rebuilds the app with the new anon key. This signs out every phone and unpairs every Wall tablet. Each phone signs in again, and each Wall pairs again as `docs/go-live.md`, step 11, says.
4. Never change `VAULT_ENC_KEY` in place. The Vault secrets open only with the key they were saved under.
5. Do not change `POSTGRES_PASSWORD` in `deploy/.env` alone. The database keeps the password it was made with, so the two no longer agree. Changing it is not covered here.
