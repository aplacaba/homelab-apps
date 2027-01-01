# Famlist

Household library for movies, books, TV series, games, links, memes and places, with dated family
visits and CSV exports. Source in the private repo `aplacaba/famlist`. Raw manifests in
`clusters/pk3s/famlist/`, adapted from the app repo's `deploy/kubernetes/` (reference: its
`docs/deployment.md`).

**Household access** via [https://famlist.watchtoken.org](https://famlist.watchtoken.org) on the trusted LAN. See [Access](#access).

| What | Value |
|---|---|
| Image | `ghcr.io/aplacaba/famlist@sha256:4a90fa9bf89bef45598bdfac66ec26f48d70ab3cf9936184b53df769f6cd0f06` (1.7.0, commit `e0f63f5`, linux/amd64, private package). Set once, in `kustomization.yaml` under `images`, for both containers |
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
- HTTPS uses `FAMLIST_COOKIE_SECURE=true`. Profiles stay PIN-free until members opt in.
  `FAMLIST_UNLOCK_HOURS=12` gives each browser 12 hours from the last unlock.
- The app reads the recovery passphrase from `famlist-recovery`. Retrieve **Famlist household PIN recovery**
  from the operator wallet to clear a forgotten PIN via **Profiles → Unlock → Household recovery**.
  Keep this passphrase private. The operator fallback is
  `kubectl -n famlist exec deploy/famlist -- /usr/local/bin/famlist reset-pin --id <id>`.
  A reset ends that profile’s sessions on every device.
- Movie and TV lookups use the TMDB read token from the optional provider Secret. Manual entry and Open Library work without it.
- NetworkPolicy `deny-ingress` allows only Traefik pods in the traefik namespace on TCP 8080.
  As with all k3s pod policies, the local node can still reach the pod for probes.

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
- **Upgrade:** [back up](#make-a-backup) first, then change the digest in `kustomization.yaml` and the versions here and in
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
- The server offers TLS, but Famlist 1.7.0 doesn't ask for it. The login is still SCRAM; the data
  crosses the LAN unencrypted.

## Secrets

| SealedSecret (strict scope, namespace `famlist`) | Keys | Wallet entry (`service=famlist`) |
|---|---|---|
| `famlist-db-migration` | `FAMLIST_DB_USER`, `FAMLIST_DB_PASSWORD` | `account=famlist_migrator` |
| `famlist-db-runtime` | `FAMLIST_DB_USER`, `FAMLIST_DB_PASSWORD` | `account=famlist_runtime` |
| `famlist-provider` | `FAMLIST_TMDB_READ_ACCESS_TOKEN` | `account=tmdb-read-access-token` |
| `famlist-recovery` | `FAMLIST_RECOVERY_KEY` for browser PIN recovery | `account=recovery-key` |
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
wallet tmdb-read-access-token | jq -Rse 'select(length>0) |
  {apiVersion:"v1",kind:"Secret",metadata:{name:"famlist-provider",namespace:"famlist"},
   type:"Opaque",stringData:{FAMLIST_TMDB_READ_ACCESS_TOKEN:.}}' | seal famlist-provider
wallet recovery-key | jq -Rse 'select(length>=12 and length<=256) |
  {apiVersion:"v1",kind:"Secret",metadata:{name:"famlist-recovery",namespace:"famlist"},
   type:"Opaque",stringData:{FAMLIST_RECOVERY_KEY:.}}' | seal famlist-recovery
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
(it prompts for the value). Re-seal here and for [lx15-songbook](apps.md#lx15-songbook), which uses the same token. Merge, confirm a pull works, and only then revoke the old token.
Pull secrets are read at pull time, so this one needs no restart.

### Recover

- **Wallet lost, cluster alive:** the decrypted `Secret`s are in namespace `famlist`. Pipe them back into the wallet.
- **Wallet and `Secret`s both lost:** set new passwords as the `postgres` user on the PostgreSQL box
  with `\password <role>`, create a new GHCR token, store everything and re-seal. No data is lost.
- **Cluster rebuilt without the sealed-secrets key:** re-seal from the wallet.

## Backups

**Nightly backups are enabled.** See [Nightly job](#nightly-job) for scheduling, retention and monitoring.
The workstation is separate hardware from the Proxmox server that holds both k3s nodes.

| Set (`~/backups/famlist` on the workstation, 0700) | Contents | Restore drill |
|---|---|---|
| `20261224T143732Z` | the real database, migrations 0001–0009, still without any family data; no uploaded files | passed 2026-12-24 |
| `20261224T155255Z` | automated job, copied from k3s-media and restored in isolation | passed 2026-12-24, 4 seconds |

A set is three `0400` files: `famlist-db-<stamp>.dump`, `famlist-media-<stamp>.tar.gz` and
`famlist-backup-<stamp>.sha256`. Stamps are UTC. The files are not encrypted. Keep sets for at least 14
days, and delete one only after a newer set has verified.

The two scripts below use Famlist's own `backup.sh` and `restore.sh`, unmodified, from the deployed
version. Export it into an empty directory, save the scripts next to it and run them there with bash:

```bash
mkdir ~/famlist-v1.7.0 && git -C ~/projects/famlist archive v1.7.0 | tar -x -C ~/famlist-v1.7.0
cd ~/famlist-v1.7.0
```

### Make a backup

Run it before every upgrade, and regularly once the family uses the app. It only reads from the node and
the database, and it needs `pg_dump` 18 on the workstation.

```bash
set -euo pipefail
export LC_ALL=C; umask 077
node=admin@192.168.254.50 dest=~/backups/famlist
wallet() { secret-tool lookup service famlist account "$1"; }

# 1. the volume bound to the PVC right now; stop if anything looks different
k() { kubectl --context pk3s "$@"; }
pv=$(k -n famlist get pvc famlist-media -o jsonpath='{.spec.volumeName}')
[[ $(k get pv "$pv" -o jsonpath='{.status.phase} {.spec.claimRef.uid}') == \
   "Bound $(k -n famlist get pvc famlist-media -o jsonpath='{.metadata.uid}')" ]]
src=$(k get pv "$pv" -o jsonpath='{.spec.local.path}')
[[ $src == "/var/lib/rancher/k3s/storage/${pv}_famlist_famlist-media" ]]

# 2. copy the files here (read-only on the node), then let backup.sh dump, archive and verify
work=$(mktemp -d ~/.cache/famlist-backup.XXXXXX); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/media" "$dest"; chmod 700 "$dest"
ssh "$node" "sudo tar -C '$src' --exclude=./.tmp -cf - ." | tar -C "$work/media" -xpf -
stamp=$(date -u +%Y%m%dT%H%M%SZ)
FAMLIST_DB_HOST=192.168.254.104 FAMLIST_DB_USER=famlist_runtime PGSSLMODE=require \
FAMLIST_DB_PASSWORD=$(wallet famlist_runtime) FAMLIST_MEDIA_ROOT=$work/media \
FAMLIST_BACKUP_STAGING_DIR=$work/staging FAMLIST_BACKUP_REMOTE=$dest \
FAMLIST_BACKUP_STAMP=$stamp deploy/backup.sh

# 3. the archive must match what is on the node now; if not, a file was added or removed: run it again
live=$(ssh "$node" "sudo find '$src' -path '$src/.tmp' -prune -o -type f -printf './%P %s\n' && echo end" | sort)
saved=$({ tar -tvzf "$dest/famlist-media-$stamp.tar.gz" | awk '$1 ~ /^-/ {print $6, $3}'; echo end; } | sort)
[[ $live == "$saved" ]] && echo "backup $stamp complete" || { echo "NOT COMPLETE: files changed during the backup" >&2; exit 1; }
```

If it stops with `NOT COMPLETE`, someone added or removed a file while it ran. Run it again. The incomplete
set stays in the folder, so delete it by hand after the next one succeeds.

### Monthly restore drill

Restores a set into a throwaway PostgreSQL 18 with its own passwords, then starts the released image on it.
The app container can't reach the live database. Never point `restore.sh` or a drill app at
`192.168.254.104` or at the `famlist-media` volume, and never run `setup.sh` there for a drill
([why](#database-roles)).

It needs Docker and the released image on the workstation (`docker login ghcr.io` with the pull token, in a
temporary `DOCKER_CONFIG`). Run it as `bash drill.sh <stamp>`:

```bash
set -euo pipefail
umask 077
stamp=$1 source=${2:-$HOME/backups/famlist}
image=ghcr.io/aplacaba/famlist@sha256:4a90fa9bf89bef45598bdfac66ec26f48d70ab3cf9936184b53df769f6cd0f06
d=famlist-drill port=55432 work=$(mktemp -d ~/.cache/famlist-drill.XXXXXX)
admin_pw=$(openssl rand -hex 16) mig_pw=$(openssl rand -hex 16) run_pw=$(openssl rand -hex 16)
cleanup() {
  docker rm -fv $d-app $d-pg >/dev/null 2>&1 || true; docker network rm $d >/dev/null 2>&1 || true
  docker run --rm --user 0 --entrypoint rm -v "$work:/w" $image -rf /w/media || true; rm -rf "$work"
}
trap cleanup EXIT
t0=$(date +%s)

# an empty PostgreSQL 18 with throwaway passwords, and a network with no way out for the app
docker network create --internal $d >/dev/null
POSTGRES_PASSWORD=$admin_pw docker run -d --name $d-pg -e POSTGRES_PASSWORD \
  -p 127.0.0.1:$port:5432 postgres:18 >/dev/null
docker network connect --alias pg $d $d-pg
until PGPASSWORD=$admin_pw psql -h 127.0.0.1 -p $port -U postgres -c 'select 1' >/dev/null 2>&1; do sleep 1; done
PGHOST=127.0.0.1 PGPORT=$port PGUSER=postgres PGPASSWORD=$admin_pw FAMLIST_DB_NAME=famlist_restore \
  FAMLIST_MIGRATION_PASSWORD=$mig_pw FAMLIST_RUNTIME_PASSWORD=$run_pw deploy/postgres/setup.sh >/dev/null

FAMLIST_BACKUP_SOURCE=$source FAMLIST_BACKUP_STAMP=$stamp FAMLIST_MEDIA_ROOT=$work/media \
FAMLIST_DB_HOST=127.0.0.1 FAMLIST_DB_PORT=$port FAMLIST_DB_NAME=famlist_restore \
FAMLIST_DB_USER=famlist_migrator FAMLIST_DB_PASSWORD=$mig_pw deploy/restore.sh

# the app on the restored copy: migrate as the owner, then serve as famlist_runtime, uid 10001
docker run --rm --user 0 --entrypoint chown -v "$work/media:/m" $image -R 10001:10001 /m
app=(--network $d -e FAMLIST_DB_HOST=pg -e FAMLIST_DB_NAME=famlist_restore -e TZ=Asia/Manila
     -e FAMLIST_COOKIE_SECURE=false -e FAMLIST_DB_PASSWORD)
FAMLIST_DB_PASSWORD=$mig_pw docker run --rm "${app[@]}" -e FAMLIST_DB_USER=famlist_migrator $image migrate
FAMLIST_DB_PASSWORD=$run_pw docker run -d --name $d-app "${app[@]}" -e FAMLIST_DB_USER=famlist_runtime \
  -v "$work/media:/data/media" $image >/dev/null
url=http://$(docker inspect -f "{{(index .NetworkSettings.Networks \"$d\").IPAddress}}" $d-app):8080
for i in {1..30}; do curl -fs $url/readyz >/dev/null && break; sleep 1; done
for p in healthz readyz ''; do printf 'GET /%s -> %s\n' "$p" "$(curl -sL -o /dev/null -w '%{http_code}' $url/$p)"; done
echo "drill took $(( $(date +%s) - t0 )) s"
read -rp "Open $url on this workstation, check the feed and a picture, then press Enter to clean up. " _
```

1. Run it on the newest set. `restore.sh` checks the checksums, prints the counts and each activity's
   participants, and opens every picture and thumbnail.
2. Compare the counts and a few participants with the live app.
3. Expect `Database is up to date.` and `200` three times, then open the feed and a picture.
4. Record the stamp and the date in the table above. The next drill is due 2027-01-24.

**2026-12-24 results.** The real set restored in 4 seconds. Migrations, row counts of all 12 tables, columns,
constraints, indexes, owners and grants were identical to production, and `famlist_runtime` was refused
`CREATE`, `TRUNCATE`, `DROP` and temp tables. Because production has no data yet, a separate synthetic
set went through the same two scripts: two profiles, a viewing with both as participants, and an uploaded
picture. The feed showed both names, and the picture came back byte for byte. Famlist's own image test
(128 checks) also passed against the released image. **Repeat the drill once real data exists.**

### Recover for real

Not rehearsed on the live systems. Stop the app from Git (`replicas: 0`) and back up what is left first.
`restore.sh` only accepts an empty database and an empty media directory, so restore into a new database
owned by `famlist_migrator` and a new volume, check them, then point the app at both in one commit. Keep the
old ones until the family has checked the result. If `setup.sh` creates the new database, give it the
current passwords from the wallet.

### Nightly job

Enabled 2026-12-24. These systemd jobs are managed on the hosts outside Flux.

- On `k3s-master`, `famlist-backup.timer` runs at 02:17 Asia/Manila with catch-up and
  a 30-minute retry on failure. Run `sudo systemctl start famlist-backup.service` for an extra set.
  Check `sudo journalctl -u famlist-backup.service` for the stamp and the SHA-256 of the manifest.
- Root runs `/etc/famlist-backup/send` using the v1.0.0 backup script, PGDG client 18,
  the runtime Secret read at run time, and TLS to PostgreSQL. It checks the pinned PVC, volume
  path, filesystem and free space. After replacing a volume, review the pins before restarting.
- The dedicated writer key is restricted to the master and a forced command on `k3s-media`.
  `/usr/local/sbin/famlist-receive` checks the destination filesystem UUID and space,
  verifies the streamed files against the sender digest, then publishes them under
  `/home/backups/famlist/sets` as the unprivileged `famlist-backup` user.
  This is a different SSD on the same Proxmox machine.
- The workstation user timer `famlist-backup.timer` pulls missing verified sets via read-only
  rrsync at login and hourly at minute 32. Its files are under `~/.local/lib/famlist-backup`.
  Check `journalctl --user -u famlist-backup.service` and `~/backups/famlist` before a drill.
  A failed or stale pull requests a desktop notification. Keep the workstation signed in
  and connected regularly. Only this copy survives losing the entire Proxmox machine.
- Both destinations keep automated sets for at least 14 days. Cleanup only considers marked
  sets after verification of a newer set. Manual backups stay untouched. Copies are unencrypted.
- The master writes `/var/lib/node_exporter/textfile_collector/famlist.prom`. Prometheus rules
  cover failed jobs, no success for 27 hours, missing metrics and less than 20 GiB free on
  the destination. These metrics track the server copy only. Verify the workstation separately.
- For recovery use the workstation drill above. If necessary, copy the three matching files
  from the media node, verify the manifest against the master journal and repeat the drill.
  Never restore directly over a running instance.

## Access

The private HTTPS route uses `famlist.watchtoken.org` on Traefik entry point `websecure`,
the default wildcard certificate and the same `household` allowlist as the HTTP route.
Use a LAN DNS rewrite to `192.168.254.50` only. Do not add a tunnel or public DNS record.
Test the origin with
`curl --resolve famlist.watchtoken.org:443:192.168.254.50 https://famlist.watchtoken.org/readyz`.

AdGuard Home at `192.168.254.120` rewrites `famlist.watchtoken.org` to `192.168.254.50`.
Household phones need this resolver on Wi-Fi. A public DNS server will not resolve the name.
Workstations using a fallback DNS server can map just this host to the same IP in `/etc/hosts`.
Use the HTTPS address to install Famlist on a phone. The new hostname has separate cookies,
so select a profile again on first use.

Traefik allows the household subnet `192.168.254.0/24` on both entry points. Keep guests isolated.
HTTP GET and HEAD requests to the new hostname and `famlist.local` redirect to HTTPS with their
path and query. HTTP forms do not reach the app. Keep the LAN wildcard and the master's Avahi
advertisement for old `famlist.local` bookmarks. On the master, Avahi uses host-name=famlist,
allow-interfaces=eth0, use-ipv4=yes, use-ipv6=no and publish-aaaa-on-ipv4=no with reflection off.

Check `curl -fsS https://famlist.watchtoken.org/readyz` on the LAN. A request via Traefik from an
ordinary pod must still receive 403. Direct access from another namespace must fail.

The shared Traefik LoadBalancer uses externalTrafficPolicy Local to preserve client addresses.
Use the master for external traffic. NodePorts on nodes without a Traefik endpoint no longer
forward external requests. Recheck client addresses and LAN access after topology changes.
To close access revert the routing commit in Git, keeping the Famlist volume and app in place.
