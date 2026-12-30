# Cluster inventory

What is running: versions and volumes. This is a snapshot, so update it when you bump something.
Security updates for Traefik, Cloudflared, monitoring and Forgejo verified on 2026-12-25.
If this page and the manifests disagree, the manifests in `clusters/pk3s/` are right.

## Platform

| Component | Version |
|---|---|
| k3s | v1.37.2+k3s1 (containerd 2.3.7, SQLite datastore) on Debian 13 (trixie) |
| Flux | Flux Operator v0.63.1, FluxInstance `flux`, distribution 2.10.x (image-reflector and image-automation v1.3.1) |
| kube-system | coredns 1.14.7, metrics-server 0.9.0, local-path-provisioner 0.0.37, svclb |

## HelmReleases

| Namespace | Release | Chart | App |
|---|---|---|---|
| cert-manager | cert-manager | v1.22.0 | |
| cv-datastar | cv-datastar | 0.3.0 | |
| forgejo | forgejo | 17.3.5 | Forgejo 15.0.15 |
| forgejo-runner | forgejo-runner | 0.7.6 | runner 13.2.2 (image override), docker 29.10-dind |
| media | immich | 0.14.0 | Immich 4.0.1 (server and machine learning) |
| monitoring | kube-prometheus-stack | 96.9.5 | operator 0.96.0, Prometheus 3.17.0, Alertmanager 0.35.1, Grafana 13.4.1 |
| monitoring | loki / alloy | 7.8.0 / 1.17.0 | Loki 3.6.21 / Alloy v1.23.0 |
| nextcloud | nextcloud | 9.4.6 | Nextcloud 35.0.3 |
| pangolin | newt | 1.8.0 | newt 1.22.1 |
| sealed-secrets | sealed-secrets | 2.22.0 | controller 0.41.2 |
| traefik | traefik | 43.4.0 | Traefik v3.8.3 |

## Raw-manifest apps

| App | Image version |
|---|---|
| actual-budget | 26.12.0 |
| cl2actual | `sha-92d78c3` until the first release, then set by Flux image automation; actual-http-api 26.12.0 (must match actual-budget) |
| cloudflared | 2026.12.2 |
| cluster-digest | nginx 1.30.7-alpine, worker alpine/k8s:1.37.2 |
| famlist | 1.6.0 (pinned by digest) |
| floci | 2.7.0 |
| koito | 0.3.2 |
| lx15-songbook | 0.3.0 |
| multi-scrobbler | 0.21.7 |
| watcharr | v4.6.1 |
| windshift | 0.9.6 |
| pve | proxy only |

Media Deployments (LinuxServer builds updated 2026-12-25):

| App | Tag |
|---|---|
| jellyfin | `version-12.4ubu2604` |
| seerr | v3.5.2 |
| shelfmark | v1.9.1 |
| immich valkey | 9.2 |
| flaresolverr | v3.5.2 |
| sonarr | `4.0.20.3014-ls10` |
| radarr | `7.1.2.11103-ls332` |
| lidarr | `3.1.6.5079-ls54` |
| prowlarr | `3.2.1.5871-ls174` |
| bazarr | `v1.6.3-ls378` |
| download pod | gluetun v3.41.3, qbittorrent `5.3.2_v2.1.3-ls496`, sabnzbd `5.2.0-ls289` |

## Persistent volumes

Every one has reclaim `Delete`. Removing an app from the root kustomization deletes these volumes
and the data on them.

| Namespace | PVC (storage class) | Size |
|---|---|---|
| actual-budget | `actual-budget-data` (local-path) | 2Gi |
| cl2actual | `cl2actual-data` (local-path) | 1Gi |
| cluster-digest | `digest-data` (local-path) | 100Mi |
| famlist | `famlist-media` (local-path) | 5Gi |
| floci | `floci-data` (local-path) | 5Gi |
| forgejo | `gitea-shared-storage` (local-path) | 10Gi |
| forgejo-runner | `dind-data` (local-path) | 20Gi |
| koito | `koito-data` (local-path) | 5Gi |
| lx15-songbook | `lx15-songbook-data` (local-path) | 1Gi |
| multi-scrobbler | `multi-scrobbler-data` (local-path) | 2Gi |
| watcharr | `watcharr-data` (local-path) | 5Gi |
| windshift | `windshift-data` (local-path) | 5Gi |
| nextcloud | `nextcloud-nextcloud` / `data-nextcloud-mariadb-0` / `redis-data-nextcloud-redis-master-0` | 100Gi / 8Gi / 5Gi |
| monitoring | prometheus / loki / grafana / alertmanager | 20Gi / 10Gi / 5Gi / 5Gi |
| media | `immich-library` plus ten 2Gi app-config PVCs (media-local-path) | 200Gi + 20Gi |
