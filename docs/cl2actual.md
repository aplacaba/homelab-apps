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
| cl2actual image | `ghcr.io/aplacaba/cl2actual:sha-<shortsha>`, private package, pulled with the sealed `ghcr-pull` secret (a GitHub token with `read:packages`). CI publishes a `sha-` tag on every push to the app's `main`. Pin one, never `:main`. |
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

```bash
kubectl -n cl2actual get pods                                   # both Ready
kubectl -n cl2actual port-forward svc/cl2actual 8484:8484 &     # or browse cl2actual.local:30080
curl -s localhost:8484/healthz                                  # ok
kubectl -n cl2actual logs deploy/actual-http-api                # budget download errors show here
```

The start page lists the budget's accounts. An error there means actual-http-api can't reach
Actual, has the wrong password or encryption password, or its version doesn't match Actual's.
