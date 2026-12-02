---
status: accepted
date: 2026-11-19
---

# Self-hosted Supabase on the household's PC, behind a Cloudflare Tunnel, instead of hosted Supabase and Netlify

Nidus now runs the same Supabase parts on the household's PC: Postgres 17, Auth, Realtime, the Edge Functions and the scheduled jobs, from Supabase's self-hosting Docker Compose file, with Caddy serving the built app. A Cloudflare Tunnel carries one HTTPS address, `https://nidus.<domain>`, to that PC, so no port opens on the home router. Netlify and the hosted Supabase project are retired once the data has moved across. [ADR 0001](0001-supabase-over-custom-backend.md) stands except for where it runs: Supabase is still the server, and the custom backend it rejected is still rejected. We rejected the Supabase CLI's local stack as production, because the tests reset it and its keys are the published defaults.

## Consequences

- When the PC is off, Nidus is off. There is no second machine to take over.
- Backups, restores and updates are ours to run. The steps are in `docs/production.md`.
- The Supabase CLI stack is the test stack and never production. A test that resets it cannot reach the household's data.
- The new address costs each phone one install, one sign-in and one notification setup, and each Wall one pairing, once.
