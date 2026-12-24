# Famlist

Household library for movies, books, TV series, links and memes. Source in the private repo
`aplacaba/famlist`. Raw manifests in `clusters/pk3s/famlist/`, adapted from the app repo's
`deploy/kubernetes/` (reference: its `docs/deployment.md`).

**Deployed without a route (2026-12-24).** Nothing on the LAN or the internet can reach it until the
network isolation check is accepted. See [Add the route](#add-the-route).

| What | Value |
|---|---|
| Image | `ghcr.io/aplacaba/famlist@sha256:5fe20864f4752e2265678a8a5e05ef8655d3904e7dfea694d8f07fa8a6872241` (1.0.0, commit `15c61c6`, linux/amd64, private package). Set once, in `kustomization.yaml` under `images`, for both containers |
| Database | `famlist` on the central PostgreSQL, `192.168.254.104:5432` ([postgres.md](postgres.md)) |
| Files | PVC `famlist-media`, 5Gi `local-path` on `k3s-master`, mounted at `/data/media`. Uploads, covers and thumbnails |
| Service | `famlist`, port 80 → 8080, cluster-internal |
| Health | `/healthz` only says the process is up. `/readyz` also needs PostgreSQL and every migration |

## How it runs

- One replica with `Recreate`. Each start runs `famlist migrate` in an initContainer as
  `famlist_migrator`, then the app as `famlist_runtime`. If a migration fails it is rolled back, and
  the app doesn't start.
- Non-root uid/gid 10001, read-only root filesystem, no capabilities, no Kubernetes API token. Only
  `/tmp` and `/data/media` are writable.
- The config is a `configMapGenerator` in `kustomization.yaml`, so changing a value restarts the pod.
- `FAMLIST_COOKIE_SECURE=false` because the planned address, `http://famlist.local`, is plain HTTP.
  Set it to `true` if the app ever moves to HTTPS.
- There is no TMDB token, so TMDB lookups say they need one. Manual entry and Open Library work.
- NetworkPolicy `deny-ingress` blocks all inbound traffic to the namespace. k3s always lets a pod's
  own node through, so probes work, but so does anything else running directly on `k3s-master`.
  Outbound traffic isn't restricted.
  Checked 2026-12-24: the Traefik pod, another app's pod and `k3s-media` could all reach cl2actual but
  not Famlist, by pod IP or by Service.

## Operate

```bash
kubectl -n famlist get pods,pvc -o wide
kubectl -n famlist logs deploy/famlist -c migrate        # "Applied …" or "Database is up to date."
kubectl -n famlist port-forward svc/famlist 8080:80      # works despite the policy; browse localhost:8080
curl -s localhost:8080/readyz
```

- **Restart from Git:** bump `secrets-revision` on the pod template. Expect a short outage, and
  `Database is up to date.` in the `migrate` log.
- **Stop it:** commit `replicas: 0`. **Never remove `famlist` from the root kustomization to stop
  it.** That deletes the namespace, the volume and every uploaded file.
- **Upgrade:** back up first, then change the digest in `kustomization.yaml` and the versions here and in
  [inventory.md](inventory.md).
- **Roll back:** put the previous digest back. That doesn't undo migrations. If the old version can't
  use the newer schema, stop the app and restore the database and files from the backup.

## Database roles

Created with the unmodified `deploy/postgres/setup.sh` from Famlist v1.0.0.

| Role | Rights | Used by |
|---|---|---|
| `famlist_migrator` | owns the database and the `public` schema | `migrate` initContainer, restores |
| `famlist_runtime` | `CONNECT`, schema `USAGE`, `SELECT/INSERT/UPDATE/DELETE` on tables, `USAGE/SELECT` on sequences. No DDL, `TRUNCATE` or temp tables | the app, `pg_dump` backups |

Default privileges give the runtime role its rights on everything the migrator creates later.
Neither role has cluster-wide attributes, and `PUBLIC` can't connect to `famlist`.

- **Don't rerun `setup.sh` casually.** It resets both role passwords, which belong to the whole
  server, even when it is pointed at another database such as `famlist_restore`. Pass it the current
  passwords from the wallet if you need it.
- The server offers TLS, but Famlist 1.0.0 doesn't ask for it. The login is still SCRAM; the data
  crosses the LAN unencrypted.

## Secrets

| SealedSecret (strict scope, namespace `famlist`) | Keys | Wallet entry (`service=famlist`) |
|---|---|---|
| `famlist-db-migration` | `FAMLIST_DB_USER`, `FAMLIST_DB_PASSWORD` | `account=famlist_migrator` |
| `famlist-db-runtime` | `FAMLIST_DB_USER`, `FAMLIST_DB_PASSWORD` | `account=famlist_runtime` |
| `ghcr-pull` | `.dockerconfigjson` for `ghcr.io` | `account=ghcr-pull` |

The plaintext source of truth is the desktop wallet on the operator workstation, read with
`secret-tool lookup service famlist account <account>`. That command prints the secret, so pipe it
and never run it bare.

The GHCR token is a classic token with only `read:packages`. It **expires 2027-03-24**. After that,
nodes that don't have the image cached can't pull it. The scope can't be narrowed to one package, so
it reads every package the account can.

### Re-seal

Run from the repo root in bash. It reads the wallet and writes only encrypted files.

```bash
set -o pipefail
wallet() { secret-tool lookup service famlist account "$1"; }
seal() { kubeseal --context pk3s --controller-name sealed-secrets --controller-namespace sealed-secrets \
  --scope strict --format yaml > "clusters/pk3s/famlist/sealedsecret-$1.yaml"; }
seal_db() { wallet "$2" | jq -Rse --arg n "$1" --arg u "$2" 'select(length>0) |
  {apiVersion:"v1",kind:"Secret",metadata:{name:$n,namespace:"famlist"},type:"Opaque",
   stringData:{FAMLIST_DB_USER:$u,FAMLIST_DB_PASSWORD:.}}' | seal "$1"; }

seal_db famlist-db-migration famlist_migrator
seal_db famlist-db-runtime famlist_runtime
wallet ghcr-pull | jq -Rse 'select(length>0) |
  {apiVersion:"v1",kind:"Secret",metadata:{name:"ghcr-pull",namespace:"famlist"},
   type:"kubernetes.io/dockerconfigjson",stringData:{".dockerconfigjson":
   ({auths:{"ghcr.io":{username:"aplacaba",password:.,auth:("aplacaba:"+.|@base64)}}}|tojson)}}' | seal ghcr-pull

# asks the controller whether it can decrypt each file; creates nothing
for f in clusters/pk3s/famlist/sealedsecret-*.yaml; do
  kubeseal --context pk3s --controller-name sealed-secrets --controller-namespace sealed-secrets \
    --validate < "$f" && echo "ok $f"
done
```

### Rotate a database password

Changes one role and leaves the other alone. The role changes its own password, and `\password`
hashes it on the client, so the plaintext never reaches the server or its log. `setsid` makes psql
read the new password from the pipe instead of the terminal.

```bash
role=famlist_runtime     # or famlist_migrator
wallet() { secret-tool lookup service famlist account "$1"; }
openssl rand -hex 32 | tr -d '\n' \
  | secret-tool store --label="Famlist PostgreSQL $role (next)" service famlist account "$role-next"
{ wallet "$role-next"; echo; wallet "$role-next"; echo; } \
  | PGPASSWORD=$(wallet "$role") setsid -w psql -X \
      "host=192.168.254.104 dbname=famlist user=$role sslmode=require" -c '\password'
PGPASSWORD=$(wallet "$role-next") psql -XAt \
  "host=192.168.254.104 dbname=famlist user=$role sslmode=require" -c 'select current_user'
# only if that printed the role name:
wallet "$role-next" | secret-tool store --label="Famlist PostgreSQL $role" service famlist account "$role"
secret-tool clear service famlist account "$role-next"
```

Then re-seal, bump `secrets-revision` and push straight away. Until the new pod starts, the old one
can't open new database connections.

### Rotate the GHCR token

Create a classic token with only `read:packages`, then store it with
`secret-tool store --label='Famlist GHCR pull token (read:packages)' service famlist account ghcr-pull`
(it prompts for the value). Re-seal, merge, confirm a pull works, and only then revoke the old token.
Pull secrets are read at pull time, so this one needs no restart.

### Recover

- **Wallet lost, cluster alive:** the decrypted `Secret`s are in namespace `famlist`. Pipe them back into the wallet.
- **Wallet and `Secret`s both lost:** set new passwords as the `postgres` user on the PostgreSQL box
  with `\password <role>`, create a new GHCR token, store everything and re-seal. No data is lost.
- **Cluster rebuilt without the sealed-secrets key:** re-seal from the wallet.

## Add the route

Not before the network isolation check is accepted. In one commit:

1. Add an `IngressRoute` for ``Host(`famlist.local`)`` on `web` ([patterns.md](patterns.md#ingress)),
   pointing at Service `famlist` port 80. The upstream example uses a plain `Ingress`, which this repo
   doesn't.
2. Let Traefik in by adding a rule to `networkpolicy.yaml`. It names the pod's port, not the Service's:

   ```yaml
   ingress:
     - from:
         - namespaceSelector:
             matchLabels: {kubernetes.io/metadata.name: traefik}
           podSelector:
             matchLabels: {app.kubernetes.io/name: traefik}
       ports:
         - port: 8080
   ```

The app has profiles but no passwords, so anyone who can open the page can use it. Don't add a tunnel
hostname or public DNS record.

## Not done yet

- **No backups.** Neither the database nor `famlist-media` is backed up. The migrations have to create
  the tables before `famlist` can go into `pg-backup.sh`, because the script needs table names to count.
- **No route** (above).
