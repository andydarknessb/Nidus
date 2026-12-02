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
