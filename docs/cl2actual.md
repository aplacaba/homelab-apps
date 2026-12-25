# cl2actual

[cl2actual](https://github.com/aplacaba/cl2actual) (private repo) imports PDF bank statements,
uploaded by hand or fetched from email, lets you review the transactions, and posts them to Actual
Budget. Actual has no REST API, so cl2actual talks to it through
[actual-http-api](https://github.com/jhonderson/actual-http-api), which runs next to it in the same
namespace. Raw manifests in `clusters/pk3s/cl2actual/`, adapted from the app repo's
`deploy/kubernetes/cl2actual.yaml` (reference: its `docs/deployment.md`).

```
cl2actual.local ─► cl2actual :8484 ─► actual-http-api :5007 ─► actual-budget.actual-budget:5006
                     └── /data  (PVC cl2actual-data): batches, extracted text, mail-seen state
```

| | |
|---|---|
| Namespace | `cl2actual` |
| Access | LAN only: `http://cl2actual.local:30080` (`web`). **No auth.** The page has no login, so anyone who can reach it can read statements and post to the budget. Never add a public route or tunnel hostname without putting auth in front (Authentik was removed, see [authentik-forward-auth.md](authentik-forward-auth.md)). |
| cl2actual image | `ghcr.io/aplacaba/cl2actual:<X.Y.Z>`, private package, pulled with the sealed `ghcr-pull` secret (a GitHub token with `read:packages`). Flux updates it to new releases; see [Image updates](#image-updates). |
| actual-http-api image | `jhonderson/actual-http-api:<version>`. **Must match Actual's version** (`actual-budget/deployment.yaml`) because it bundles Actual's client library. Bump both in the same commit. |
| Health | `GET /healthz` returns `ok`. It doesn't call Actual, so it stays green while Actual is down. |
| Data | `cl2actual-data`, 1Gi `local-path`, reclaim `Delete`. Losing it loses unposted review work and which emails were already imported. Nothing in Actual is affected. actual-http-api's `/data` is an `emptyDir` cache. |

The cl2actual Deployment keeps the upstream example's settings: one replica with `Recreate` (RWO
volume, and the form token lives in memory), non-root uid/gid 10001 with `fsGroup: 10001`, a
read-only root filesystem with `/tmp` on an `emptyDir`, and `/healthz` probes. After a restart,
forms open in a browser are rejected ("This form is out of date"). Reload the page.

The pod sets `enableServiceLinks: false`. The Service is also named `cl2actual`, so otherwise the
kubelet injects `CL2ACTUAL_PORT=tcp://<cluster-ip>:8484` (and other `CL2ACTUAL_SERVICE_*` vars),
which the app reads as its own `CL2ACTUAL_PORT` and exits with "CL2ACTUAL_PORT must be a port
number". The upstream example in the app repo has the same problem.

## Image updates

Flux image automation deploys new cl2actual releases. The objects are in
`clusters/pk3s/cl2actual/image-automation.yaml`, all in namespace `cl2actual`:

| Object | What it does |
|---|---|
| ImageRepository `cl2actual` | Lists the tags of `ghcr.io/aplacaba/cl2actual` every 5m, using `ghcr-pull` (it has to be in the same namespace as the ImageRepository) |
| ImagePolicy `cl2actual` | Keeps only `^\d+\.\d+\.\d+$` tags and picks the newest in semver range `~1`, so minor and patch releases deploy and a `2.x` never does |
| ImageUpdateAutomation `cl2actual` | Every 10m, checks out `main` through GitRepository `flux-system/flux-system`, rewrites the marked image line under `./clusters/pk3s/cl2actual` and pushes `cl2actual: deploy <image>` to `main` as `fluxcdbot`. The root Kustomization then rolls the pod |

- The image line in `deployment.yaml` carries the setter marker
  `# {"$imagepolicy": "cl2actual:cl2actual"}`. Keep it on the same line as `image:`.
- CI also pushes the moving tags `X.Y`, `main` and `sha-<short>`. The tag filter leaves them out.
  The app's git tags are `vX.Y.Z`, the image tags `X.Y.Z`.
- Why everything is in `cl2actual`: the pull secret has to sit next to the ImageRepository, and the
  Setters strategy only reads ImagePolicies in the automation's own namespace. The automation
  reaches the `flux-system` GitRepository with a cross-namespace `sourceRef`, which works because
  the FluxInstance isn't multitenant ([platform.md](platform.md#flux-operator-and-the-fluxinstance)).
- Until the first `X.Y.Z` tag is published, the ImagePolicy is not Ready and reports that no tag
  matches `~1`, and the automation changes nothing. The Deployment keeps its hand-pinned
  `sha-92d78c3`.
- **Rolling back.** A hand-pinned older tag gets overwritten on the next automation run. Narrow
  the range in the ImagePolicy instead (for example `'>=1.0.0 <1.4.0'`) and commit. The
  automation then pins the newest tag still in range. Put `~1` back once a fixed release is out.
- **A major release** (`2.0.0`) is never picked up. Change the range by hand when you're ready
  for it.
- actual-http-api is still pinned by hand. It has to match Actual's version (see above).

```bash
kubectl -n cl2actual get imagerepository,imagepolicy,imageupdateautomation
kubectl -n cl2actual get imagerepository cl2actual -o jsonpath='{.status.lastScanResult}'
```

## Secrets and config

This repo is public, so everything personal is sealed, including the config file:

| SealedSecret | Keys | Used by |
|---|---|---|
| `cl2actual` | `api-key` (random, shared by both pods), `actual-server-password`, `budget-sync-id`, `budget-encryption-password` (the budget is end-to-end encrypted), `mail-password` (IMAP app password), `statement-password-1`…`6` | env vars of both Deployments |
| `cl2actual-config` | `config.sexp` | mounted at `/etc/cl2actual/config.sexp` |
| `ghcr-pull` | `.dockerconfigjson` for `ghcr.io` | `imagePullSecrets` |

- `config.sexp` holds the IMAP mailbox, the `:check-at` schedule (`07:00` and `19:00`,
  `TZ=Asia/Manila`) and the statement sources. Each source reads its PDF password through
  `:password-env "STATEMENT_PASSWORD_<n>"`. The secret keys are numbered, not named after the bank,
  because key names are plaintext in a SealedSecret. The bank-to-number mapping is only in the
  sealed config.
- The plaintext sources live on the operator workstation in `scripts/cl2actual/` (gitignored):
  `config.sexp`, `seal-config.sh` (re-seals the config) and `make_secrets.py`. The script rebuilds
  the whole `cl2actual` Secret for piping into kubeseal: `make_secrets.py app <actual-password-file>
  <sync-id-file> <budget-password-file>`. It reads the mail and statement passwords from the
  `secret-tool` keyring entries `service=cl2actual` and generates a new API key. To rotate a single
  key, pipe a one-key Secret into `kubeseal --merge-into` instead
  ([secrets.md](secrets.md#seal-a-new-secret)).
- The app reads the config file and env vars only at start. After re-sealing either secret, bump
  `secrets-revision` on the affected pod template(s) in the same commit
  ([secrets.md](secrets.md#rolling-pods-after-a-re-seal)). Re-sealing `cl2actual` with a new
  `api-key` needs both Deployments bumped.

## Checks

After a paired upgrade, check the Actual server version at `https://budget.watchtoken.org/info` and confirm the cl2actual start page still populates its account selector.

```bash
kubectl -n cl2actual get pods                                   # both Ready
kubectl -n cl2actual port-forward svc/cl2actual 8484:8484 &     # or browse cl2actual.local:30080
curl -s localhost:8484/healthz                                  # ok
kubectl -n cl2actual logs deploy/actual-http-api                # budget download errors show here
```

The start page lists the budget's accounts. An error there means actual-http-api can't reach
Actual, has the wrong password or encryption password, or its version doesn't match Actual's.
