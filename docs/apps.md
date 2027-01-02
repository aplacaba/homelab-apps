# Small apps

Apps that need only a few notes. Bigger apps have their own doc (see the
[guide](AGENT_INSTRUCTIONS.md#where-to-look-next)). Versions are in [inventory.md](inventory.md).

## actual-budget

The offline PVC backup before 27.1.0 is `~/backups/routine-2027-01-02/actual-budget-data.tgz` on the operator workstation.

Actual Budget, a personal finance app. Raw manifests, LAN `budget.local`, public
`budget.watchtoken.org`. The SQLite DB and user files are on one 2Gi `local-path` PVC
(`actual-budget-data`, mounted at `/data`) with reclaim `Delete`, so removing the app from the root
kustomization deletes the budget. Actual's own **Settings → Export data** is the way to get a copy
off the cluster. Run it before any destructive change.

When bumping Actual, bump `jhonderson/actual-http-api` in `cl2actual/` to the same version in the
same commit ([cl2actual.md](cl2actual.md)).

## cv-datastar

The CV site, from the chart built in `~/Projects/cv-datastar` and pushed to the Forgejo OCI
registry ([patterns.md](patterns.md#charts-from-the-forgejo-oci-registry)).

- `alacaba.org` serves the landing page at `/` and the CV at `/cv/`. `cv.alacaba.org` and
  `cv.watchtoken.org` return a 301 to `alacaba.org/cv`. LAN `cv.local`.
- The `alacaba.org` routes pin `tls.secretName: cv-alacaba-org-tls` (Certificate `cv-alacaba-org` in
  this namespace). The `cv-datastar-apex` IngressRoute also serves public HTTP, because the tunnel
  origin skips TLS verification, so the cert only has to be valid for browsers.
- The CI runner builds the image. Its workflow does a `docker login` inside a `run:` step
  ([forgejo.md](forgejo.md#ci-runner)).
- Release and monitoring commands: [cv-datastar-commands.md](cv-datastar-commands.md).

## floci

The FLOCI tool, raw manifests, image `floci/floci` pinned to an exact tag (it was `:latest` until
2026-11-26), with a 5Gi PVC. LAN `floci.local`.

## lx15-songbook

Karaoke songbook and live party queue for the Platinum LX15. Source and image builds are in the
private repo `aplacaba/lx15-songbook`. Raw manifests, public `songbook.watchtoken.org`, LAN
`songbook.local`. Guests use `/`, the person with the remote uses `/operator`, `/qr` prints the
guest card, and `/admin` manages songs, volume imports and backups.

- **Access:** anyone can read the catalog and queue. Requests, completions and favorites need the
  party PIN. `/admin` needs a separate admin PIN, so guests with the party PIN can't edit songs or
  download the database. They are sealed as `party-pin` and `admin-pin` in `lx15-songbook`. The
  plaintext is in the desktop wallet: `secret-tool lookup service lx15-songbook account <key>`. To
  change one, store a new value, re-seal that key with `--merge-into`, and bump `secrets-revision`.
- **Image:** `ghcr.io/aplacaba/lx15-songbook:<X.Y.Z>`, published by a `vX.Y.Z` tag in the app repo.
  To upgrade, change the tag here and in [inventory.md](inventory.md).
- **`ghcr-pull`** holds the same `read:packages` token as Famlist (wallet entry `service=famlist
  account=ghcr-pull`, expires 2027-03-24). When you
  [rotate it](famlist.md#rotate-the-ghcr-token), re-seal it for this namespace too.
- **Data:** SQLite on a 1Gi PVC (`lx15-songbook-data`, reclaim `Delete`). An empty volume is seeded
  from the image, but favorites, custom songs and the queue exist only on the volume.
- **Backups are manual.** Download them from `/admin`. To restore custom songs and favorites, import
  the CSV there. To restore the full database, set `replicas: 0` in Git, replace `songbook.db` in the
  PV's directory on its node with the backup, owned by 10001:10001, delete `songbook.db-wal` and
  `songbook.db-shm`, then set `replicas: 1`.
- **One replica with `Recreate`.** Live updates are published from memory, so a second pod would
  miss them. Phones reconnect by themselves after a restart.

## watcharr

Since 4.5, API clients should use `/watched?tag=<id>` in place of `/tag/:id/watched`.

A media watch list and tracker. Raw manifests, SQLite on a 5Gi PVC (`watcharr-data`). LAN
`watcharr.local`.

## pve (Proxmox VE UI proxy)

A Traefik route from `https://pve.local` to Proxmox at `192.168.254.165:8006`. Raw manifests, no
workload.

- **Connection to Proxmox:** Traefik checks Proxmox's certificate against the Proxmox cluster CA,
  stored in the `pve/sealedsecret-pve-ca.yaml` SealedSecret. It sets `serverName: homelab.pve`,
  because the node certificate's SAN doesn't include the IP. If the Proxmox CA or node certificate
  is regenerated, re-seal `/etc/pve/pve-root-ca.pem` straight from the Proxmox host and let Flux
  reconcile. Never commit the plaintext CA.
- **Connection from your browser:** cert-manager issues a self-signed `pve-local-tls` for
  `pve.local`, and the HTTP route redirects to HTTPS. Clients have to trust that certificate or
  accept the browser warning. It's separate from the Proxmox CA.

## flux-dashboard

The Flux Operator web UI (`flux-operator:9080`), raw manifests, LAN `fluxops.local`.
