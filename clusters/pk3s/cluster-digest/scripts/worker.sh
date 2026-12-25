#!/usr/bin/env bash
# cluster-digest worker — inventories chart + image versions across the cluster.
#
# Sources:
#   1. HelmReleases: running chart version from status.history (deployed chart),
#      latest resolved from the chart's HelmRepository (HTTP index or OCI tags).
#   2. Curated raw-manifest images (RAW_IMAGES config): running tag from the
#      Deployment, latest from the container registry. Apps tracking :latest
#      are flagged (bump "tracks-latest"), pinned apps are shown as "pinned".
#
# Output: status.json on the shared PVC for the nginx dashboard.
# Optional: reads the forgejo-registry-auth dockerconfigjson secret in
# flux-system (via RBAC resourceNames) to resolve the private fgit OCI registry.
set -uo pipefail

# Compare application, optional fourth component, bundled library and LSIO
# rebuild independently. Never fold an upstream revision into the build number.
version_key() {
  local re='^v?([0-9]+)\.([0-9]+)\.([0-9]+)(\.([0-9]+))?(_v([0-9]+)\.([0-9]+)\.([0-9]+))?(-ls([0-9]+))?$'
  [[ $1 =~ $re ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]} ${BASH_REMATCH[5]:-0} ${BASH_REMATCH[7]:-0} ${BASH_REMATCH[8]:-0} ${BASH_REMATCH[9]:-0} ${BASH_REMATCH[11]:-0}"
}

bump_type() {
  local a b i
  local -a running latest
  a=$(version_key "$1") && b=$(version_key "$2") || { echo unknown; return; }
  read -ra running <<<"$a"
  read -ra latest <<<"$b"
  for i in "${!running[@]}"; do
    if (( 10#${running[i]} > 10#${latest[i]} )); then echo downgrade; return; fi
    if (( 10#${running[i]} < 10#${latest[i]} )); then
      case $i in 0) echo major ;; 1) echo minor ;; *) echo patch ;; esac
      return
    fi
  done
  echo current
}

# Only stable three-component releases from chart indexes and plain tag lists.
# Preserve the actual tag spelling, including a leading v.
pick_newest() {
  jq -Rsr 'split("\n") | map(select(test("^v?[0-9]+\\.[0-9]+\\.[0-9]+$")))
    | max_by(ltrimstr("v") | split(".") | map(tonumber)) // "null"'
}

fetch() {
  curl -fsSL --retry 2 --retry-max-time 45 --max-time 20 --connect-timeout 8 "$@"
}

# Keep registry credentials out of process arguments. curl strips Authorization
# on cross-host redirects (image configs are commonly served via a CDN).
registry_get() {
  fetch --header @- "$@" <<<"$auth_header"
}

registry_lookup() {
  local repo=$1 host=$2 kind=$3 auth_header="" token_url="" tok basic
  local url="https://$host/v2/$repo"
  case "$host" in
    ghcr.io) token_url="https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull" ;;
    registry-1.docker.io) token_url="https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" ;;
    codeberg.org) token_url="https://codeberg.org/v2/token?service=container_registry&scope=repository:$repo:pull" ;;
    fgit.watchtoken.org)
      basic=$(jq -er --arg h "$host" '.[$h].auth // .["https://" + $h].auth // empty' <<<"$AUTH_JSON") || return 1
      auth_header="Authorization: Basic $basic" ;;
  esac
  if [[ -n $token_url ]]; then
    tok=$(fetch "$token_url" | jq -er '.token // .access_token // empty') || return 1
    auth_header="Authorization: Bearer $tok"
  fi

  local ver
  if [[ $kind == lsio ]]; then
    # Historical LSIO tags include unrelated numbering schemes. A partial or
    # even complete tag list is not a substitute for the stable image label.
    ver=$(image_label "$url") || return 1
    [[ $ver == *-ls* ]] && version_key "$ver" >/dev/null || return 1
    echo "$ver"
  elif [[ $kind == image ]] && ver=$(image_label "$url") && [[ $ver =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "$ver"
  else
    registry_tags "$url"
  fi
}

registry_latest() {
  local result
  if result=$(registry_lookup "$@") && [[ -n $result && $result != null ]]; then
    echo "$result"
  else
    echo "[digest] no reliable stable version for $2/$1" >&2
    echo null
  fi
}

registry_tags() {
  local url=$1 page last="" next count headers="$TMP/headers" tags="$TMP/tags"
  : > "$tags"
  for ((page=0; page<50; page++)); do
    registry_get -D "$headers" "$url/tags/list?n=1000${last:+&last=$last}" -o "$TMP/page" || return 1
    count=$(jq -er '.tags | arrays | length' "$TMP/page") || return 1
    jq -r '.tags[]' "$TMP/page" >> "$tags" || return 1
    if ! grep -Eqi '^link:.*rel="?next' "$headers" && (( count < 1000 )); then
      pick_newest < "$tags"
      return
    fi
    next=$(jq -er '.tags[-1] // empty' "$TMP/page") || return 1
    [[ $next != "$last" && $next =~ ^[a-zA-Z0-9_.-]+$ ]] || return 1
    last=$next
  done
  return 1
}

image_label() {
  local url=$1 manifest child blob
  local accept='Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
  manifest=$(registry_get -H "$accept" "$url/manifests/latest") || return 1
  if jq -e '.manifests' <<<"$manifest" >/dev/null; then
    child=$(jq -er 'first(.manifests[] | select(.platform.architecture=="amd64" and .platform.os=="linux")).digest' <<<"$manifest") || return 1
    manifest=$(registry_get -H "$accept" "$url/manifests/$child") || return 1
  fi
  blob=$(jq -er '.config.digest' <<<"$manifest") || return 1
  registry_get "$url/blobs/$blob" | jq -er '.config.Labels["org.opencontainers.image.version"] // empty'
}

# http_chart_latest INDEX_URL CHART_NAME -> newest stable version or "null"
# Parses the repo index with awk (no yq/python): finds the `entries.<chart>`
# block and collects its 4-space-indented `version:` lines. Pre-releases are
# excluded — the index's first entry is not always the newest stable
# (e.g. cert-manager publishes alphas at the top).
http_chart_latest() {
  local versions
  versions="$(fetch "$1" 2>/dev/null | awk -v chart="$2" '
    /^entries:/ { in_e = 1; next }
    in_e && /^[A-Za-z]/ { in_e = 0; cur = 0 }
    in_e && /^  [A-Za-z0-9_-]+:$/ {
      key = $0; sub(/^  /, "", key); sub(/:$/, "", key)
      cur = (key == chart); next
    }
    cur && /^    version: / { v = $0; sub(/^    version: /, "", v); print v }
  ')" || { echo null; return; }
  if [[ -z $versions ]]; then echo null; return; fi
  printf '%s\n' "$versions" \
    | grep -vE '[-+]' \
    | pick_newest
}

# helmrepo_latest NAME CHART -> version or "null" (uses HR_URL/HR_TYPE maps)
helmrepo_latest() {
  local name="$1" chart="$2" url type base repo_path
  url="${HR_URL[$name]:-}"; type="${HR_TYPE[$name]:-default}"
  if [[ -z "$url" ]]; then echo "null"; return; fi
  if [[ "$type" == "oci" && "$url" == oci://* ]]; then
    base="${url#oci://}"
    local host="${base%%/*}" path="${base#*/}"
    # chart artifact lives at <url>/<chart> unless the URL already ends with it
    case "$path" in
      */"$chart") repo_path="$path" ;;
      *) repo_path="${path}/${chart}" ;;
    esac
    registry_latest "$repo_path" "$host" chart
  else
    http_chart_latest "${url%/}/index.yaml" "$chart"
  fi
}

# Source the resolvers without running a scan in tests.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

# Biweekly gate: the CronJob fires weekly, but only even ISO weeks run the
# scan — Kubernetes CronJobs have no "every 2 weeks" schedule.
if (( 10#$(date +%V) % 2 != 0 )); then
  echo "[digest] odd ISO week (W$(date +%V)) — biweekly cadence, skipping"
  exit 0
fi

OUT_DIR="${OUT_DIR:-/data}"
RAW_CONFIG="${RAW_CONFIG:-/config/raw-images.yaml}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

log() { echo "[digest] $*"; }
fail() { echo "[digest] FATAL: $*" >&2; exit 1; }

for c in kubectl jq curl awk grep base64; do
  command -v "$c" >/dev/null || fail "$c not found"
done

# ---------- optional private-registry credentials ---------------------------
# The dockerconfigjson secret Flux already uses for the private cv-datastar
# chart (forgejo-registry-auth → fgit). Read by name —
# the worker's Role in flux-system is restricted with resourceNames.
AUTH_JSON="{}"
for s in forgejo-registry-auth; do
  merged="$(kubectl -n flux-system get "secret/$s" -o jsonpath='{.data.\.dockerconfigjson}' 2>/dev/null | base64 -d \
    | jq -c --argjson acc "$AUTH_JSON" '$acc * .auths' 2>/dev/null)"
  [[ -n "$merged" ]] && { AUTH_JSON="$merged"; log "loaded registry credentials from $s"; }
done

# Preserve the last good dashboard if the cluster inventory cannot be read.
kubectl -n flux-system get helmrepository -o json > "$TMP/repos" || fail "reading HelmRepositories"
kubectl get helmrelease -A -o json > "$TMP/releases" || fail "reading HelmReleases"
kubectl get deploy -A -o json > "$TMP/deployments" || fail "reading Deployments"
declare -A HR_URL HR_TYPE
while IFS=$'\t' read -r name type url; do
  HR_URL["$name"]="$url"; HR_TYPE["$name"]="${type:-default}"
done < <(jq -r '.items[] | [.metadata.name, (.spec.type // "default"), .spec.url] | @tsv' "$TMP/repos")

# ---------- part 1: HelmReleases --------------------------------------------

log "scanning HelmReleases"
ENTRIES="$TMP/entries.jsonl"; : > "$ENTRIES"

while IFS=$'\t' read -r ns name repo_kind repo_name chart_name want running; do
  latest="null"
  [[ "$repo_kind" == "HelmRepository" ]] && latest="$(helmrepo_latest "$repo_name" "$chart_name")"
  bump="$(bump_type "$running" "$latest")"
  range="none"
  case "$want" in
    *x|'*') range="auto-follow ($want)" ;;
  esac
  jq -cn --arg name "$name" --arg ns "$ns" --arg kind helmrelease \
    --arg running "$running" --arg latest "$latest" --arg bump "$bump" \
    --arg range "$range" \
    '{name:$name, ns:$ns, kind:$kind, running:$running, latest:$latest,
      bump:$bump, range:$range}' >> "$ENTRIES"
done < <(jq -r '.items[]
  | [ .metadata.namespace
    , .metadata.name
    , (.spec.chart.spec.sourceRef.kind // "-")
    , (.spec.chart.spec.sourceRef.name // "-")
    , (.spec.chart.spec.chart // "-")
    , (.spec.chart.spec.version // "*")
    , (first(.status.history[]? | select(.status=="deployed")).chartVersion // "?") ] | @tsv' "$TMP/releases")

# ---------- part 2: raw images ----------------------------------------------

log "scanning raw-manifest images"
if [[ -s "$RAW_CONFIG" ]]; then
  # config lines: {name, image, ns, note} — one app per YAML mapping
  while IFS=$'\t' read -r rname rimage rns rnote; do
    [[ -z "$rname" ]] && continue
    rtag=""
    [[ "$rimage" == *:* ]] && rtag="${rimage##*:}"
    image_base="${rimage%%:*}"

    # running tag: exact image match from the deployment index
    running_tag="$(jq -r --arg ns "$rns" --arg img "$image_base" '
      [ .items[] | select(.metadata.namespace == $ns) | .spec.template.spec
        | ((.containers // []) + (.initContainers // []))[]?
        | select((.image == $img) or (.image | startswith($img + ":")))
        | .image ] | first
      | if . == null then "?" else (. | split(":") | last // "latest") end' "$TMP/deployments")"

    bump=""; latest="null"
    if [[ "$rnote" == "pinned" ]]; then
      bump="pinned"
    elif [[ "$rtag" == "latest" || "$running_tag" == "latest" ]]; then
      bump="tracks-latest"
    else
      host="${image_base%%/*}"
      repo_path="${image_base#*/}"
      case "$host" in
        lscr.io) host="ghcr.io"; repo_path="linuxserver/${repo_path#linuxserver/}" ;;
        *.*) ;;                      # dotted first element = real registry host
        *) repo_path="$image_base"; host="registry-1.docker.io" ;;  # owner/repo = docker hub
      esac
      kind=image
      [[ $image_base == lscr.io/linuxserver/* ]] && kind=lsio
      latest="$(registry_latest "$repo_path" "$host" "$kind")"
      bump="$(bump_type "$running_tag" "$latest")"
    fi
    jq -cn --arg name "$rname" --arg ns "$rns" --arg kind image \
      --arg running "$running_tag" --arg latest "$latest" --arg bump "$bump" \
      --arg range "${rnote:-none}" \
      '{name:$name, ns:$ns, kind:$kind, running:$running, latest:$latest,
        bump:$bump, range:$range}' >> "$ENTRIES"
  done < <(awk '
    /^- name:/ {
      if (name != "") print name "\t" image "\t" ns "\t" note
      name = $3; image = ""; ns = ""; note = ""; next
    }
    /^  image:/ { image = $2; next }
    /^  ns:/    { ns = $2; next }
    /^  note:/  { note = $2; next }
    END { if (name != "") print name "\t" image "\t" ns "\t" note }
  ' "$RAW_CONFIG")
else
  fail "no raw-images config at $RAW_CONFIG"
fi

# ---------- history ---------------------------------------------------------

WEEK="$(date +%G-W%V)"
summary="$(jq -s '{
  outdated: [.[] | select(.bump=="major" or .bump=="minor" or .bump=="patch")] | length,
  major: [.[] | select(.bump=="major")] | length,
  minor: [.[] | select(.bump=="minor")] | length,
  patch: [.[] | select(.bump=="patch")] | length}' "$ENTRIES")"
jq -n --arg w "$WEEK" --argjson s "$summary" '$s + {week: $w}' > "$TMP/today.json"

HIST_FILE="$OUT_DIR/history.jsonl"
touch "$HIST_FILE"
# keep max one entry per week, last 52 weeks
jq -cs --slurpfile today "$TMP/today.json" \
  'flatten | map(select(.week != $today[0].week)) + $today | .[-52:][]' \
  "$HIST_FILE" > "$HIST_FILE.tmp" && mv "$HIST_FILE.tmp" "$HIST_FILE" || fail "writing history"

# ---------- output ----------------------------------------------------------

HISTORY_JSON="$(jq -s '.' "$HIST_FILE")"
jq -s --arg gen "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson hist "$HISTORY_JSON" \
  '{generated: $gen, entries: ., history: $hist}' "$ENTRIES" > "$OUT_DIR/status.json.tmp" || fail "building status"
mv "$OUT_DIR/status.json.tmp" "$OUT_DIR/status.json" || fail "publishing status"
log "wrote $OUT_DIR/status.json ($(wc -l < "$ENTRIES") entries)"
