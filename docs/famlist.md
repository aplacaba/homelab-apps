# Famlist

Household list app, source in the private repo `aplacaba/famlist`.

**Not deployed yet.** The database, the credentials and the sealed secrets exist (2026-12-24).
`clusters/pk3s/famlist/` is deliberately missing from the root `clusters/pk3s/kustomization.yaml`,
so Flux ignores it. No migration has run and the database is empty.

| What | Value |
|---|---|
| Image | `ghcr.io/aplacaba/famlist@sha256:5fe20864f4752e2265678a8a5e05ef8655d3904e7dfea694d8f07fa8a6872241` (1.0.0, commit `15c61c6`, linux/amd64, private package) |
| Database | `famlist` on the central PostgreSQL, `192.168.254.104:5432` ([postgres.md](postgres.md)) |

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
- `famlist` is **not in the nightly backup yet**. Add it to `pg-backup.sh` once the migrations have
  created tables, because the script needs table names to count.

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

- **Wallet lost, cluster alive:** the decrypted `Secret`s are in namespace `famlist` once the app is
  deployed. Pipe them back into the wallet.
- **Wallet and `Secret`s both lost:** set new passwords as the `postgres` user on the PostgreSQL box
  with `\password <role>`, create a new GHCR token, store everything and re-seal. No data is lost.
- **Cluster rebuilt without the sealed-secrets key:** re-seal from the wallet.

## Before it can be deployed

- Add the workload manifests here and `famlist` to the root kustomization. Pin the image by the digest
  above for both the `migrate` initContainer and the app.
- Use a Traefik `IngressRoute`. The upstream example uses a plain `Ingress`, which this repo doesn't.
- Set `FAMLIST_DB_HOST=192.168.254.104`, and reference `ghcr-pull` in `imagePullSecrets`.
- Env vars are read only at start, so put the annotation on the **pod template** and bump it in the
  same commit as any re-seal of a database secret:

  ```yaml
  spec:
    template:
      metadata:
        annotations:
          secrets-revision: "1"
  ```

Not checked yet, because each needs something running in the cluster: the controller creating the
three `Secret`s, a node pulling the image with `ghcr-pull`, database logins from a pod, and the real
migrations.
