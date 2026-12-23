#!/usr/bin/env bash
# =============================================================================
# Self-test: the beta channel (update.sh overlay_beta, tools/sign-beta.sh).
#
# A beta is published without the review a stable roll goes through. What makes
# that acceptable is tested here:
#   • it changes the app, the chart and the notes, and NOTHING else — even when
#     a manifest signed by the beta key names a vLLM image or a script hash;
#   • a box that never subscribed does not even fetch it;
#   • whatever is wrong with it, the box follows stable, and says why;
#   • the next stable release takes over by itself, and `channel stable` brings
#     the box back to the stable app.
#
# The functions are pulled out of update.sh verbatim; only curl is stubbed (it
# serves files from a directory). The beta manifests come from the real signer.
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok() { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
ko() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
check()    { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected '$3', got '$2')"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else ko "$1 (missing '$3' in: $2)"; fi; }
absent()   { if grep -qF -- "$3" <<<"$2"; then ko "$1 (present: '$3')"; else ok "$1"; fi; }

for k in release beta evil; do
  openssl genpkey -algorithm ed25519 -out "$WORK/$k.key" 2>/dev/null
  openssl pkey -in "$WORK/$k.key" -pubout -out "$WORK/$k.pub" 2>/dev/null
done
line() { sed -n 2p "$WORK/$1.pub"; }
sign() { openssl pkeyutl -sign -rawin -inkey "$WORK/$1.key" -in "$2" -out "$2.sig"; }

# --- the published side: a tree for the signer, a directory for curl ------------
SRV="$WORK/srv"; TREE="$WORK/tree"; mkdir -p "$SRV" "$TREE/tools"
cp "$REPO/update.sh" "$TREE/"; cp "$REPO/tools/sign-beta.sh" "$TREE/tools/"
SHA_STABLE="$(printf 'stable' | sha256sum | awk '{print $1}')"
SHA_OTHER="$(printf 'other' | sha256sum | awk '{print $1}')"
serial="$(( $(date -u +%s) - 1000 ))"
stable() { # stable APP CHART — sign and publish the stable manifest
  serial=$((serial + 1))
  cat > "$SRV/channel.json" <<JSON
{
  "channel": "stable",
  "chart_version": "$2",
  "app_version": "$1",
  "vllm_image": "ghcr.io/x/vllm:stable",
  "updater_sha256": "$SHA_STABLE",
  "backup_sha256": "$SHA_STABLE",
  "host_layer_sha256": "$SHA_STABLE",
  "serial": "$serial",
  "expires": "2099-01-01T00:00:00Z",
  "notes": "stable notes"
}
JSON
  sign release "$SRV/channel.json"; cp "$SRV/channel.json" "$TREE/channel.json"
}
beta() { # beta APP [sign-beta options] — with the real signer
  local app="$1"; shift
  PACKAGE_BETA_PRIVATE_KEY="$WORK/beta.key" "$TREE/tools/sign-beta.sh" --app "$app" --out "$SRV" "$@" 2>&1
}
raw_beta() { # raw_beta KEY FIELD=VALUE… — a manifest the signer would refuse to write
  local key="$1"; shift
  python3 - "$SRV/channel-beta.json" "$@" <<'PY'
import json, sys, time
d = {"channel": "beta", "app_version": "1.42.0-beta.1", "chart_version": "0.13.1",
     "serial": str(int(time.time())), "expires": "2099-01-01T00:00:00Z", "notes": "raw"}
for kv in sys.argv[2:]:
    k, v = kv.split("=", 1)
    d[k] = v
    if v == "": del d[k]
open(sys.argv[1], "w").write(json.dumps(d, indent=2) + "\n")
PY
  sign "$key" "$SRV/channel-beta.json"
}

# --- the box side ---------------------------------------------------------------
{
  cat <<'H'
c_g=""; c_b=""; c_y=""; c_r=""; c_0=""; APP_GID="$(id -g)"
log()  { printf 'LOG %s\n' "$*"; }
info() { printf 'INFO %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
logger() { :; }
chown() { :; }
curl() { # curl … URL -o DEST: served from $SRV, every URL logged
  local dest="" url="" a=("$@") i
  for ((i=0; i<${#a[@]}; i++)); do
    case "${a[i]}" in -o) dest="${a[i+1]}" ;; https://*) url="${a[i]}" ;; esac
  done
  printf '%s\n' "$url" >> "$DATA_DIR/fetched"
  [[ -f "$SRV/${url##*/}" ]] || return 22
  cp "$SRV/${url##*/}" "$dest"
}
MANIFEST_URL=https://example.invalid/main/channel.json
MANIFEST_SIG_URL=$MANIFEST_URL.sig
UPDATES_DIR="$DATA_DIR/updates"
usb_status=none; host_applicable=1; cur_host="$SHA_STABLE"; cur_vllm=ghcr.io/x/vllm:stable
H
  grep -E '^(PRIVATE_DIR|PACKAGE_PUBLIC_KEY|PACKAGE_PUBLIC_KEY_NEXT|CHANNEL_SERIAL_FILE|UPDATE_CHANNEL_FILE|BETA_SERIAL_FILE|BETA_PUBLIC_KEY|BETA_MANIFEST_URL)=' "$REPO/update.sh"
  sed -n "/^_EMBEDDED_PACKAGE_PUBLIC_KEY='/,/^-----END PUBLIC KEY-----'/p" "$REPO/update.sh"
  for f in ensure_updates_dir ensure_package_public_key verify_sig json_get valid_version valid_image_ref \
           valid_sha256 validate_target_fields ver_gt fetch_manifest_online verify_manifest_signature \
           check_manifest_freshness remember_manifest_serial subscribed_channel overlay_beta \
           fetch_beta_manifest do_channel install_beta_key resolve_target compute_diffs; do
    sed -n "/^$f() {/,/^}/p" "$REPO/update.sh"
  done
} > "$WORK/prelude.sh"
new_box() { BOX="$WORK/box.$RANDOM$RANDOM"; mkdir -p "$BOX"; cp "$WORK/release.pub" "$BOX/package-release.pub"; }
on_box() { # on_box CODE -> output ; status — under the errexit update.sh runs with
  DATA_DIR="$BOX" SRV="$SRV" SHA_STABLE="$SHA_STABLE" bash -c "set -euo pipefail; . '$WORK/prelude.sh'; $1" 2>&1
}
# What `check` decides for a box running CUR_APP on CUR_CHART.
decide() { # decide CUR_APP CUR_CHART
  on_box "cur_app='$1'; cur_chart='$2'; fetch_manifest_online || true; resolve_target; compute_diffs
    printf 'RESULT %s app=%s chart=%s channel=%s vllm=%s host=%s diffs=%s%s%s%s\nNOTES %s\nSUMMARY %s\n' \
      \"\$UPDATE_SOURCE\" \"\$want_app\" \"\$want_chart\" \"\$channel\" \"\$want_vllm\" \"\$want_host\" \
      \"\$chart_diff\" \"\$app_diff\" \"\$vllm_diff\" \"\$host_diff\" \"\$notes\" \"\$summary_line\"
    printf 'PINS %s %s\n' \"\$online_updater_sha\" \"\$online_backup_sha\""
}
result() { sed -n 's/^RESULT //p' <<<"$1"; }
STABLE_TAIL="vllm=ghcr.io/x/vllm:stable host=$SHA_STABLE"

echo "== a box that never subscribed =="
stable 1.42.0 0.13.1; beta 1.42.0-beta.1 >/dev/null
new_box; out="$(decide 1.41.0 0.13.1)"
check "is offered the stable app" "$(result "$out")" "online app=1.42.0 chart=0.13.1 channel=stable $STABLE_TAIL diffs=0100"
absent "…and never asks for the beta" "$(cat "$BOX/fetched")" "channel-beta"

echo "== subscribing =="
out="$(on_box 'do_channel beta')"; check "without the key: refused" "$?" "1"
contains "…and says what is missing" "$out" "does not hold the beta key"
out="$(on_box 'do_channel beta "not a key"')"; check "something that is not a key: refused" "$?" "1"
out="$(on_box "do_channel beta '$(line release)'")"; check "the release key: refused" "$?" "1"
contains "…because the beta has its own" "$out" "that is the release key"
check "…nothing was subscribed" "$(on_box subscribed_channel)" "stable"
out="$(on_box "do_channel beta '$(line beta)'")"; check "with the beta key: accepted" "$?" "0"
check "…the box follows beta" "$(on_box subscribed_channel)" "beta"
check "…the key file is the beta's" "$(cat "$BOX/package-beta.pub")" "$(cat "$WORK/beta.pub")"
check "…the release key is untouched" "$(cat "$BOX/package-release.pub")" "$(cat "$WORK/release.pub")"

echo "== the overlay =="
out="$(decide 1.41.0 0.13.1)"
check "the beta app, everything else from stable" "$(result "$out")" "online app=1.42.0-beta.1 chart=0.13.1 channel=beta $STABLE_TAIL diffs=0100"
contains "…the scripts root runs are pinned by stable" "$out" "PINS $SHA_STABLE $SHA_STABLE"
contains "…with default notes" "$out" "NOTES Beta 1.42.0-beta.1"
contains "a box already on the stable app moves too" "$(decide 1.42.0 0.13.1)" "SUMMARY app 1.42.0 -> 1.42.0-beta.1"
check "a box already on it has nothing to do" "$(result "$(decide 1.42.0-beta.1 0.13.1)" | sed 's/.*diffs=//')" "0000"
beta 1.42.0-beta.2 --chart 0.14.0 --notes "voice" >/dev/null; out="$(decide 1.42.0-beta.1 0.13.1)"
contains "a newer chart rides along" "$(result "$out")" "app=1.42.0-beta.2 chart=0.14.0"
contains "…and the notes" "$out" "NOTES voice"
raw_beta beta chart_version=0.12.0; contains "an older chart does not" "$(result "$(new_box; on_box "do_channel beta '$(line beta)'" >/dev/null; decide 1.42.0 0.13.1)")" "chart=0.13.1"

echo "== what the beta key cannot do =="
new_box; on_box "do_channel beta '$(line beta)'" >/dev/null
raw_beta beta vllm_image=evil/image:1 updater_sha256="$SHA_OTHER" backup_sha256="$SHA_OTHER" host_layer_sha256="$SHA_OTHER"
out="$(decide 1.42.0 0.13.1)"
check "a vLLM image or a host layer in it is ignored" "$(result "$out")" "online app=1.42.0-beta.1 chart=0.13.1 channel=beta $STABLE_TAIL diffs=0100"
contains "…and so are script hashes" "$out" "PINS $SHA_STABLE $SHA_STABLE"
sign beta "$SRV/channel.json"; out="$(decide 1.42.0 0.13.1)"
contains "a stable manifest signed by the beta key is refused" "$(result "$out")" "none app="
stable 1.42.0 0.13.1

echo "== whatever is wrong with it, the box follows stable =="
refused() { # refused LABEL REASON
  local o; o="$(decide 1.41.0 0.13.1)"
  check "$1: stable" "$(result "$o" | cut -d' ' -f1-3)" "online app=1.42.0 chart=0.13.1"
  contains "…and says why" "$o" "$2"
}
new_box; on_box "do_channel beta '$(line beta)'" >/dev/null
raw_beta evil;                              refused "signed by another key" "signature INVALID"
raw_beta release;                           refused "signed by the release key" "signature INVALID"
raw_beta beta; sed -i 's/beta\.1/beta.9/' "$SRV/channel-beta.json"; refused "changed after signing" "signature INVALID"
raw_beta beta; rm "$SRV/channel-beta.json.sig"; refused "no signature" "signature unavailable"
rm "$SRV/channel-beta.json";                refused "not published" "manifest unreachable"
raw_beta beta channel=stable;               refused "not a beta manifest" "not a beta manifest"
raw_beta beta expires=2000-01-01T00:00:00Z; refused "expired" "expired"
raw_beta beta serial=;                      refused "no serial" "carries no serial"
raw_beta beta app_version=99.0.0;           refused "a plain version" "not a <stable>-beta.N"
raw_beta beta 'app_version=1.42.0-beta.1|x'; refused "shell text in the version" "not a <stable>-beta.N"
raw_beta beta app_version=1.43.0-beta.1;    refused "ahead of stable" "has not reached"
raw_beta beta 'chart_version=0.14.0; id';   refused "shell text in the chart" "malformed chart_version"
rm -f "$BOX/package-beta.pub";              refused "the key is gone" "no beta key"

echo "== replays, each channel with its own serial =="
new_box; on_box "do_channel beta '$(line beta)'" >/dev/null
raw_beta beta serial=2000000000; decide 1.42.0 0.13.1 >/dev/null
check "the beta's serial is remembered apart" "$(cat "$BOX/.private/channel-beta-serial")" "2000000000"
check "…the stable one does not move" "$(cat "$BOX/.private/channel-serial")" "$serial"
raw_beta beta serial=1999999999; refused "an older beta replayed" "older than the last accepted"
on_box 'do_channel stable' >/dev/null
contains "stable is not a replay after a later beta" "$(result "$(decide 1.41.0 0.13.1)")" "app=1.42.0 chart=0.13.1 channel=stable"

echo "== the next stable release takes over =="
new_box; on_box "do_channel beta '$(line beta)'" >/dev/null
rm -f "$SRV"/channel-beta.json*; beta 1.42.0-beta.3 >/dev/null; stable 1.43.0 0.14.0
out="$(decide 1.42.0-beta.3 0.13.1)"
contains "a box on the beta is offered it" "$out" "SUMMARY chart 0.13.1 -> 0.14.0;app 1.42.0-beta.3 -> 1.43.0"
contains "…and is told the beta is over" "$out" "1.42.0-beta.3 is over"
stable 1.42.1 0.13.1
contains "a patch release too" "$(decide 1.42.0-beta.3 0.13.1)" "SUMMARY app 1.42.0-beta.3 -> 1.42.1"

echo "== leaving =="
stable 1.42.0 0.13.1; rm -f "$SRV"/channel-beta.json*
out="$(decide 1.42.0-beta.3 0.13.1)"
check "a beta box whose beta is unreachable stays where it is" "$(result "$out" | sed 's/.*diffs=//')" "0000"
on_box 'do_channel stable' >/dev/null
check "leaving drops the key" "$([[ -e "$BOX/package-beta.pub" ]] && echo there || echo gone)" "gone"
out="$(decide 1.42.0-beta.3 0.13.1)"
contains "the stable app is offered back" "$out" "SUMMARY app 1.42.0-beta.3 -> 1.42.0 (leaving beta)"
absent "…not reported as a channel that lags" "$out" "BEHIND"
check "a chart the beta brought is not rolled back" "$(result "$(decide 1.42.0-beta.3 0.14.0)" | sed 's/.*diffs=//')" "0100"
check "an ordinary older stable is still never offered" "$(result "$(decide 1.42.1 0.13.1)" | sed 's/.*diffs=//')" "0000"
contains "an unknown subcommand is refused" "$(on_box 'do_channel gamma')" "usage:"

echo "== the signer refuses what the boxes would ignore =="
s() { # s LABEL REASON sign-beta options…
  local l="$1" r="$2" o rc; shift 2
  o="$(PACKAGE_BETA_PRIVATE_KEY="${SKEY:-$WORK/beta.key}" "$TREE/tools/sign-beta.sh" --out "$WORK/out" "$@" 2>&1)"; rc=$?
  check "$l" "$rc" "1"; contains "…with the reason" "$o" "$r"
}
s "a beta of another version than stable" "must be 1.42.0-beta.N" --app 1.43.0-beta.1
s "a version that is not a beta" "must be 1.42.0-beta.N" --app 1.42.0
s "an older chart" "older than the stable one" --app 1.42.0-beta.1 --chart 0.12.0
s "a double quote in the notes" "double quote" --app 1.42.0-beta.1 --notes 'a "b"'
beta 1.42.0-beta.10 >/dev/null
s "the number already published" "Take the next number" --app 1.42.0-beta.10 --previous "$SRV/channel-beta.json"
s "beta.9 after beta.10" "Take the next number" --app 1.42.0-beta.9 --previous "$SRV/channel-beta.json"
# The harness release key is not the embedded one: put it there.
sed -i "s|MCowBQYDK2VwAyEAAAIj33sDi5EbhWnKHuaH8jt0yPph1+Nvrqdr/A7y3bg=|$(line release)|" "$TREE/update.sh"
SKEY="$WORK/release.key" s "the release key" "RELEASE key" --app 1.42.0-beta.11
PACKAGE_BETA_PRIVATE_KEY="$WORK/beta.key" "$TREE/tools/sign-beta.sh" --app 1.42.0-beta.11 \
  --previous "$SRV/channel-beta.json" --out "$WORK/out" >/dev/null 2>&1; check "beta.11 after beta.10 is signed" "$?" "0"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
