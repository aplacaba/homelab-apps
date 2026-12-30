# Windshift (work management / Jira alternative)

Deployed 2026-09-24, replacing Papra (backup of the Papra PVC in
`~/backups/papra-2026-09-24/` on the admin workstation). Single Go container —
`ghcr.io/windshiftapp/windshift:v0.9.6`, scratch image, UID 65534, port 8080 —
with the database on the central PostgreSQL box (`192.168.254.104`, db + role
`windshift`) and attachments/plugins on a 5Gi `local-path` PVC. Raw manifests
in `clusters/pk3s/windshift/`.

### Access

| Path | Address | How |
|---|---|---|
| **Public** | `https://windshift.watchtoken.org` | Cloudflare tunnel → Traefik websecure (wildcard cert). **The only route** — no `windshift.local` (Windshift rejects plain-HTTP non-localhost origins; see [networking.md](networking.md#limits-and-rules)) |

Auth: the admin account was claimed on 2026-09-24 (one-shot first-run setup;
further users are created admin-side). During the claim, `/api/setup` was
temporarily blocked at Traefik (ipAllowList `127.0.0.1/32` → 403) and the
account was created over a port-forward; that block has been removed. Passkeys bind to `WEBAUTHN_RP_ID=windshift.watchtoken.org`
(set explicitly — the container hostname is the container ID).

If the database is ever rebuilt from scratch, re-add the block before the
public URL finds the fresh instance, then claim it with:

```bash
kubectl port-forward -n windshift deploy/windshift 8080:8080
# open http://localhost:8080, create the admin account, then remove the block
```

### MCP access

The deployment sets `MCP_ENABLED=true`. Connect a Streamable HTTP client to
`https://windshift.watchtoken.org/mcp` over the existing HTTPS route.
Use OAuth or a bearer token with `mcp:access` and the scopes for the tools
you need. Keep tokens in the client's secret store or environment.

Verify that an unauthenticated POST returns 401. With authentication,
run `initialize`, `tools/list` and a read-only call such as `list_workspaces`.
Removing the environment flag and letting Flux restart Windshift disables MCP.

### Database

- `DB_TYPE=postgres` → `POSTGRES_HOST=192.168.254.104`, `POSTGRES_USER`/
  `POSTGRES_DB=windshift`, `POSTGRES_SSLMODE=disable`, password in the
  `windshift-secret` SealedSecret (keys `POSTGRES_PASSWORD`, `SSO_SECRET`;
  plaintext source of truth `~/.secrets/windshift.env`, mode 600).
- `windshift` is in the nightly `pg-backup.sh` run (02:30, 14-day retention);
  restore per the monthly restore-test procedure in [postgres.md](postgres.md).

### Attachments

- `ATTACHMENT_PATH=/data/attachments` on the `windshift-data` PVC (5Gi,
  reclaim `Delete`). Quiesced backup: commit `replicas: 0` → wait for pod
  termination → copy `/data` out with a read-only helper pod → `replicas: 1`.
- The `prepare-data` initContainer (`mkdir -p /data/attachments`) exists
  because Windshift only stats `ATTACHMENT_PATH` and never creates it — the
  PVC has no subdirs until the app makes them, and without it every request
  logs `attachment storage path stat failed` and uploads fail.
- Public-tunnel uploads are capped at ~100 MB ([networking.md](networking.md#limits-and-rules)).

### Gotchas

- **Upgraded 0.8.9 → 0.9.3 on 2026-11-07** (skipping 0.9.0–0.9.2; migrations
  run automatically in sequence). 0.9.x requires **PostgreSQL ≥ 15** (central
  box is 18.3) and refuses to start on older servers. Pre-upgrade custom-format
  dump kept on the admin workstation at
  `~/backups/windshift/pre-0.9.3-2026-11-07.dump` (plus the nightly
  `pg-backup.sh` run). The 0.9.2 upgrade also builds a GIN `tsvector` index on
  `items` with `CREATE INDEX CONCURRENTLY`, so the first start after the bump is
  slower on a large database.
- **0.9.3 makes plugins default-deny:** a plugin manifest must now declare host
  functions (`process.exec`, `network.egress`, …) and plugin routes require a
  session unless they opt into `auth: none` plus `PLUGIN_PUBLIC_ROUTES=true`.
  No plugins are installed here, so nothing to change on an upgrade.
- **Do not pin 0.8.8:** its frontend misses the v2 API migration for workflows,
  so status/workflow changes silently don't apply and new statuses don't show
  (upstream issue #268). Fixed in 0.8.9. (The windshift.app download page
  lagged behind GitHub releases and still called 0.8.8 "current".)
- **Scratch image needs the tmpfs:** `/tmp` is a 64Mi memory `emptyDir`;
  large multipart uploads spill there and the coding-agent runner executes a
  git askpass helper from it (`exec` is required — k8s memory emptyDir is
  exec by default, unlike Docker). Startup fails without it.
- **Setup block (removed):** the temporary `windshift-block-setup` route is
  gone and the public setup wizard now completes/opens normally. Re-add it
  (ipAllowList `127.0.0.1/32`) only for a from-scratch rebuild, since setup
  mode disables authentication until the first admin exists.
- **Memory:** `WINDSHIFT_MEMORY_LIMIT_MB` defaults to 2048 (min 512); the
  container limit must be ≥ the budget (2Gi set). Process budget is a soft
  target, not a hard RSS ceiling.
