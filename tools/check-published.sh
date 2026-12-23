#!/usr/bin/env bash
# =============================================================================
# Are the images and the chart a channel names really on the registry?
#
#   tools/check-published.sh APP_VERSION CHART_VERSION
#
# Asked the way a box asks: anonymously, and for both architectures. A manifest
# naming a version nobody published sends every box that applies it into
# ImagePullBackOff.
# =============================================================================
set -euo pipefail

APP="${1:-}"; CHART="${2:-}"
[[ -n "$APP" && -n "$CHART" ]] || { echo "usage: $0 APP_VERSION CHART_VERSION" >&2; exit 2; }
REGISTRY="${REGISTRY:-https://ghcr.io}"
OWNER="${OWNER:-scriptor-group}"
ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

manifest() { # manifest REPOSITORY TAG -> the manifest, or a non-zero status
  local token
  token="$(curl -fsSL -m 20 --retry 3 "$REGISTRY/token?scope=repository:$OWNER/$1:pull" \
    | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')" || return 1
  curl -fsSL -m 20 --retry 3 -H "Authorization: Bearer $token" -H "Accept: $ACCEPT" \
    "$REGISTRY/v2/$OWNER/$1/manifests/$2" 2>/dev/null
}

rc=0
for img in suite-366 suite-366-sandbox-api suite-366-sandbox-runner \
           suite-366-workbench-runner suite-366-browser-api suite-366-browser-runner; do
  if ! m="$(manifest "$img" "$APP")"; then
    echo "missing  $img:$APP"; rc=1; continue
  fi
  for arch in arm64 amd64; do
    grep -Eq "\"architecture\"[[:space:]]*:[[:space:]]*\"$arch\"" <<<"$m" \
      || { echo "missing  $img:$APP for $arch"; rc=1; }
  done
  echo "found    $img:$APP"
done
if manifest chart/drive "$CHART" >/dev/null; then echo "found    chart/drive:$CHART"
else echo "missing  chart/drive:$CHART"; rc=1; fi
exit "$rc"
