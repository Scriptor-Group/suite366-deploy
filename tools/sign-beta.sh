#!/usr/bin/env bash
# =============================================================================
# Write and sign channel-beta.json: the unreleased app the boxes on the beta
# channel run (update.sh, overlay_beta).
#
#   PACKAGE_BETA_PRIVATE_KEY=<key> tools/sign-beta.sh --app 1.42.0-beta.2 --out DIR
#
#   --app VERSION     <the stable app>-beta.N, already published on the registry
#   --chart VERSION   chart to run it on (default: the stable channel's)
#   --notes TEXT      what the admin UI shows before Apply
#   --previous FILE   the beta manifest being replaced: the new one must be newer
#   --out DIR         where channel-beta.json and channel-beta.json.sig go
#
# Normally run by .github/workflows/release-beta.yml. Every refusal here is a
# manifest the boxes would have ignored without telling whoever published it.
#
# NOT tools/sign-channel.sh with another file: that one pins the scripts every
# box runs as root, and takes the release key. This one names an app and a
# chart, and refuses the release key.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEY="${PACKAGE_BETA_PRIVATE_KEY:-}"
APP=""; CHART=""; NOTES=""; PREVIOUS=""; OUT=""

die()  { printf 'xx  %s\n' "$*" >&2; exit 1; }
info() { printf '    %s\n' "$*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)      APP="${2:-}";      shift 2 ;;
    --chart)    CHART="${2:-}";    shift 2 ;;
    --notes)    NOTES="${2:-}";    shift 2 ;;
    --previous) PREVIOUS="${2:-}"; shift 2 ;;
    --out)      OUT="${2:-}";      shift 2 ;;
    -h|--help)  sed -n '2,23p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done
[[ -n "$KEY" && -s "$KEY" ]] || die "no signing key: set PACKAGE_BETA_PRIVATE_KEY to the beta key's file."
[[ -n "$APP" ]] || die "--app is required."
[[ -n "$OUT" ]] || die "--out is required."

# The boxes' own code, lifted out of update.sh like the self-tests do: a second
# copy of these rules could drift from the one that decides.
for f in ver_gt valid_version json_get; do
  eval "$(sed -n "/^$f() {/,/^}/p" "$REPO_ROOT/update.sh")"
done

stable_app="$(json_get app_version     < "$REPO_ROOT/channel.json")"
stable_chart="$(json_get chart_version < "$REPO_ROOT/channel.json")"
[[ -n "$stable_app" && -n "$stable_chart" ]] || die "channel.json names no stable app or chart."

[[ "$APP" =~ ^[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]{1,4}$ && "${APP%-beta.*}" == "$stable_app" ]] \
  || die "--app must be $stable_app-beta.N: the stable channel is at $stable_app, and a box takes the beta only on top of it (got '$APP')."

CHART="${CHART:-$stable_chart}"
valid_version "$CHART" || die "malformed chart version '$CHART'."
[[ "$CHART" == "$stable_chart" ]] || ver_gt "$CHART" "$stable_chart" \
  || die "chart $CHART is older than the stable one ($stable_chart): the boxes would keep theirs."

if [[ -n "$PREVIOUS" ]]; then
  prev_app="$(json_get app_version < "$PREVIOUS")"
  ver_gt "$APP" "$prev_app" \
    || die "$APP is not newer than the published beta ($prev_app): no box would move. Take the next number."
fi

# update.sh reads the manifest with sed and stops at the first double quote.
[[ "$NOTES" != *'"'* ]] || die "the notes contain a double quote: every box would cut them there."

pub="$(openssl pkey -in "$KEY" -pubout 2>/dev/null)" || die "$KEY is not a private key openssl reads."
if grep -qF -- "$(sed -n 2p <<<"$pub")" "$REPO_ROOT/update.sh"; then
  die "that is the RELEASE key. The beta has its own, so that publishing one never needs the key that moves the whole fleet."
fi

mkdir -p "$OUT"
python3 - "$OUT/channel-beta.json" "$APP" "$CHART" "$(date -u +%s)" "${NOTES:-Beta $APP}" <<'PY'
import datetime, json, re, sys
out, app, chart, serial, notes = sys.argv[1:]
expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=365)
doc = {
    "channel": "beta",
    "app_version": app,
    "chart_version": chart,
    "serial": serial,
    "expires": expires.strftime("%Y-%m-%dT%H:%M:%SZ"),
    "notes": re.sub(r"\s*\n\s*", " ", notes).strip(),
}
with open(out, "w", encoding="ascii") as f:
    f.write(json.dumps(doc, indent=2, ensure_ascii=True) + "\n")
PY

openssl pkeyutl -sign -rawin -inkey "$KEY" -in "$OUT/channel-beta.json" -out "$OUT/channel-beta.json.sig" \
  || die "signing failed — is $KEY an Ed25519 private key?"
openssl pkeyutl -verify -rawin -pubin -inkey <(printf '%s\n' "$pub") \
  -sigfile "$OUT/channel-beta.json.sig" -in "$OUT/channel-beta.json" >/dev/null 2>&1 \
  || die "self-verification failed — the boxes would ignore this beta."
info "beta $APP on chart $CHART, signed: $OUT/channel-beta.json"
