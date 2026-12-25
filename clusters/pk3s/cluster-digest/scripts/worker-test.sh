#!/usr/bin/env bash
# Offline regression cases. Run with bash, jq and the worker's standard tools.
set -euo pipefail
source "$(dirname "$0")/worker.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

expect() {
  [[ $1 == "$2" ]] || { echo "Expected $1, got $2" >&2; exit 1; }
}

expect patch "$(bump_type 4.0.20.3014-ls5 4.0.20.3014-ls10)"
expect patch "$(bump_type 4.0.20.3014-ls99 4.0.20.3015-ls1)"
expect patch "$(bump_type 5.3.0_v2.1.2-ls487 5.3.0_v2.1.3-ls1)"
expect minor "$(bump_type v1.09.0 1.10.0)"
expect current "$(bump_type v1.2.3 1.2.3)"
expect unknown "$(bump_type 0.9.6 v1.0.0-rc3)"
expect unknown "$(bump_type 1.2.3 null)"
expect v1.10.0 "$(printf '%s\n' v1.9.9 v1.10.0 v2.0.0-rc3 3.0.0_dev | pick_newest)"

# Registries can cap pages below n. Never rank a partial result on failure.
registry_get() {
  if [[ $3 == *last=* ]]; then
    [[ $mode == success ]] || return 1
    : > "$2"
    echo '{"tags":["v0.9.6","v1.0.0-rc3"]}' > "$5"
  else
    echo 'Link: </tags/list?last=v0.1.0>; rel="next"' > "$2"
    echo '{"tags":["v0.1.0"]}' > "$5"
  fi
}
image_label() { echo v1.0.0-rc3; }
mode=success
expect v0.9.6 "$(registry_lookup test example.org image)"
mode=failed
expect null "$(registry_latest test example.org chart 2>/dev/null)"
image_label() { return 1; }
mode=success
expect null "$(registry_latest linuxserver/lidarr example.org lsio 2>/dev/null)"
image_label() { echo 5.3.2_v2.1.3-ls496; }
expect 5.3.2_v2.1.3-ls496 "$(registry_lookup linuxserver/qbittorrent example.org lsio)"
# Wednesday and Saturday survive together. A repeat replaces only its date.
echo '[{"week":"2026-W52"}]' > "$TMP/history"
for day in 2026-12-30 2027-01-02 2027-01-02; do
  jq -n --arg day "$day" '{date:$day}' > "$TMP/today"
  update_history "$TMP/history" "$TMP/today"
done
expect '2026-W52,2026-12-30,2027-01-02' "$(jq -rs 'map(.date // .week) | join(",")' "$TMP/history")"
echo 'Worker regression tests passed'
