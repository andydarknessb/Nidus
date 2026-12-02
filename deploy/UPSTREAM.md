# Vendored Supabase self-hosting stack

This folder is a copy of the `docker/` folder of github.com/supabase/supabase,
branch `master`, at one commit. It runs Nidus's production stack on the PC.

- Upstream commit: `4da4e91a9b84d972d7cb2189859172cf720ae8a3`
- Upstream commit date: 2026-12-02 (`chore(www): make the launch week 16 rewrite readable (#54476)`)
- Copied on: 2026-12-02, by the Task 1 build of spec 0021

## Files kept

Only the files `docker-compose.yml` mounts, plus the key generator the runbook uses:

- `docker-compose.yml`
- `volumes/api/envoy/` (`cds.yaml`, `docker-entrypoint.sh`, `envoy.yaml`, `lds.template.yaml`)
- `volumes/db/` (`_supabase.sql`, `jwt.sql`, `logs.sql`, `pooler.sql`, `realtime.sql`, `roles.sql`, `webhooks.sql`)
- `volumes/functions/main/` (the router and its `events` worker)
- `volumes/functions/deno.jsonc` (ignored by git; `deploy/import-map.mjs` rewrites it)
- `volumes/realtime/docker-entrypoint.sh`
- `volumes/pooler/pooler.exs`
- `utils/generate-keys.sh`

Left out on purpose: Kong and the other gateway overlays, the analytics and logs
services, the `hello` sample function, `volumes/api/kong.yml`, `volumes/db/init/`,
the Storage and image proxy services and their folders, and the upstream
`.env.example`.

## Edits

Every change to the vendored files is listed below, in order.

1. `docker-compose.yml`: the project is `name: nidus-prod`. Every `container_name` is removed. Nothing depends on one: Envoy sets the realtime tenant with a literal Host rewrite (`host_rewrite_literal` in `lds.template.yaml`).
2. `docker-compose.yml`, `api-gw` (Envoy): published on `127.0.0.1:${GATEWAY_PORT}:8000`. Was `${API_GW_HTTP_PORT:-${KONG_HTTP_PORT:-8000}}:8000/tcp`.
3. `docker-compose.yml`, `db`: data on the named volume `db-data` (was the bind `./volumes/db/data`). Published on `127.0.0.1:${DB_PORT}:${POSTGRES_PORT}` for `supabase db push`. Was not published.
4. `docker-compose.yml`, `supavisor`: published `127.0.0.1:${POOLER_PORT}:6543` (transaction mode) only. Upstream also published `${POSTGRES_PORT}:5432` (session mode). Dropped: the plan gives the pooler one port, and direct Postgres is on `DB_PORT`.
5. `docker-compose.yml`, `auth`: the four `GOTRUE_EXTERNAL_GOOGLE_*` lines are uncommented.
6. `docker-compose.yml`, `auth`: the six `GOTRUE_SMTP_*` values are optional (`:-`, port `:-2500`). Nidus sends no mail; the port must be a number, or GoTrue will not start.
7. `docker-compose.yml`, `studio`: `OPENAI_API_KEY`, `SUPABASE_PUBLISHABLE_KEY` and `SUPABASE_SECRET_KEY` are optional (`:-`).
8. `docker-compose.yml`: the `storage` and `imgproxy` services and the `./volumes/storage` mount are removed. `rg "\.storage\b" src supabase/functions` found no use.
9. `volumes/api/envoy/cds.yaml` and `lds.template.yaml`: the `storage` cluster and the `/storage/v1/` route are removed with the service. The Lua CSP filter still names `/storage/v1/`; no route serves it, so it is harmless.
10. `docker-compose.yml`, `functions`: `environment` gains `APP_URL`, `CALENDAR_CONNECT_URL` and the eight function variables from `.env.example`. `ANTHROPIC_API_KEY` is optional (`:-`). `FUNCTIONS_VERIFY_JWT` stays `false`.
11. `docker-compose.yml`: `caddy` (`caddy:2`, `./Caddyfile` and `./volumes/site` read-only, `127.0.0.1:${APP_PORT}:80`) and `cloudflared` (`cloudflare/cloudflared:2026.11.2`, `tunnel run`, profile `tunnel`, `TUNNEL_TOKEN` optional) are added. The top-level volume `db-data` is added.
12. `docker-compose.yml`: the Google redirect line (`${API_EXTERNAL_URL}/callback`) is unchanged. It resolves to `${PUBLIC_URL}/auth/v1/callback` because `API_EXTERNAL_URL` in `.env.example` ends in `/auth/v1`, as upstream's own comment says it must.
13. `docker-compose.yml`, `auth`: `GOTRUE_SECURITY_REFRESH_TOKEN_ROTATION_ENABLED: "true"` and `GOTRUE_SECURITY_REFRESH_TOKEN_REUSE_INTERVAL: 10` are added, the values of `supabase/config.toml` [auth]. An old refresh token may be reused for 10 seconds, so two near-simultaneous refreshes from one Device do not revoke its session. Read in supabase/auth v2.199.0: `internal/conf/configuration.go`, `SecurityConfiguration` (nested without a tag, so the prefix is SECURITY).
14. `docker-compose.yml`, `auth`: `GOTRUE_RATE_LIMIT_HEADER: Cf-Connecting-Ip` is added. Read in supabase/auth v2.199.0: `RateLimitHeader` (`internal/conf/configuration.go`, split_words), applied by `performRateLimitingWithHeader` in `internal/api/middleware.go`. With no header, or an empty one, GoTrue applies no per-address limit and logs a warning.
15. `docker-compose.yml`, `realtime`: `DB_ENC_KEY` is `${REALTIME_DB_ENC_KEY}` with no default (the weak default `supabaserealtime` is removed). The key is required in deploy/.env, 16 characters.
16. `docker-compose.yml`: a new service `vault-key` (the same image as db, `restart: "no"`, root, mounts `db-config` at `/etc/postgresql-custom`, no ports). It writes pgsodium_root.key from VAULT_ROOT_KEY, as the image's own `pgsodium_getkey.sh` would have: 64 hex characters, no trailing newline, owner postgres:postgres, mode 0640. It writes only when the file is absent (noclobber) and never overwrites one. `db` depends on it with `service_completed_successfully`. The image's config files still come into the new volume, because the one-shot mounts the empty volume at the same path with the same image.
17. `docker-compose.yml`, `caddy` (our service, not upstream): pinned to `caddy:2.11.9`, the highest exact 2.x tag on Docker Hub at the time (was `caddy:2`).
18. `docker-compose.yml`, `vault-key` (our service): when `pgsodium_root.key` exists and does not match VAULT_ROOT_KEY, it now exits 1 with a plain message instead of warning and continuing. `db` depends on it, so `up` refuses to start the database on a mismatched env file. A matching file exits 0; a missing one is written, as before.
19. `volumes/functions/main/index.ts` (the runner's router, upstream's `main`): a function name is accepted only when it matches `^[a-z0-9][a-z0-9-]*$` and is not `main`. Any other name is answered 404 before a worker is created, so `_shared`, `.hidden`, `MAIN` in any case, and `main` never boot a worker. Before, `/functions/v1/_shared/x` booted a worker for the shared folder and answered 503, and the case of `main` was not checked. Nothing under `supabase/functions/` changes.
