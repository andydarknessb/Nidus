# Production

How Nidus runs on the PC at `E:\nidus`: the stack, the one public address, the data move, backups, and the way back. [ADR 0008](adr/0008-self-hosted-on-the-household-pc.md) records the decision and [spec 0021](specs/0021-the-pc-as-production.md) the design.

Work top to bottom the first time. Commands run in Windows PowerShell 5.1 from the repo root, except the two steps marked Git Bash. Every value in `deploy/.env` is a secret. Keep it out of commits, logs and chat.

## 1. First set-up

1. Make the settings file: `Copy-Item deploy/.env.example deploy/.env`
2. In Git Bash, from the repo root, run `sh deploy/utils/generate-keys.sh`. Put the values it makes into `deploy/.env` under `POSTGRES_PASSWORD`, `JWT_SECRET`, `ANON_KEY`, `SERVICE_ROLE_KEY`, `VAULT_ENC_KEY` and `DASHBOARD_PASSWORD`.
3. Set `DASHBOARD_USERNAME` to the name you will sign in to Studio with (section 9).
4. Set `PUBLIC_URL=https://nidus.<domain>`. Set `SITE_URL`, `API_EXTERNAL_URL` and `SUPABASE_PUBLIC_URL` to that same address. Set `ADDITIONAL_REDIRECT_URLS` to that address with `/**` added. Leave `ENABLE_ANONYMOUS_USERS=true` and `DISABLE_SIGNUP=false` as they are.
5. Set the ports: `APP_PORT=8088`, `GATEWAY_PORT=8100`, `DB_PORT=5442`, `POOLER_PORT=6553`. Set `GATEWAY_INTERNAL_URL=http://<gateway service>:8000`, using the gateway's service name in `deploy/docker-compose.yml`. Leave `BACKUP_DIR` as `E:\nidus-backups`.
6. Carry these values over from the hosted project. The hosted project does not show its secrets again, so take each value from its source:
   - `GOOGLE_CLIENT_ID` and `GOOGLE_SECRET` for sign-in, and `GOOGLE_ENABLED=true`: the sign-in OAuth client in the Google Cloud console, under APIs and Services, Credentials.
   - `GOOGLE_CALENDAR_CLIENT_ID` and `GOOGLE_CALENDAR_CLIENT_SECRET` for calendars: the calendar OAuth client, in the same place. If one client serves both, use its values for both pairs.
   - `ANTHROPIC_API_KEY`: the Anthropic console.
   - `VAPID_KEYS` and `VAPID_SUBJECT`: the `push.env` file made for production in `docs/go-live.md`, step 12. `VAPID_SUBJECT` is `mailto:` followed by your address. If `push.env` is lost, make a new pair with the VAPID lines of that step (Git Bash) and put its output in `VAPID_KEYS`. Every phone subscribes again after the move anyway.
7. Make three new values, which are not carried over: `CALENDAR_STATE_SECRET`, `CALENDAR_SYNC_SECRET` and `PUSH_NOTIFY_SECRET`. Each is a new random string of 40 letters and digits, for example one from a password manager's generator set to letters and digits only.
8. Do section 2 first, to get `TUNNEL_TOKEN`. Then run `pnpm deploy:prod`. It stops at the first empty key and names the keys that are empty.

## 2. The tunnel (Cory's Cloudflare account)

1. Add the domain to Cloudflare, if it is not there yet.
2. In Cloudflare Zero Trust, open Networks, then Tunnels, and create a tunnel of the Cloudflared type.
3. Copy the tunnel's token into `TUNNEL_TOKEN` in `deploy/.env`.
4. Add a public hostname `nidus.<domain>` with the service `http://caddy:80`.
5. Start the stack with the tunnel:
   `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml --profile tunnel up -d`

## 3. The Google redirect addresses (Cory's Google account)

1. In the Google Cloud console, open APIs and Services, then Credentials.
2. Open the sign-in OAuth client. Under Authorized redirect URIs, add `https://nidus.<domain>/auth/v1/callback`, and save.
3. Open the calendar OAuth client. Under Authorized redirect URIs, add `https://nidus.<domain>/functions/v1/calendar-connect/callback`, and save.
4. If one client serves both, add both addresses to it.
5. Leave the hosted project's addresses in place. The way back in section 5 needs them.

## 4. The cutover, in one sitting

Run `pnpm deploy:prod` (section 6) first, so the production migrations are applied. The migration script refuses to run while any are waiting, and it refuses if the production database already has a household in it.

Anything written on the old address after the migration is not carried over. Do the steps below in one sitting.

1. Migrate the data: `powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1 -SourceUrl "<the hosted project's session pooler connection string>"`. In the Supabase dashboard, choose Connect, then copy the Session pooler string. The script never prints it.
2. Read the report. Each table's row count matches its hosted count, the two checksums match, and the Vault count matches the number of Calendar Accounts. Push subscriptions are left out on purpose and may differ. If the script exits with an error, stop. If only the Vault step fails, connect each calendar again in Settings instead: Google through its consent screen, an iPhone calendar by pasting its public link again.
3. Run the smoke check: `powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl https://nidus.<domain> -AnonKey <ANON_KEY>`. Every check must say PASS.
4. On one phone, open `https://nidus.<domain>` and sign in. Check that events show, that the calendars are connected in Settings, that a test notification arrives, and that the shopper runs.
5. In the Supabase dashboard, pause the hosted project. In Netlify, stop the site's builds. Do this before any phone moves, so no phone is notified twice.
6. Move the phones and the Walls. On each phone, open `https://nidus.<domain>`, install the app from there, sign in and turn notifications on again, because push subscriptions do not move. Pair each Wall again as in `docs/go-live.md`, step 11. Then remove the old Devices in Settings.

## 5. The way back, within 14 days

1. In the Supabase dashboard, restore the hosted project.
2. In Netlify, turn the site's builds back on.
3. Anything written on the PC after the cutover is not in the hosted project.
4. After 14 days, delete the hosted project and the Netlify site.

## 6. Deploying

1. Commit any changes under `src/`, `public/` and `supabase/`. The deploy stops while there are uncommitted changes in those folders.
2. Run `pnpm deploy:prod`. It builds the app, copies the site and the functions, restarts the functions and runs the smoke check. It exits with 0 only if every check passes.
3. If it lists migrations and asks `Push these to production? (y/n)`, answer `y` only for migrations you expect.
4. To deploy with uncommitted changes, run `pnpm deploy:prod -- -AllowDirty`. To skip the migration step, run `pnpm deploy:prod -- -SkipMigrations`. Use either on purpose.

## 7. Backups and the restore drill

1. Register the nightly backup, once: `powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1`. This makes the Windows task "Nidus backup", which runs `deploy/backup.ps1` every day at 03:30.
2. Back up now: `powershell -ExecutionPolicy Bypass -File deploy/backup.ps1`.
3. Backups are written to `E:\nidus-backups` as `nidus-yyyyMMdd-HHmm.dump`. The newest 14 are kept. Each run adds a line to `E:\nidus-backups\backup.log`.
4. Make the drill's settings file: copy `deploy/.env` to `deploy/.env.drill`, and in the copy set `APP_PORT=8188`, `GATEWAY_PORT=8200`, `DB_PORT=5542` and `POOLER_PORT=6653`. Keep every other value.
5. Start the drill stack: `docker compose -p nidus-drill --env-file deploy/.env.drill -f deploy/docker-compose.yml up -d --wait`
6. Push the migrations into it: `supabase db push --db-url postgresql://postgres:<POSTGRES_PASSWORD>@127.0.0.1:5542/postgres`
7. Restore the backup into it: `powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File E:\nidus-backups\<backup file> -Project nidus-drill -EnvFile deploy/.env.drill`. The restore prints each table's row count and how many calendar secrets decrypt. The counts should match the same tables in production (Studio, section 9), and every calendar secret should decrypt. If the count is short, the script says so: stored secrets open only with the `VAULT_ENC_KEY` they were saved under.
8. Tear the drill down: `docker compose -p nidus-drill --env-file deploy/.env.drill -f deploy/docker-compose.yml down -v`. The `-v` is for the drill only. Never run it against `nidus-prod`.
9. Keep `deploy/.env` in a password manager too. A backup's calendar secrets open only with the `VAULT_ENC_KEY` in that file.

Last restore drill: not yet run. Write its date here when it is.

## 8. The PC

1. Stop the PC from sleeping on mains power: `powercfg /change standby-timeout-ac 0`
2. Turn hibernate off in the Windows power settings.
3. Sign in automatically at startup: run Autologon from Microsoft's Sysinternals tools, and enter the account's user name and password.
4. In Docker Desktop, open Settings, then General, and turn on Start Docker Desktop when you sign in to your computer.
5. In Windows Update settings, set active hours to the hours the PC is in use, so Windows does not restart it for updates during them.

## 9. When it breaks

1. Docker hangs: its commands stop answering, or Docker Desktop stays stuck. In PowerShell, run `wsl --shutdown`. Start Docker Desktop from the Start menu and wait until it says it is running. The services start again by themselves.
2. Read a service's log: `docker compose -p nidus-prod --env-file deploy/.env -f deploy/docker-compose.yml logs functions`. Use `db`, `auth`, `caddy` or `cloudflared` in place of `functions` for the others.
3. Check the stack from the PC: `powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl http://127.0.0.1:8088 -AnonKey <ANON_KEY>`. If this passes and `https://nidus.<domain>` does not, the fault is in the tunnel: read the `cloudflared` log in step 2.
4. Open Studio at `http://127.0.0.1:8100` on the PC, and sign in with `DASHBOARD_USERNAME` and `DASHBOARD_PASSWORD` from `deploy/.env`. Studio is reachable from this PC only.

## 10. Rotating a secret

1. To change a value that a function reads (such as `CALENDAR_STATE_SECRET` or a Google or Anthropic key), change it in `deploy/.env`, then run `pnpm deploy:prod`. Never change `VAPID_KEYS`: a new pair ends every phone's notifications.
2. For `CALENDAR_SYNC_SECRET` or `PUSH_NOTIFY_SECRET`, also change its Vault copy. In Studio's SQL editor, find the id: `select id from vault.secrets where name = 'calendar_sync_secret';` (or `'push_notify_secret'`). Then run `select vault.update_secret('<id>', '<the new value>');`, using the value now in `deploy/.env`.
3. To change `JWT_SECRET`, expect everyone to be signed out. Make a new `JWT_SECRET`, `ANON_KEY` and `SERVICE_ROLE_KEY` with `sh deploy/utils/generate-keys.sh` in Git Bash, and copy only those three into `deploy/.env`. Keep every other value. Then run `pnpm deploy:prod`, which rebuilds the app with the new anon key.
4. Never change `VAULT_ENC_KEY` in place. The Vault secrets open only with the key they were saved under.
