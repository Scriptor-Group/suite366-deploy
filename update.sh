#!/usr/bin/env bash
# =============================================================================
# Suite 366 — update checker / applier for the DGX Spark appliance.
#
# Reads a channel manifest (channel.json) that YOU publish in the
# suite366-deploy repo, compares the target versions to what this box is
# actually running, and either:
#   • NOTIFIES (default — used by the daily systemd timer): logs + drops a
#     marker file + machine-readable state.json + optional webhook. Makes NO
#     changes.
#   • APPLIES the upgrade (manual `sudo /opt/suite366/update.sh apply`, or
#     triggered from the app UI via the apply-requested trigger file).
#
# The manifest decouples "the latest version that exists" from "the version
# the fleet should run": you push channel.json -> the fleet rolls out. No
# per-box edits, no in-the-blind tracking of `latest`.
#
# TWO SOURCES, never exclusive:
#   • ONLINE — the channel manifest over HTTPS. The normal path.
#   • USB    — a signed offline package (built by tools/build-offline-package.sh)
#     found on a removable drive. For boxes whose owner cut outbound access.
# `check` tries the network and NEVER dies when it is unreachable: a verified
# USB package still produces an "update available" state, and conversely a
# reachable network never invalidates a staged package. state.json carries both
# sources plus the resolved best target (highest app version wins; online wins a
# tie since it needs no image import).
#
# Modes:
#   check         (default) fetch manifest, load any staged offline package,
#                 compare, write marker + state.json. No changes.
#   apply         helm upgrade (+ vLLM image / app image pin updates), then a
#                 health check. Idempotent (no-op if already up to date). Uses
#                 the resolved source: OCI chart pull, or the staged package's
#                 local chart + image tars when that is the better target.
#   scan-usb DIR  verify a signed offline package under DIR, stage it into
#                 $DATA_DIR/offline/pkg, then refresh state.json so the app
#                 shows the same "update available" prompt as when online.
#                 Applies NOTHING (an admin still confirms in the UI).
#   install-units (re)install the systemd .path units that let the app UI
#                 trigger check/apply, and prepare $DATA_DIR/updates. Called by
#                 install.sh and after every apply (fleet convergence).
#   license set <token|->  install or rotate the INSTANCE licence (several
#                 organisations, seats pooled): validates its shape and scope,
#                 refuses it while the app is older than LICENSE_MIN_APP,
#                 writes it under `secrets:` in values.yaml and rolls the
#                 release so the Secret reaches the app. `-` reads the token
#                 on stdin (keeps it out of argv, ps and shell history). Needs
#                 the chart reachable (online, or a staged USB package with
#                 UPDATE_SOURCE=usb).
#   license show  describe the licence on this box, or say there is none.
#   channel [show]
#   channel beta [KEY] | channel stable
#                 which channel this box follows. `beta` lays an unreleased app
#                 (a <stable>-beta.N) over the stable channel, on a box that
#                 holds the beta PUBLIC key (KEY, its base64 line, the first
#                 time only). `stable` leaves it and forgets the key. Neither
#                 applies anything: `check` / `apply` do, as ever. See
#                 overlay_beta.
#   power shutdown | power reboot
#                 power the box off / reboot it, orderly (systemd stops k3s
#                 and the vLLM stack first). What the app's Appliance > Power
#                 page triggers; usable by hand too. Records who asked in
#                 power.json and the host journal.
#   power booted  run by suite366-power-booted.service at every boot: closes
#                 the pending shutdown/reboot in power.json (what the app
#                 shows as "back since …").
#   host-facts    publish host.json: the hostname and the box's CURRENT LAN
#                 addresses, for the app's Appliance overview ("reach me at
#                 192.168.1.72"). Run at boot, by NetworkManager on every
#                 address change, by `check` and by install-units; cheap,
#                 offline-safe, no cluster needed.
#   browser-egress consume-trigger | refresh | show
#                 the intranet sites the agents' browser may open, set from the
#                 app (Appliance → Agents' browser). `consume-trigger` takes the
#                 request the app dropped, REVALIDATES it (private IPv4 only,
#                 never the cluster, never the box), rewrites
#                 browser.egress.{allowHosts,intranetCidrs,denyCidrs} in
#                 values.yaml and rolls the release from the deployed chart (no
#                 registry needed). `refresh` recomputes the box's own
#                 addresses in denyCidrs (boot, address change) and rolls only
#                 when they moved. `show` lists the entries.
#   certificates consume-trigger | show
#                 the customer's own certificate authorities, set from the app
#                 (Appliance → Certificates). `consume-trigger` takes the
#                 request the app dropped, REVALIDATES it (authorities only,
#                 not expired, no private key), adds them to the box's CA in
#                 values.yaml's `customCA` and rolls the release from the
#                 deployed chart. `show` lists them.
#   dns-upstream    hand the cluster's resolver the DNS servers of the connected
#                   interface ($DATA_DIR/dns/resolv.conf, read by the kubelet),
#                   and restart CoreDNS when they changed. Run before k3s at
#                   boot and whenever systemd-resolved rewrites its list.
#   dns-fallback    ask the LAN's DNS servers for one name; after a few checks
#                   where none answers, add public resolvers to systemd-resolved
#                   (a drop-in in /run), and take them away once the LAN's
#                   answer again. Run every minute by suite366-dns-fallback.timer.
#   public-ingress  converge the tunnel's Traefik entrypoint (suite366-public,
#                 :8443, sets X-Suite366-Ingress: public) and publish
#                 PUBLIC_INGRESS_PORT in update.env once it is live. `apply`
#                 does it too; `check` only reports it missing (it restarts
#                 Traefik). This mode is for suite366-fleet.
#
# App <-> host bridge ($DATA_DIR/updates, hostPath-mounted into drive-app at
# /appliance-update — see values.yaml `extraVolumes`):
#   state.json        written by `check`  — versions, diff summary, notes
#   apply.json        written by `apply`  — idle|running|success|error + msg,
#                     and the steps of the run (`steps`: id, English label,
#                     pending|running|done|warning|skipped|error; `step`: the
#                     one in progress) for the app's progress bar
#   power.json        written by `power`  — idle|shutting_down|rebooting + who
#                     asked, when, and when the box was back; its PRESENCE is
#                     how the app knows this host accepts power requests
#   host.json         written by `host-facts` — hostname, LAN interfaces and
#                     their current addresses, the internal IP
#   browser-egress.json
#                     written by `browser-egress` — the entries in place, the
#                     box's own addresses (always refused) and the outcome of
#                     the last request; its PRESENCE is how the app knows this
#                     host takes intranet requests
#   certificates.json written by `certificates` — the customer's certificates in
#                     place and the outcome of the last request; its PRESENCE
#                     is how the app knows this host takes certificates
#   check-requested   written by the app  — consumed, triggers `check`
#   apply-requested   written by the app  — consumed, triggers `apply`
#   shutdown-requested, reboot-requested
#                     written by the app  — consumed, triggers `power …`
#   browser-egress-requested
#                     written by the app (JSON: the full list of entries) —
#                     consumed, triggers `browser-egress consume-trigger`
#   certificates-requested
#                     written by the app (JSON: the full list of certificates)
#                     — consumed, triggers `certificates consume-trigger`
# The pod runs as uid/gid 1001 and k8s does NOT apply fsGroup to hostPath
# volumes, so the dir is root:1001 mode 0770 (group-writable for triggers).
#
# Config (env, or $DATA_DIR/update.env — all optional, defaults match
# install.sh):
#   MANIFEST_URL    where channel.json lives (default: raw GitHub main)
#   CHART_REF       OCI chart ref          NAMESPACE / RELEASE / DATA_DIR
#   KUBECONFIG_PATH /etc/rancher/k3s/k3s.yaml
#   UPDATE_WEBHOOK  optional URL — POSTed {"text":"…"} on update-available
#   SELF_URL        where to refresh update.sh from after an apply (default:
#                   sibling of MANIFEST_URL). Set SELF_UPDATE=0 to disable
#                   (fleet boxes do: their updater only moves with a SIGNED
#                   package, never with an unauthenticated HTTPS fetch).
#   BACKUP_URL      same, for the backup agent (default: sibling of
#                   MANIFEST_URL). Governed by the same SELF_UPDATE switch and
#                   the same signature rules — see converge_backup.
#   PACKAGE_PUBLIC_KEY  PEM Ed25519 public key verifying the channel and the
#                       offline packages. Written from the embedded default
#                       when absent (every box is strict since 2026-10-13).
#   PACKAGE_PUBLIC_KEY_NEXT  a second key accepted during a rotation.
#                   Absent file => every offline package is refused.
#   BETA_MANIFEST_URL  where channel-beta.json lives (default: raw GitHub, the
#                   `beta` branch). Only read by a box on the beta channel.
#   HOOKS_DIR       extension hooks, run at the end of `check` and `apply`
#                   (default $DATA_DIR/hooks.d) — see run_update_hooks.
# =============================================================================
set -euo pipefail

MODE="${1:-check}"
# Kept for the re-exec in self_update_first: the refreshed updater is started
# with the very same arguments.
ORIG_ARGS=("$@")

DATA_DIR="${DATA_DIR:-/opt/suite366}"
# Pull in the install-time config if present (manual runs); the systemd units
# also pass this same file via EnvironmentFile=.
[[ -f "$DATA_DIR/update.env" ]] && . "$DATA_DIR/update.env"

MANIFEST_URL="${MANIFEST_URL:-https://raw.githubusercontent.com/Scriptor-Group/suite366-deploy/main/channel.json}"
# Detached Ed25519 signature over channel.json, published beside it. Required on
# every appliance (the key is embedded and installed when missing).
MANIFEST_SIG_URL="${MANIFEST_SIG_URL:-$MANIFEST_URL.sig}"
CHART_REF="${CHART_REF:-oci://ghcr.io/scriptor-group/chart/drive}"
NAMESPACE="${NAMESPACE:-suite366}"
RELEASE="${RELEASE:-drive}"
# The OnlyOffice image every box runs (onlyoffice/Dockerfile: upstream minus
# its AI plugin), converged into values.yaml by ensure_appliance_values. The
# same tag as the values.yaml pin; publish-onlyoffice-image.yml refuses to
# publish a tag this line does not name.
ONLYOFFICE_IMAGE="ghcr.io/scriptor-group/suite-366-onlyoffice:9.4.0-s1"
KUBECONFIG_PATH="${KUBECONFIG_PATH:-/etc/rancher/k3s/k3s.yaml}"
UPDATE_WEBHOOK="${UPDATE_WEBHOOK:-}"
SELF_UPDATE="${SELF_UPDATE:-1}"
SELF_URL="${SELF_URL:-${MANIFEST_URL%/*}/update.sh}"
MARKER="$DATA_DIR/update-available"
# Layers installed ON TOP of this product (suite366-fleet on a rented box) put
# an executable here to be converged by the same check/apply — see
# run_update_hooks. Empty or absent on a customer-run appliance.
HOOKS_DIR="${HOOKS_DIR:-$DATA_DIR/hooks.d}"

# --- Backup agent ---------------------------------------------------------------
# The updater refreshes itself on every apply. If the backup agent did not move
# with it, a fleet would drift into new updaters running old backup agents — and
# the nightly job would keep reporting success while backing up the wrong things
# (or, on a box installed before the backup layer existed, nothing at all). So
# backup.sh is converged here, under the same signature rules as update.sh.
BACKUP_URL="${BACKUP_URL:-${MANIFEST_URL%/*}/backup.sh}"
BACKUP_AGENT="$DATA_DIR/backup.sh"
# The HOST LAYER — switch-model.sh, the model profiles, the compose, the nginx
# proxy config, the container entrypoint and the image build contexts — travels
# as ONE bundle (host-layer.sh, tools/bundle-host-layer.sh), pinned in
# channel.json as host_layer_sha256 under the same signature as this script and
# backup.sh. The stamp records the bundle a box carries; a channel that pins a
# different one is an update, applied by laying the bundle down and running
# `switch-model.sh converge`. See stage_host_layer_online / apply_host_layer.
HOST_LAYER_URL="${HOST_LAYER_URL:-${MANIFEST_URL%/*}/host-layer.sh}"
HOST_LAYER_STAMP="$DATA_DIR/llm/.host-layer.sha256"
BACKUP_DIR="${BACKUP_DIR:-$DATA_DIR/backup}"
# Root-only sibling of the shared directory: backup.env and repo.pass moved
# there in Oct 2026 (the pod could write the shared one — backup.sh's header).
# A box whose agent has not run since still has them in the old place, so both
# are looked at, the private one first.
BACKUP_PRIVATE_DIR="${BACKUP_PRIVATE_DIR:-$DATA_DIR/backup-private}"
BACKUP_ENV="${BACKUP_ENV:-$BACKUP_PRIVATE_DIR/backup.env}"
RESTIC_BIN="${RESTIC_BIN:-$DATA_DIR/bin/restic}"
# One line, read deliberately rather than sourcing the file: backup.env also
# carries the destination's S3 credentials, and the updater has no business
# holding them even briefly. Only a regular file owned by root is read: the
# legacy location is writable by the pod.
for _bf in "$BACKUP_ENV" "$BACKUP_DIR/backup.env"; do
  [[ ! -L "$_bf" && -f "$_bf" && -O "$_bf" ]] || continue
  _rb="$(sed -n 's/^RESTIC_BIN=//p' "$_bf" | head -1)"
  [[ "$_rb" =~ ^/[A-Za-z0-9._/-]+$ ]] && RESTIC_BIN="$_rb"
  break
done
unset _bf _rb

# --- Offline (USB) package source ---------------------------------------------
# A verified package is COPIED off the removable drive into $OFFLINE_PKG so the
# key can be pulled out before an admin confirms the update in the UI, and so a
# mid-apply unplug cannot truncate an image tar. $OFFLINE_SRC records the
# outcome (including rejections, which have no staged content to speak for
# them) and is the only thing `check` needs to read.
PACKAGE_PUBLIC_KEY="${PACKAGE_PUBLIC_KEY:-$DATA_DIR/package-release.pub}"
# A second key, accepted alongside the first while a rotation is under way:
# publish the new public key here (and in install.sh's default) on every box,
# then sign with the new private key, then retire the old file. Absent = no
# rotation in progress.
PACKAGE_PUBLIC_KEY_NEXT="${PACKAGE_PUBLIC_KEY_NEXT:-$DATA_DIR/package-release-next.pub}"
# The key that signs the channel and the packages, EMBEDDED: until 2026-10-13
# the public install never installed it (only suite366-fleet did), so a box
# without it trusted TLS alone — and a daily timer replaced this very script
# from `main` under that trust. Whoever could push to main was root on every
# such box within 24 h. The key ships with the installer and with this script
# (which a box already trusts, since it is running it), it is written where it
# is missing, and nothing runs unsigned any more. PACKAGE_PUBLIC_KEY_PEM
# overrides it (a fleet that signs with its own key; the self-test).
_EMBEDDED_PACKAGE_PUBLIC_KEY='-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAAAIj33sDi5EbhWnKHuaH8jt0yPph1+Nvrqdr/A7y3bg=
-----END PUBLIC KEY-----'
ensure_package_public_key() {
  [[ -s "$PACKAGE_PUBLIC_KEY" ]] && return 0
  local pem="${PACKAGE_PUBLIC_KEY_PEM:-$_EMBEDDED_PACKAGE_PUBLIC_KEY}"
  ( umask 022; printf '%s\n' "$pem" > "$PACKAGE_PUBLIC_KEY" ) \
    || die "cannot write the package signing key to $PACKAGE_PUBLIC_KEY — refusing to run without it."
  info "package signing key installed at $PACKAGE_PUBLIC_KEY (this box now requires signed channels)."
  logger -t suite366-update "package signing key installed at $PACKAGE_PUBLIC_KEY" 2>/dev/null || true
}
# Verify a detached Ed25519 signature with the key, or with the rotation key —
# or, when keys are named, with those and nothing else (the beta overlay).
verify_sig() { # verify_sig FILE SIGFILE [KEYFILE…]
  local f="$1" sig="$2" k; shift 2
  [[ $# -gt 0 ]] || set -- "$PACKAGE_PUBLIC_KEY" "$PACKAGE_PUBLIC_KEY_NEXT"
  for k in "$@"; do
    [[ -s "$k" ]] || continue
    openssl pkeyutl -verify -rawin -pubin -inkey "$k" -sigfile "$sig" -in "$f" >/dev/null 2>&1 && return 0
  done
  return 1
}
OFFLINE_DIR="$DATA_DIR/offline"
OFFLINE_PKG="$OFFLINE_DIR/pkg"
OFFLINE_SRC="$OFFLINE_DIR/source.json"

# Shared dir with the drive-app pod (hostPath). uid/gid 1001 = runAsUser of
# the drive-app container in the chart.
UPDATES_DIR="$DATA_DIR/updates"
STATE_JSON="$UPDATES_DIR/state.json"
APPLY_JSON="$UPDATES_DIR/apply.json"
POWER_JSON="$UPDATES_DIR/power.json"
HOST_JSON="$UPDATES_DIR/host.json"
BROWSER_EGRESS_JSON="$UPDATES_DIR/browser-egress.json"
CERTIFICATES_JSON="$UPDATES_DIR/certificates.json"
# The certificate authorities the customer added, apart from the box's own.
CLIENT_CA_FILE="$DATA_DIR/client-ca.pem"
APP_GID=1001
# Root-only working space, OUTSIDE the directory the pod can write. Every
# file root publishes into $UPDATES_DIR is produced here and then renamed into
# place: a rename replaces whatever sits at the destination — a symlink the pod
# planted included — where writing `$UPDATES_DIR/x.tmp` directly would have
# followed that symlink and overwritten any file on the host as root (the
# directory is root:1001 0770 without sticky bit, so the pod can create and
# rename entries in it). Reviewed 2026-10-13; nothing root-owned lives in the
# shared directory any more except what the app is meant to read.
PRIVATE_DIR="$DATA_DIR/.private"
# The request being carried out across the reboot. Written by `power
# shutdown|reboot`, closed by `power booted` on the next start. Root-only and
# out of the pod's reach (it used to sit in $UPDATES_DIR, where the pod could
# delete or replace it: migrated on first read).
POWER_PENDING="$PRIVATE_DIR/power-pending"
POWER_PENDING_LEGACY="$UPDATES_DIR/power-pending"
# Where the systemd units go; the self-test (tools/test-power.sh) points it at
# a temp dir.
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
NM_DISPATCHER_DIR="${NM_DISPATCHER_DIR:-/etc/NetworkManager/dispatcher.d}"

export KUBECONFIG="$KUBECONFIG_PATH"

c_b="\033[1m"; c_g="\033[32m"; c_y="\033[33m"; c_r="\033[31m"; c_0="\033[0m"
log()  { printf "${c_g}==>${c_0} ${c_b}%s${c_0}\n" "$*"; }
info() { printf "    %s\n" "$*"; }
warn() { printf "${c_y}!!  %s${c_0}\n" "$*"; }
die()  { printf "${c_r}xx  %s${c_0}\n" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
kc()   { k3s kubectl "$@"; }
now_utc() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# Minimal extractor for the FLAT channel.json (avoids a jq dependency — jq is
# not guaranteed on DGX OS). Reads JSON on stdin, prints the string value.
json_get() { # json_get KEY
  sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

# Escape a string for embedding in a JSON double-quoted value.
json_esc() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  # Any other control character (a trigger's content is the pod's to write)
  # would make the JSON unreadable for the app: dropped rather than escaped.
  printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037'
}
# What a manifest or a package may name. A version is dotted digits with an
# optional pre-release/build suffix; an image reference a registry path with
# an optional tag and digest; a pin a sha256. Anything else is refused before
# it reaches a `sed` that rewrites values.yaml or llm/.env with it.
# (One function per line would read better; the self-tests extract functions
# by their `name() {` … `}` lines, so they are written out in full.)
valid_version() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+){1,3}([-+][A-Za-z0-9.+-]+)?$ ]]
}
valid_image_ref() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9._-]+)?(@sha256:[0-9a-f]{64})?$ ]]
}
valid_sha256() {
  [[ -z "$1" || "$1" =~ ^[0-9a-f]{64}$ ]]
}
validate_target_fields() { # validate_target_fields WHAT CHART APP VLLM -> sets ${WHAT}_error on failure
  local what="$1" chart="$2" app="$3" vllm="$4" bad=""
  [[ -z "$chart" ]] || valid_version "$chart"  || bad="chart_version '$chart'"
  [[ -z "$app" ]]   || valid_version "$app"    || bad="${bad:+$bad, }app_version '$app'"
  [[ -z "$vllm" ]]  || valid_image_ref "$vllm" || bad="${bad:+$bad, }vllm_image '$vllm'"
  [[ -z "$bad" ]] && return 0
  printf -v "${what}_error" '%s' "refusing $what: malformed $bad"
  return 1
}

[[ "$(id -u)" == "0" ]] || die "Run as root (sudo)."

# --- App <-> host shared dir --------------------------------------------------
ensure_updates_dir() {
  mkdir -p "$UPDATES_DIR" "$PRIVATE_DIR"
  chown "root:$APP_GID" "$UPDATES_DIR"
  chmod 0770 "$UPDATES_DIR"
  chmod 0700 "$PRIVATE_DIR"
}
# A temp file in the root-only working space, for a file bound for $UPDATES_DIR.
private_tmp() { # private_tmp NAME -> path
  ensure_updates_dir
  mktemp "$PRIVATE_DIR/$1.XXXXXX"
}
# A published file is "there" only when it is a regular file root wrote: a
# symlink the pod planted under its name (seen on gb10-812nqm4, 2026-10-13:
# power.json -> /etc/hostname) passed `-f`, so the file was never rewritten and
# the app's page broke. Such an entry counts as absent and gets replaced.
published_ok() { # published_ok FILE
  [[ -f "$1" && ! -L "$1" && -O "$1" ]]   # -O: owned by us (root on the box)
}
# Publish a file for the pod: 0644, then renamed into place (never written in
# place, never chmod-ed in place — see PRIVATE_DIR).
publish_file() { # publish_file TMP DEST
  chmod 0644 "$1"; mv -f "$1" "$2"
}
# A trigger the pod dropped is only read when it is what the app writes: a
# regular file (not a symlink pointing root at /etc/shadow or the k3s token —
# its first 200 bytes used to land in power.json, world-readable), owned by the
# pod's uid or by root, and small. Anything else is logged and removed, so a
# .path unit does not re-fire on it for ever.
trigger_ok() { # trigger_ok FILE -> 0 readable, 1 refused (and removed)
  local f="$1" owner size
  [[ -e "$f" || -L "$f" ]] || return 1
  if [[ -L "$f" || ! -f "$f" ]]; then
    warn "trigger $(basename "$f") is not a regular file — ignored and removed."
    logger -t suite366-update "trigger $(basename "$f") refused: not a regular file" 2>/dev/null || true
    rm -f "$f"; return 1
  fi
  owner="$(stat -c %u "$f" 2>/dev/null || echo -1)"; size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
  if [[ "$owner" != "$APP_GID" && "$owner" != 0 ]] || (( size > 65536 )); then
    warn "trigger $(basename "$f") refused (owner uid $owner, $size bytes) — removed."
    logger -t suite366-update "trigger $(basename "$f") refused: owner $owner size $size" 2>/dev/null || true
    rm -f "$f"; return 1
  fi
  return 0
}

# Consume (log + delete) a trigger file dropped by the app, if present. The
# file content carries the requesting admin's email for the audit trail.
# Leaves the requester in TRIGGER_WHO (empty when there was no trigger: a
# manual run) for the callers that record it.
# TRIGGER_REFUSED=1 when a trigger was there but refused (not a plain file
# from the app): the caller must then do NOTHING — a refused request is not a
# request. Seen on gb10-812nqm4 on 2026-10-13: a symlinked reboot-requested
# was refused and removed, and the box rebooted anyway.
TRIGGER_WHO=""
TRIGGER_REFUSED=0
consume_trigger() { # consume_trigger FILENAME
  local f="$UPDATES_DIR/$1" who=""
  TRIGGER_WHO=""; TRIGGER_REFUSED=0
  [[ -e "$f" || -L "$f" ]] || return 0
  trigger_ok "$f" || { TRIGGER_REFUSED=1; return 0; }
  who="$(head -c 200 "$f" 2>/dev/null | tr -d '\r\n' || true)"
  rm -f "$f"
  TRIGGER_WHO="$who"
  info "trigger $1 consumed${who:+ (requested by: $who)}"
  logger -t suite366-update "$1 consumed${who:+ (by: $who)}" 2>/dev/null || true
}

# --- state.json / apply.json (read by the app UI) ----------------------------
write_state_json() { # write_state_json AVAILABLE(0|1)
  ensure_updates_dir
  local avail=false; [[ "$1" == "1" ]] && avail=true
  local reachable=false; [[ "${online_reachable:-0}" == "1" ]] && reachable=true
  local tmp; tmp="$(private_tmp state.json)"
  # schema 2 adds `source` + `sources` (online / usb). Readers tolerating only
  # schema 1 keep working: every field they know is unchanged and still carries
  # the RESOLVED best-of-both target, not just the online one.
  cat > "$tmp" <<EOF
{
  "schema": 2,
  "channel": "$(json_esc "${channel:-}")",
  "checked_at": "$(now_utc)",
  "update_available": $avail,
  "summary": "$(json_esc "${summary_line:-}")",
  "values_behind": $( [[ "${values_diff:-0}" == 1 ]] && printf true || printf false ),
  "notes": "$(json_esc "${notes:-}")",
  "source": "$(json_esc "${UPDATE_SOURCE:-none}")",
  "current": {
    "chart": "$(json_esc "${cur_chart:-}")",
    "app": "$(json_esc "${cur_app:-}")",
    "vllm": "$(json_esc "${cur_vllm:-}")",
    "host_layer": "$(json_esc "${cur_host:-}")"
  },
  "target": {
    "chart": "$(json_esc "${want_chart:-}")",
    "app": "$(json_esc "${want_app:-}")",
    "vllm": "$(json_esc "${want_vllm:-}")",
    "host_layer": "$(json_esc "${want_host:-}")"
  },
  "sources": {
    "online": {
      "reachable": $reachable,
      "error": "$(json_esc "${online_error:-}")",
      "chart": "$(json_esc "${online_chart:-}")",
      "app": "$(json_esc "${online_app:-}")",
      "vllm": "$(json_esc "${online_vllm:-}")"
    },
    "usb": {
      "status": "$(json_esc "${usb_status:-none}")",
      "error": "$(json_esc "${usb_error:-}")",
      "label": "$(json_esc "${usb_label:-}")",
      "chart": "$(json_esc "${usb_chart:-}")",
      "app": "$(json_esc "${usb_app:-}")",
      "vllm": "$(json_esc "${usb_vllm:-}")",
      "verified_at": "$(json_esc "${usb_verified_at:-}")"
    }
  }
}
EOF
  publish_file "$tmp" "$STATE_JSON"
}

APPLY_STARTED_AT=""
# The plan of an apply, for the app's progress bar (apply.json schema 2): the
# steps this run goes through, decided once from the diffs, and where it
# stands. Three parallel arrays: ids, English labels (what an app older than a
# step shows for it — the app translates the ids it knows), states
# (pending | running | done | warning | skipped | error).
APPLY_STEP_IDS=(); APPLY_STEP_LABELS=(); APPLY_STEP_STATES=()
APPLY_STEP=""; APPLY_STEP_STARTED_AT=""; APPLY_STEP_WARNED=0; APPLY_MESSAGE=""
apply_step_label() { # apply_step_label ID -> English label
  case "$1" in
    images)  printf 'Loading the package images' ;;
    prepare) printf 'Preparing' ;;
    app)     printf 'Updating the application' ;;
    health)  printf 'Starting the services' ;;
    llm)     printf 'Updating the AI engine' ;;
    finish)  printf 'Finishing' ;;
    *)       printf '%s' "$1" ;;
  esac
}
apply_plan() { # apply_plan ID… — the steps of this run, all pending
  local id
  APPLY_STEP_IDS=(); APPLY_STEP_LABELS=(); APPLY_STEP_STATES=()
  APPLY_STEP=""; APPLY_STEP_STARTED_AT=""; APPLY_STEP_WARNED=0
  for id in "$@"; do
    APPLY_STEP_IDS+=("$id"); APPLY_STEP_LABELS+=("$(apply_step_label "$id")"); APPLY_STEP_STATES+=(pending)
  done
}
# What the diffs say this apply will do. `images` only from a USB package (the
# archives are loaded before anything else), `app` only when the release rolls,
# `llm` only when the vLLM host side moves.
apply_plan_from_diffs() {
  local ids=()
  if [[ "${UPDATE_SOURCE:-none}" == "usb" ]]; then ids+=(images); fi
  ids+=(prepare)
  if [[ "${chart_diff:-0}" == 1 || "${app_diff:-0}" == 1 || "${values_diff:-0}" == 1 ]]; then ids+=(app); fi
  ids+=(health)
  if [[ "${host_diff:-0}" == 1 || "${vllm_diff:-0}" == 1 ]]; then ids+=(llm); fi
  ids+=(finish)
  apply_plan "${ids[@]}"
}
# The step in progress did what it had to, with something an operator should
# look at (a deployment not Available, a convergence that reported errors): it
# closes as `warning`, not `done`. The update itself goes on.
apply_step_warn() { APPLY_STEP_WARNED=1; }
apply_step_close() { # apply_step_close [STATE] — the running step ends (done, or warning when it was flagged)
  local i state="${1:-done}"
  if [[ "$state" == "done" && "$APPLY_STEP_WARNED" == 1 ]]; then state=warning; fi
  for i in "${!APPLY_STEP_IDS[@]}"; do
    if [[ "${APPLY_STEP_STATES[$i]}" == running ]]; then APPLY_STEP_STATES[i]="$state"; fi
  done
  APPLY_STEP=""; APPLY_STEP_STARTED_AT=""; APPLY_STEP_WARNED=0
}
# The run enters a step: the one that was running is closed, the planned ones
# it passed over are `skipped` (the host layer that could not be fetched leaves
# nothing to converge). A step the plan did not have — the diffs said it would
# not be needed, the run found otherwise — is inserted where the run stands,
# never after the steps still to come.
apply_step() { # apply_step ID
  local id="$1" i at=-1
  apply_step_close
  for i in "${!APPLY_STEP_IDS[@]}"; do
    if [[ "${APPLY_STEP_IDS[$i]}" == "$id" ]]; then at=$i; fi
  done
  if (( at < 0 )); then
    at=${#APPLY_STEP_IDS[@]}
    for i in "${!APPLY_STEP_IDS[@]}"; do
      if [[ "${APPLY_STEP_STATES[$i]}" == pending ]]; then at=$i; break; fi
    done
    APPLY_STEP_IDS=("${APPLY_STEP_IDS[@]:0:at}" "$id" "${APPLY_STEP_IDS[@]:at}")
    APPLY_STEP_LABELS=("${APPLY_STEP_LABELS[@]:0:at}" "$(apply_step_label "$id")" "${APPLY_STEP_LABELS[@]:at}")
    APPLY_STEP_STATES=("${APPLY_STEP_STATES[@]:0:at}" pending "${APPLY_STEP_STATES[@]:at}")
  fi
  for i in "${!APPLY_STEP_IDS[@]}"; do
    if (( i < at )) && [[ "${APPLY_STEP_STATES[$i]}" == pending ]]; then APPLY_STEP_STATES[i]=skipped; fi
  done
  APPLY_STEP_STATES[at]=running
  APPLY_STEP="$id"; APPLY_STEP_STARTED_AT="$(now_utc)"
  write_apply_json running "$APPLY_MESSAGE"
}
write_apply_json() { # write_apply_json STATUS MESSAGE
  ensure_updates_dir
  local status="$1" message="$2" finished="" steps="" i
  APPLY_MESSAGE="$message"
  case "$status" in
    success)
      finished="$(now_utc)"; apply_step_close
      for i in "${!APPLY_STEP_IDS[@]}"; do
        if [[ "${APPLY_STEP_STATES[$i]}" == pending ]]; then APPLY_STEP_STATES[i]=skipped; fi
      done ;;
    error) finished="$(now_utc)"; apply_step_close error ;;
  esac
  for i in "${!APPLY_STEP_IDS[@]}"; do
    steps+="${steps:+,}
    {\"id\": \"$(json_esc "${APPLY_STEP_IDS[$i]}")\", \"label\": \"$(json_esc "${APPLY_STEP_LABELS[$i]}")\", \"status\": \"$(json_esc "${APPLY_STEP_STATES[$i]}")\"}"
  done
  local tmp; tmp="$(private_tmp apply.json)"
  cat > "$tmp" <<EOF
{
  "schema": 2,
  "status": "$(json_esc "$status")",
  "message": "$(json_esc "$message")",
  "started_at": "$(json_esc "${APPLY_STARTED_AT:-}")",
  "finished_at": "$(json_esc "$finished")",
  "updated_at": "$(now_utc)",
  "step": "$(json_esc "$APPLY_STEP")",
  "step_started_at": "$(json_esc "$APPLY_STEP_STARTED_AT")",
  "steps": [$steps${steps:+
  }]
}
EOF
  publish_file "$tmp" "$APPLY_JSON"
}

# --- power.json (read by the app UI) --------------------------------------------
# status: idle | shutting_down | rebooting. `last` is the most recent request:
# who asked, when, and when the box was back (empty while it is going down,
# or for ever after a shutdown nobody followed with a boot). `null` on a box
# that never had one.
write_power_json() { # write_power_json STATUS [ACTION REQUESTED_BY REQUESTED_AT COMPLETED_AT]
  ensure_updates_dir
  local status="$1" last="null" tmp; tmp="$(private_tmp power.json)"
  if [[ -n "${2:-}" ]]; then
    last="$(printf '{"action": "%s", "requested_by": "%s", "requested_at": "%s", "completed_at": "%s"}' \
      "$(json_esc "$2")" "$(json_esc "${3:-}")" "$(json_esc "${4:-}")" "$(json_esc "${5:-}")")"
  fi
  # printf, not a heredoc: the self-test extracts this function by its closing
  # brace, and a JSON `}` at column 0 inside a heredoc would end it early.
  printf '{\n  "schema": 1,\n  "status": "%s",\n  "last": %s,\n  "updated_at": "%s"\n}\n' \
    "$(json_esc "$status")" "$last" "$(now_utc)" > "$tmp"
  publish_file "$tmp" "$POWER_JSON"
}

# An apply that the restart of the box cut short left apply.json on "running":
# the app then shows an update in progress for ever, refuses to power the box
# off ("an update is being applied") and the agents' browser answers "busy" to
# every request. Same failure as the model switch of promaxgb10-6452
# (2026-11-25), one file over. Run at every boot by `power booted`: a "running"
# written BEFORE this boot cannot be running. The date test matters —
# install-units starts that unit in the middle of an apply on a box that never
# had it, and that apply is very much alive.
apply_interrupted_by_restart() {
  published_ok "$APPLY_JSON" && grep -q '"status": *"running"' "$APPLY_JSON" 2>/dev/null || return 0
  local written boot
  written="$(stat -c %Y "$APPLY_JSON" 2>/dev/null || echo 0)"
  boot="$(awk '$1 == "btime" { print $2 }' "${PROC_STAT:-/proc/stat}" 2>/dev/null)"
  [[ "$boot" =~ ^[0-9]+$ ]] || return 0
  (( written < boot )) || return 0
  APPLY_STARTED_AT="$(json_get started_at < "$APPLY_JSON" 2>/dev/null || true)"
  write_apply_json error "the update was interrupted by a restart of the box before its end — run it again"
  warn "apply.json said \"running\" from before this boot — marked as interrupted."
  logger -t suite366-update "apply: interrupted by a restart, marked as error" 2>/dev/null || true
}

# --- power: shut the box down or reboot it, from the app or by hand ----------
# Orderly: `systemctl poweroff|reboot` stops k3s and suite366-vllm.service (its
# ExecStop is a compose down) before the kernel goes. `--no-block` so the
# one-shot service that called us returns before systemd takes it down with
# everything else. The trigger is consumed BEFORE anything else: a request
# that fails must not replay at the next boot through the .path unit.
do_power() { # do_power shutdown | reboot | booted
  local action="$1" who="" when="" status="" cmd=""
  case "$action" in
    shutdown) status=shutting_down; cmd=poweroff ;;
    reboot)   status=rebooting;     cmd=reboot ;;
    booted)
      # What the app shows as "back since …". A boot with nothing pending (a
      # power cut, a manual reboot, the first install) leaves the record of
      # the last request alone; it only seeds the file when there is none —
      # its presence is the app's signal that this host takes power requests.
      ensure_updates_dir
      apply_interrupted_by_restart
      # A box that rebooted on the previous updater left its record in the
      # shared directory: take it from there once, as long as it is a plain file.
      if [[ ! -f "$POWER_PENDING" && -f "$POWER_PENDING_LEGACY" && ! -L "$POWER_PENDING_LEGACY" ]]; then
        mv -f "$POWER_PENDING_LEGACY" "$POWER_PENDING" 2>/dev/null || true
      fi
      rm -f "$POWER_PENDING_LEGACY"
      if [[ -f "$POWER_PENDING" ]]; then
        { IFS= read -r action; IFS= read -r who; IFS= read -r when; } < "$POWER_PENDING" || true
        rm -f "$POWER_PENDING"
        write_power_json idle "${action:-reboot}" "$who" "$when" "$(now_utc)"
        info "power: back after the $action requested by ${who:-the operator} at $when"
        logger -t suite366-update "power: back after $action${who:+ (by: $who)}" 2>/dev/null || true
      elif ! published_ok "$POWER_JSON"; then
        write_power_json idle
      fi
      return 0 ;;
    *) die "power: unknown action '$action' (use: shutdown | reboot | booted)." ;;
  esac
  consume_trigger "$action-requested"
  if [[ "$TRIGGER_REFUSED" == 1 ]]; then
    warn "power: the $action request was refused (see above) — nothing done."
    return 0
  fi
  who="$TRIGGER_WHO"; when="$(now_utc)"
  ensure_updates_dir
  ( umask 077; printf '%s\n%s\n%s\n' "$action" "$who" "$when" > "$POWER_PENDING" )
  write_power_json "$status" "$action" "$who" "$when" ""
  log "Power: $action requested by ${who:-the operator} — stopping the services, then the machine"
  logger -t suite366-update "power: $action${who:+ (by: $who)}" 2>/dev/null || true
  systemctl --no-block "$cmd" || die "systemctl $cmd failed."
}

# --- host.json: where the box is on the network (read by the app UI) ----------
# The app runs in a pod on 10.42.x and knows nothing of the host's LAN; the
# admin who wants to reach the box by IP (a .local name that does not resolve,
# a DNS still to be set up, a laptop plugged straight into it) has nowhere to
# read it. So the host says it: the interface the default route leaves by
# first, then every other physical interface with a global address — never the
# plumbing (suite0, docker, cni, flannel, tailscale, veth, WireGuard). The
# internal IP (suite0) is listed apart: it is where vLLM listens, not a LAN
# address. Offline (no default route) every interface still gets listed, so
# the answer is never empty on a box someone plugged a laptop into.
host_lan_interfaces() { # -> one "ifname\tv4 v4…\tv6 v6…" line per LAN interface, default-route one first
  local def; def="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')"
  ip -j addr show 2>/dev/null | python3 -c '
import json, re, sys
skip = re.compile(r"^(lo|suite0|docker|br-|cni|flannel|veth|tailscale|wg|scriptor|virbr|lxc|kube|tun|tap)")
first = sys.argv[1]
rows = []
for i in json.load(sys.stdin):
    n = i.get("ifname", "")
    if skip.match(n): continue
    v4 = [a["local"] for a in i.get("addr_info", []) if a.get("family") == "inet" and a.get("scope") == "global"]
    v6 = [a["local"] for a in i.get("addr_info", []) if a.get("family") == "inet6" and a.get("scope") == "global"]
    if not v4 and not v6: continue
    rows.append((0 if n == first else 1, n, " ".join(v4), " ".join(v6)))
for _, n, v4, v6 in sorted(rows):
    print(n + "\t" + v4 + "\t" + v6)
' "${def:-}"
}
write_host_json() {
  ensure_updates_dir
  local tmp suite_ip rows="" ifname v4 v6 first=1
  tmp="$(private_tmp host.json)"
  suite_ip="$(ip -4 addr show dev suite0 2>/dev/null | awk '/inet /{sub("/.*","",$2); print $2; exit}')"
  while IFS=$'\t' read -r ifname v4 v6; do
    [[ -n "$ifname" ]] || continue
    [[ "$first" == 1 ]] || rows+=","
    first=0
    rows+="$(printf '{"name": "%s", "ipv4": [%s], "ipv6": [%s]}' "$(json_esc "$ifname")" \
      "$(printf '%s' "$v4" | awk '{for(i=1;i<=NF;i++) printf "%s\"%s\"", (i>1?", ":""), $i}')" \
      "$(printf '%s' "$v6" | awk '{for(i=1;i<=NF;i++) printf "%s\"%s\"", (i>1?", ":""), $i}')")"
  done < <(host_lan_interfaces)
  # printf, not a heredoc: the self-test extracts this function by its closing brace.
  printf '{\n  "schema": 1,\n  "hostname": "%s",\n  "interfaces": [%s],\n  "internal_ip": "%s",\n  "updated_at": "%s"\n}\n' \
    "$(json_esc "$(hostname 2>/dev/null || true)")" "$rows" "$(json_esc "$suite_ip")" "$(now_utc)" > "$tmp"
  publish_file "$tmp" "$HOST_JSON"
}
do_host_facts() {
  write_host_json
  info "host facts published ($(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(", ".join(a for i in d["interfaces"] for a in i["ipv4"]) or "no LAN address")' "$HOST_JSON" 2>/dev/null || true))."
}

# --- browser-egress: intranet sites for the agents' browser (from the app) ------
# The agents' browser leaves through its egress proxy only, and the proxy
# refuses every private address: on a box with no Internet it reaches nothing.
# An appliance administrator lists the intranet sites it may open (Appliance →
# Agents' browser): the app drops `browser-egress-requested` in $UPDATES_DIR,
# the .path unit runs `update.sh browser-egress consume-trigger`, and what is
# accepted lands IN PLACE in values.yaml, in the three keys this command owns:
#   browser.egress.allowHosts     the proxy's pinned entries (host=CIDR|CIDR,
#                                 *.suffix=CIDR, bare CIDR)
#   browser.egress.intranetCidrs  the networks the egress NetworkPolicy opens
#   browser.egress.denyCidrs      THIS BOX's own addresses inside those networks
# The pod is not trusted: the request is revalidated here, from scratch, and
# only this side's verdict counts.
#   - private IPv4 only (RFC 1918), /8 at the widest, never IPv6 (the chart's
#     NetworkPolicy is IPv4);
#   - never the cluster: nothing that overlaps browser.egress.neverCidrs, the
#     pod and Service ranges or the node's address;
#   - never the box: its own addresses and the networks of its local bridges
#     (docker0, where the vLLM containers live) go to denyCidrs, so opening the
#     LAN the box sits on does not hand the browser the instance itself seen
#     from the LAN side. denyCidrs and not neverCidrs: the proxy refuses to
#     start when an allowed network overlaps a "never" one, and the open LAN
#     contains the box.
# A refusal is written to browser-egress.json with a code and the rank of the
# entry, never the offending value (the file is world-readable).
BROWSER_EGRESS_MIN_CHART="${BROWSER_EGRESS_MIN_CHART:-0.12.0}"
BROWSER_EGRESS_LOCK="$PRIVATE_DIR/browser-egress.lock"
# Exit status of `refresh` when the box is busy: the refresh unit retries on it.
BROWSER_EGRESS_BUSY_RC=75

# The whole policy, in one place and in Python (ipaddress): what is accepted,
# what the box reserves, how values.yaml is rewritten, what the app is told.
#   plan VALUES [REQUEST]   validate REQUEST (or, without one, the entries
#                           values.yaml already holds), recompute the three
#                           keys and rewrite them when they differ. Prints six
#                           lines: ok(0|1) changed(0|1) code entry message who.
#   state VALUES OUT PREV [STATUS CODE ENTRY MESSAGE WHO]
#                           write the app's state file to OUT; without a status
#                           the `apply` record of PREV is kept. Exit 3 when the
#                           box cannot take requests (no browser.egress block).
#   show VALUES             the entries, one per line, for the operator.
browser_egress_tool() { # browser_egress_tool plan|state|show ARGS…
  IP_ADDR_JSON="$(ip -j addr show 2>/dev/null || echo '[]')" \
  K3S_CONFIG="${K3S_CONFIG:-/etc/rancher/k3s/config.yaml}" \
  NOW_UTC="$(now_utc)" \
  python3 - "$@" <<'PY'
import ipaddress, json, os, re, sys

MAX_ENTRIES = 32
MAX_CIDRS = 8
MAX_REQUEST_BYTES = 65536
PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
# Interfaces whose whole network is the box's own: bridges to local containers.
LOCAL_BRIDGE = re.compile(r"^(docker|br-|virbr|lxc|veth|tun|tap)")
LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
HOST_RE = re.compile(r"^(?:\*\.)?" + LABEL + r"(?:\." + LABEL + r")*$")
CIDR_RE = re.compile(r"^(?:(?:0|[1-9][0-9]{0,2})\.){3}(?:0|[1-9][0-9]{0,2})/(?:0|[1-9][0-9]?)$")
KEYS = ("allowHosts", "intranetCidrs", "denyCidrs")


class Refused(Exception):
    def __init__(self, code, message, entry=0):
        Exception.__init__(self, message)
        self.code, self.message, self.entry = code, message, entry


# --- values.yaml, line by line: no YAML library is guaranteed on the box --------
def read_lines(path):
    lines = open(path, encoding="utf-8").read().split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def block(lines, start, indent):
    """End (exclusive) of the mapping opened on line `start`, whose key sits at `indent`."""
    j = start + 1
    last = start + 1
    while j < len(lines):
        l = lines[j]
        if l.strip() == "" or l.lstrip().startswith("#"):
            j += 1
            continue
        if len(l) - len(l.lstrip(" ")) <= indent:
            break
        j += 1
        last = j
    return last


def find_key(lines, start, end, indent, key):
    pat = re.compile(r"^" + " " * indent + re.escape(key) + r":(\s|$)")
    for i in range(start, end):
        if pat.match(lines[i]):
            return i
    return None


def scalar(line):
    """The value of a `key: value` line: quotes and a trailing comment removed."""
    m = re.match(r'^\s*[A-Za-z]+:\s*(?:"([^"]*)"|\'([^\']*)\'|([^#]*?))\s*(?:#.*)?$', line)
    if not m:
        return ""
    return next((g for g in m.groups() if g is not None), "").strip()


class Values:
    def __init__(self, path):
        self.path = path
        self.lines = read_lines(path)
        self.text = "\n".join(self.lines) + "\n"
        self.browser = find_key(self.lines, 0, len(self.lines), 0, "browser")
        self.enabled = False
        self.egress = None
        if self.browser is None:
            return
        bend = block(self.lines, self.browser, 0)
        en = find_key(self.lines, self.browser + 1, bend, 2, "enabled")
        self.enabled = en is not None and scalar(self.lines[en]) == "true"
        self.egress = find_key(self.lines, self.browser + 1, bend, 2, "egress")

    def egress_end(self):
        return block(self.lines, self.egress, 2)

    def get(self, key):
        """A scalar under browser.egress, or None when the key (or the block) is absent."""
        if self.egress is None:
            return None
        i = find_key(self.lines, self.egress + 1, self.egress_end(), 4, key)
        return None if i is None else scalar(self.lines[i])

    def get_list(self, key):
        """A list under browser.egress, written inline ([a, b]) or as a block."""
        if self.egress is None:
            return None
        i = find_key(self.lines, self.egress + 1, self.egress_end(), 4, key)
        if i is None:
            return None
        inline = re.match(r"^\s*[A-Za-z]+:\s*\[(.*)\]\s*(?:#.*)?$", self.lines[i])
        if inline:
            items = inline.group(1).split(",")
        else:
            items = [re.sub(r"^\s*-\s*", "", l) for l in self.lines[i + 1:block(self.lines, i, 4)]
                     if re.match(r"^\s*-\s", l)]
        return [x for x in (re.sub(r"\s*#.*$", "", it).strip().strip("\"'") for it in items) if x]

    def set(self, key, rendered):
        """Replace `    key: …` (and whatever hangs under it), or add it to the block."""
        line = "    " + key + ": " + rendered
        i = find_key(self.lines, self.egress + 1, self.egress_end(), 4, key)
        if i is None:
            at = self.egress_end()
            self.lines[at:at] = [line]
        else:
            self.lines[i:block(self.lines, i, 4)] = [line]

    def save(self):
        new = "\n".join(self.lines) + "\n"
        if new == self.text:
            return False
        tmp = self.path + ".browser-egress.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(new)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)
        return True


# --- what the box keeps for itself ----------------------------------------------
def distinct(nets):
    """Sorted, without duplicates or networks another one already holds. Siblings are
    NOT merged (two /16 stay two /16): what is written is what the admin typed."""
    out = []
    for n in sorted(set(nets), key=lambda n: (n.prefixlen, n)):
        if not any(n.subnet_of(o) for o in out):
            out.append(n)
    return sorted(out)


def v4_networks(text):
    out = []
    for part in (text or "").split(","):
        part = part.strip()
        if not part or ":" in part:
            continue
        try:
            out.append(ipaddress.ip_network(part, strict=False))
        except ValueError:
            pass
    return out


def host_addresses():
    try:
        data = json.loads(os.environ.get("IP_ADDR_JSON") or "[]")
    except ValueError:
        data = []
    rows = []
    for iface in data if isinstance(data, list) else []:
        name = str(iface.get("ifname", ""))
        for a in iface.get("addr_info", []) or []:
            if a.get("family") != "inet":
                continue
            try:
                addr = ipaddress.ip_address(a.get("local", ""))
                plen = int(a.get("prefixlen", 32))
                net = ipaddress.ip_network("%s/%d" % (addr, plen), strict=False)
            except (ValueError, TypeError):
                continue
            rows.append((name, addr, net))
    return rows


def reserved_networks(values):
    """Never openable: browser.egress.neverCidrs, the cluster's ranges, the node."""
    out = v4_networks(values.get("neverCidrs"))
    cluster = {"cluster-cidr": "10.42.0.0/16", "service-cidr": "10.43.0.0/16"}
    node_ip = ""
    try:
        for l in open(os.environ.get("K3S_CONFIG", ""), encoding="utf-8"):
            m = re.match(r'^(node-ip|cluster-cidr|service-cidr):\s*"?([0-9a-fA-F.:/,]+)"?\s*$', l)
            if not m:
                continue
            if m.group(1) == "node-ip":
                node_ip = m.group(2)
            else:
                cluster[m.group(1)] = m.group(2)
    except OSError:
        pass
    for text in cluster.values():
        out.extend(v4_networks(text))
    if node_ip:
        out.extend(v4_networks(node_ip.split(",")[0] + "/32"))
    for name, addr, _net in host_addresses():
        if name in ("suite0", "cni0") or name.startswith("flannel"):
            out.append(ipaddress.ip_network("%s/32" % addr))
    return distinct(out)


def box_networks(reserved):
    """The box itself, as far as a private network could cover it."""
    out = []
    for name, addr, net in host_addresses():
        mine = net if LOCAL_BRIDGE.match(name) else ipaddress.ip_network("%s/32" % addr)
        if not any(mine.subnet_of(p) for p in PRIVATE):
            continue
        if any(mine.subnet_of(r) for r in reserved):
            continue
        out.append(mine)
    return distinct(out)


# --- the entries ------------------------------------------------------------------
def parse_host(raw, rank):
    host = raw.strip().lower().rstrip(".")
    bare = host[2:] if host.startswith("*.") else host
    last = bare.rsplit(".", 1)[-1]
    # A last label that reads as a number (digits, or 0x…) makes the whole name
    # an IPv4 address to the proxy's URL parser, which then refuses to start.
    if (len(host) > 253 or not HOST_RE.match(host) or last.isdigit() or re.match(r"^0x[0-9a-f]*$", last)
            or bare == "localhost" or bare.endswith(".localhost")):
        raise Refused("invalid_host", "entry %d: not a host name (RFC 1123, or *.suffix)" % rank, rank)
    for label in bare.split("."):
        if label.startswith("xn--"):
            try:
                label[4:].encode("ascii").decode("punycode")
            except (UnicodeError, ValueError):
                raise Refused("invalid_host", "entry %d: not a host name (invalid internationalised label)" % rank, rank)
    return host


def parse_cidr(raw, rank, reserved, box):
    text = raw.strip()
    if not CIDR_RE.match(text):
        raise Refused("invalid_cidr", "entry %d: not an IPv4 network (a.b.c.d/prefix)" % rank, rank)
    try:
        net = ipaddress.ip_network(text, strict=False)
    except ValueError:
        raise Refused("invalid_cidr", "entry %d: not an IPv4 network (a.b.c.d/prefix)" % rank, rank)
    if net.prefixlen < 8:
        raise Refused("cidr_too_wide", "entry %d: a network wider than /8 is refused" % rank, rank)
    if not any(net.subnet_of(p) for p in PRIVATE):
        raise Refused("cidr_not_private", "entry %d: only private networks (RFC 1918) can be opened" % rank, rank)
    if any(net.overlaps(r) for r in reserved):
        raise Refused("cidr_reserved", "entry %d: the network overlaps the box's own ranges (cluster or node)" % rank, rank)
    if box is not None and any(net.subnet_of(b) for b in box):
        raise Refused("cidr_reserved", "entry %d: the network is the box itself" % rank, rank)
    return net


def canonical(raw_entries, reserved, box):
    """[(host or "", [network, …])] — hosts merged, one bare network per entry."""
    hosts, order, bare = {}, [], []
    for rank, e in enumerate(raw_entries, 1):
        if not isinstance(e, dict) or set(e) - {"host", "cidrs"}:
            raise Refused("invalid_request", "entry %d: unexpected shape" % rank, rank)
        host, cidrs = e.get("host"), e.get("cidrs")
        if host is not None and not isinstance(host, str):
            raise Refused("invalid_host", "entry %d: not a host name" % rank, rank)
        if not isinstance(cidrs, list) or not cidrs or not all(isinstance(c, str) for c in cidrs):
            raise Refused("invalid_cidr", "entry %d: at least one network is required" % rank, rank)
        if len(cidrs) > MAX_CIDRS:
            raise Refused("invalid_cidr", "entry %d: more than %d networks" % (rank, MAX_CIDRS), rank)
        nets = [parse_cidr(c, rank, reserved, box) for c in cidrs]
        if host is None or host.strip() == "":
            bare.extend(nets)
            continue
        name = parse_host(host, rank)
        if name not in hosts:
            hosts[name] = []
            order.append(name)
        hosts[name].extend(nets)
    out = [(name, sorted(set(hosts[name]))) for name in order]
    seen = set()
    for net in bare:
        if net not in seen:
            seen.add(net)
            out.append(("", [net]))
    if len(out) > MAX_ENTRIES:
        raise Refused("too_many_entries", "more than %d entries" % MAX_ENTRIES)
    return out


def entries_of_allow_hosts(text):
    """browser.egress.allowHosts -> the request shape, unvalidated."""
    out = []
    for part in (text or "").split(","):
        part = part.strip()
        if not part:
            continue
        if "=" in part:
            host, cidrs = part.split("=", 1)
            out.append({"host": host.strip(), "cidrs": [c.strip() for c in cidrs.split("|") if c.strip()]})
        else:
            out.append({"cidrs": [part]})
    return out


def read_request(path):
    try:
        raw = open(path, "rb").read(MAX_REQUEST_BYTES + 1)
    except OSError:
        raise Refused("invalid_request", "the request could not be read")
    if len(raw) > MAX_REQUEST_BYTES:
        raise Refused("invalid_request", "the request is too large")
    try:
        data = json.loads(raw.decode("utf-8"))
    except ValueError:
        raise Refused("invalid_request", "the request is not JSON")
    if not isinstance(data, dict) or data.get("schema") != 1 or isinstance(data.get("schema"), bool):
        raise Refused("invalid_request", "unknown request schema")
    if not isinstance(data.get("entries"), list):
        raise Refused("invalid_request", "the request has no list of entries")
    if len(data["entries"]) > MAX_ENTRIES:
        raise Refused("too_many_entries", "more than %d entries" % MAX_ENTRIES)
    return data


def who_of(data):
    who = data.get("requested_by") if isinstance(data, dict) else ""
    who = who if isinstance(who, str) else ""
    return re.sub(r"[^\x20-\x7e]", "", who)[:200]


def as_json(entries):
    out = []
    for host, nets in entries:
        e = {"host": host} if host else {}
        e["cidrs"] = [str(n) for n in nets]
        out.append(e)
    return out


# --- plan ---------------------------------------------------------------------------
def plan(values_path, request_path):
    who = ""
    try:
        values = Values(values_path)
        if values.browser is None or not values.enabled:
            raise Refused("browser_disabled", "the agents' browser is not enabled on this box")
        if values.egress is None or not values.get("neverCidrs"):
            raise Refused("chart_too_old", "values.yaml has no browser.egress block yet: apply the pending update first")
        reserved = reserved_networks(values)
        box = box_networks(reserved)
        if request_path:
            data = read_request(request_path)
            who = who_of(data)
            entries = canonical(data["entries"], reserved, box)
        else:
            # A refresh: the entries already in place. An address the box took
            # since (DHCP) may now sit inside one of them; it is denied below,
            # not refused.
            entries = canonical(entries_of_allow_hosts(values.get("allowHosts")), reserved, None)
        allow = ",".join((host + "=" + "|".join(str(n) for n in nets)) if host else str(nets[0])
                         for host, nets in entries)
        intranet = distinct(n for _h, nets in entries for n in nets)
        deny = [b for b in box if any(b.overlaps(n) for n in intranet)]
        want = {
            "allowHosts": '"' + allow + '"',
            "intranetCidrs": "[" + ", ".join('"%s"' % n for n in intranet) + "]",
            "denyCidrs": '"' + ",".join(str(n) for n in deny) + '"',
        }
        # An absent key and an empty one are the same thing to the chart.
        same = ((values.get("allowHosts") or "") == allow
                and (values.get_list("intranetCidrs") or []) == [str(n) for n in intranet]
                and (values.get("denyCidrs") or "") == ",".join(str(n) for n in deny))
        changed = False
        if not same:
            for key in KEYS:
                values.set(key, want[key])
            changed = values.save()
        print("1\n%d\n\n0\n%d entr%s\n%s" % (1 if changed else 0, len(entries), "y" if len(entries) == 1 else "ies", who))
    except Refused as r:
        print("0\n0\n%s\n%d\n%s\n%s" % (r.code, r.entry, r.message, who))
    return 0


# --- state --------------------------------------------------------------------------
def state(values_path, out_path, prev_path, result):
    values = Values(values_path)
    if values.browser is None or not values.enabled or values.egress is None or not values.get("neverCidrs"):
        return 3
    reserved = reserved_networks(values)
    now = os.environ.get("NOW_UTC", "")
    apply = {"status": "idle", "code": "", "entry": 0, "message": "", "requested_by": "", "updated_at": now}
    if result:
        status, code, entry, message, who = (result + ["", "", "", ""])[:5]
        apply = {"status": status, "code": code, "entry": int(entry or 0), "message": message,
                 "requested_by": who, "updated_at": now}
    elif prev_path:
        try:
            prev = json.load(open(prev_path, encoding="utf-8")).get("apply")
            if isinstance(prev, dict) and isinstance(prev.get("status"), str):
                apply = prev
        except (OSError, ValueError, AttributeError):
            pass
    doc = {
        "schema": 1,
        "entries": entries_of_allow_hosts(values.get("allowHosts")),
        "box_addresses": [str(n) for n in box_networks(reserved)],
        "reserved_cidrs": [str(n) for n in reserved],
        "apply": apply,
        "updated_at": now,
    }
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(json.dumps(doc, indent=2) + "\n")
    return 0


def show(values_path):
    values = Values(values_path)
    entries = entries_of_allow_hosts(values.get("allowHosts"))
    for e in entries:
        print("%-40s %s" % (e.get("host") or "(any name, or by address)", " ".join(e["cidrs"])))
    if not entries:
        print("no intranet site is open to the agents' browser.")
    return 0


cmd, args = sys.argv[1], sys.argv[2:]
if cmd == "plan":
    sys.exit(plan(args[0], args[1] if len(args) > 1 else ""))
if cmd == "state":
    sys.exit(state(args[0], args[1], args[2], args[3:]))
if cmd == "show":
    sys.exit(show(args[0]))
sys.exit(2)
PY
}

# browser-egress.json, the app's side of the bridge. Its PRESENCE is the app's
# cue that this host takes requests (the page does not exist without it), so it
# is only published on a box that can honour one — the agents' browser on and
# the browser.egress block converged into values.yaml — and withdrawn otherwise.
write_browser_egress_json() { # write_browser_egress_json [STATUS CODE ENTRY MESSAGE WHO] — no argument keeps the last result
  have python3 || return 0
  [[ -f "$DATA_DIR/values.yaml" ]] || return 0
  ensure_updates_dir
  local tmp prev="" rc=0
  tmp="$(private_tmp browser-egress.json)"
  if published_ok "$BROWSER_EGRESS_JSON"; then prev="$BROWSER_EGRESS_JSON"; fi
  browser_egress_tool state "$DATA_DIR/values.yaml" "$tmp" "$prev" "$@" || rc=$?
  if [[ "$rc" == 0 && -s "$tmp" ]]; then
    publish_file "$tmp" "$BROWSER_EGRESS_JSON"
    return 0
  fi
  rm -f "$tmp"
  if [[ "$rc" == 3 ]]; then
    rm -f "$BROWSER_EGRESS_JSON"
  else
    warn "browser-egress: the state file could not be written."
  fi
  return 0
}

# The deployed chart, rebuilt from Helm's own release record (the Secret that
# makes `helm rollback` possible): the roll below then needs no registry. This
# is the box the feature exists for — one with no Internet, where
# `helm upgrade oci://…` cannot fetch anything. Prints the chart directory.
browser_egress_release_chart() { # browser_egress_release_chart CHART_VERSION -> DIR (1 when it cannot be rebuilt)
  local want="$1" dir rev
  rev="$(helm list -n "$NAMESPACE" --filter "^${RELEASE}$" -o json 2>/dev/null \
    | sed -n 's/.*"revision":"\{0,1\}\([0-9][0-9]*\)"\{0,1\}.*/\1/p' | head -1 || true)"
  [[ -n "$rev" ]] || return 1
  dir="$(mktemp -d "$PRIVATE_DIR/browser-egress-chart.XXXXXX")" || return 1
  if kc -n "$NAMESPACE" get secret "sh.helm.release.v1.$RELEASE.v$rev" -o 'jsonpath={.data.release}' 2>/dev/null \
     | WANT_VERSION="$want" python3 -c '
import base64, gzip, json, os, sys
rel = json.loads(gzip.decompress(base64.b64decode(base64.b64decode(sys.stdin.read()))))
chart = rel["chart"]
meta = chart["metadata"]
if meta.get("version") != os.environ["WANT_VERSION"] or chart.get("dependencies"):
    sys.exit(1)
root = os.path.realpath(sys.argv[1])
def put(name, data):
    path = os.path.realpath(os.path.join(root, name))
    if not path.startswith(root + os.sep):
        sys.exit(1)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
put("Chart.yaml", json.dumps(meta).encode())
put("values.yaml", json.dumps(chart.get("values") or dict()).encode())
if chart.get("schema"):
    put("values.schema.json", base64.b64decode(chart["schema"]))
for f in (chart.get("templates") or []) + (chart.get("files") or []):
    put(f["name"], base64.b64decode(f["data"]))
' "$dir" 2>/dev/null && [[ -s "$dir/Chart.yaml" ]]; then
    printf '%s\n' "$dir"
    return 0
  fi
  rm -rf "$dir"
  return 1
}

# One helm roll on the values.yaml just rewritten. --atomic: on failure Helm
# puts the previous release back, and the previous values.yaml comes back with
# it — a proxy that does not start on the new lists must not stay deployed.
browser_egress_roll() { # browser_egress_roll CHART_VERSION BACKUP [LABEL TIMEOUT] -> 0 rolled, 1 failed and put back
  local vals="$DATA_DIR/values.yaml" backup="$2" label="${3:-browser-egress}" chart_dir="" rc=0
  local -a chart_args=( "$CHART_REF" --version "$1" )
  if chart_dir="$(browser_egress_release_chart "$1")"; then
    chart_args=( "$chart_dir" )
  else
    chart_dir=""
    info "$label: chart not rebuilt from the release record — fetching $CHART_REF $1"
  fi
  helm upgrade "$RELEASE" "${chart_args[@]}" -n "$NAMESPACE" -f "$vals" \
    --atomic --wait --timeout "${4:-5m}" >/dev/null || rc=1
  if [[ "$rc" != 0 ]]; then
    warn "$label: helm upgrade failed and was rolled back — previous values.yaml restored (check: sudo helm history $RELEASE -n $NAMESPACE)."
    cp -f "$backup" "$vals" && chmod 0600 "$vals"
  fi
  [[ -z "$chart_dir" ]] || rm -rf "$chart_dir"
  return "$rc"
}

# An update being applied or a model being switched also rolls the release (or
# is about to): two helm upgrades on one release fail each other.
browser_egress_busy() {
  if published_ok "$APPLY_JSON" && grep -q '"status": *"running"' "$APPLY_JSON" 2>/dev/null; then return 0; fi
  local llm="$DATA_DIR/llm-state/state.json" lock="$DATA_DIR/llm/.switch.lock"
  if [[ -f "$llm" && ! -L "$llm" ]] && grep -q '"switch": *{"status": *"running"' "$llm" 2>/dev/null; then
    # switch-model.sh holds this lock for as long as a switch or a converge
    # runs. A "running" nobody holds it for is what a killed run left in the
    # file (promaxgb10-6452 said "running" for six days): not a reason to
    # refuse. No lock file at all is a host layer from before it — believe
    # the state, as before.
    if [[ -f "$lock" && ! -L "$lock" ]] && ( exec 8<"$lock" && flock -n 8 ) 2>/dev/null; then
      :
    else
      return 0
    fi
  fi
  return 1
}

do_browser_egress() { # do_browser_egress consume-trigger | refresh | show
  local action="${1:-}" vals="$DATA_DIR/values.yaml" trigger="$UPDATES_DIR/browser-egress-requested"
  local moved="" req="" backup="" ok="" changed="" code="" entry="" msg="" who="" has_request=0
  case "$action" in
    consume-trigger|refresh) ;;
    show)
      [[ -f "$vals" ]] || die "no $vals — is Suite 366 installed?"
      browser_egress_tool show "$vals"; return 0 ;;
    *) die "usage: update.sh browser-egress consume-trigger | refresh | show" ;;
  esac
  ensure_updates_dir

  # The trigger goes FIRST, whatever happens next: a request that cannot be
  # served must not stay there re-firing the .path unit.
  if [[ "$action" == consume-trigger ]]; then
    [[ -e "$trigger" || -L "$trigger" ]] || { info "browser-egress: no request pending."; return 0; }
    has_request=1
    if ! trigger_ok "$trigger"; then
      write_browser_egress_json error invalid_request 0 "the request file was refused (not a plain file from the app)" ""
      return 0
    fi
    # Out of the pod's reach first, then read ONCE into a file only root ever
    # held, then gone — before anything is decided on it. The pod can still
    # write to a file it owns after the rename; it cannot touch the copy.
    moved="$(mktemp -u "$PRIVATE_DIR/browser-egress-moved.XXXXXX")"
    req="$(mktemp "$PRIVATE_DIR/browser-egress-request.XXXXXX")"
    if ! mv -fT "$trigger" "$moved" 2>/dev/null || [[ -L "$moved" || ! -f "$moved" ]]; then
      rm -f "$moved" "$req" "$trigger"
      warn "browser-egress: the request changed under us — refused."
      logger -t suite366-update "browser-egress: request refused (not a regular file once moved)" 2>/dev/null || true
      write_browser_egress_json error invalid_request 0 "the request file was refused (not a plain file from the app)" ""
      return 0
    fi
    head -c 65537 -- "$moved" > "$req" 2>/dev/null || true
    rm -f "$moved"
    info "trigger browser-egress-requested consumed"
  fi
  if ! have python3 || [[ ! -f "$vals" ]]; then
    [[ -z "$req" ]] || rm -f "$req"
    die "browser-egress: python3 and $vals are required."
  fi

  # One at a time, and never across an update or a model switch.
  exec 9>"$BROWSER_EGRESS_LOCK"
  if ! flock -n 9 || browser_egress_busy; then
    [[ -z "$req" ]] || rm -f "$req"
    warn "browser-egress: the box is busy (an update, a model switch or another request is running)."
    if [[ "$has_request" == 1 ]]; then
      write_browser_egress_json error busy 0 "an update or a model switch is running on the box: try again when it is over" ""
      return 0
    fi
    return "$BROWSER_EGRESS_BUSY_RC"
  fi

  if [[ "$has_request" == 1 ]]; then
    require_cluster_tools
    read_current_state
    if [[ -z "${cur_chart:-}" ]]; then
      rm -f "$req"
      write_browser_egress_json error apply_failed 0 "the installed chart version could not be read (is the cluster up?)" ""
      return 0
    fi
    if ver_gt "$BROWSER_EGRESS_MIN_CHART" "$cur_chart"; then
      rm -f "$req"
      write_browser_egress_json error chart_too_old 0 "chart $cur_chart cannot open an intranet (needs $BROWSER_EGRESS_MIN_CHART): apply the pending update first" ""
      return 0
    fi
  fi

  backup="$(mktemp "$PRIVATE_DIR/values.browser-egress.XXXXXX")"
  cp -f "$vals" "$backup"
  { IFS= read -r ok; IFS= read -r changed; IFS= read -r code; IFS= read -r entry; IFS= read -r msg; IFS= read -r who; } \
    < <(browser_egress_tool plan "$vals" "$req") || true
  [[ -z "$req" ]] || rm -f "$req"

  if [[ "$ok" != 1 ]]; then
    rm -f "$backup"
    if [[ "$has_request" == 1 ]]; then
      warn "browser-egress: request refused (${code:-invalid_request}): ${msg:-unreadable}"
      logger -t suite366-update "browser-egress: request refused (${code:-invalid_request})${who:+ (by: $who)}" 2>/dev/null || true
      write_browser_egress_json error "${code:-invalid_request}" "${entry:-0}" "${msg:-the request could not be evaluated}" "$who"
    else
      # Nothing to refresh on a box without the block, or whose entries were
      # edited by hand into something this command would not have written.
      [[ "$code" == browser_disabled || "$code" == chart_too_old ]] \
        || warn "browser-egress: the entries in values.yaml are not valid (${code:-?}) — left as they are."
      write_browser_egress_json
    fi
    return 0
  fi

  if [[ "$changed" != 1 ]]; then
    rm -f "$backup"
    if [[ "$has_request" == 1 ]]; then
      info "browser-egress: nothing to change ($msg)."
      write_browser_egress_json success "" 0 "$msg, already in place" "$who"
    else
      write_browser_egress_json
    fi
    return 0
  fi

  if [[ "$has_request" != 1 ]]; then
    # A refresh that found the box's addresses moved: same roll, same guards.
    require_cluster_tools
    read_current_state
    if [[ -z "${cur_chart:-}" ]] || ver_gt "$BROWSER_EGRESS_MIN_CHART" "$cur_chart"; then
      cp -f "$backup" "$vals" && chmod 0600 "$vals"; rm -f "$backup"
      warn "browser-egress: chart ${cur_chart:-unreadable} — the refreshed lists were not applied."
      # A cluster that is not up yet (boot) is worth another try; an old chart is not.
      [[ -n "${cur_chart:-}" ]] || return "$BROWSER_EGRESS_BUSY_RC"
      return 0
    fi
  fi

  log "Agents' browser: applying the intranet sites ($msg)${who:+ — requested by $who}"
  logger -t suite366-update "browser-egress: applying $msg${who:+ (by: $who)}" 2>/dev/null || true
  [[ "$has_request" != 1 ]] || write_browser_egress_json running "" 0 "applying: $msg" "$who"
  if browser_egress_roll "$cur_chart" "$backup"; then
    rm -f "$backup"
    if [[ "$has_request" == 1 ]]; then
      write_browser_egress_json success "" 0 "$msg applied" "$who"
    else
      write_browser_egress_json
    fi
    log "Agents' browser: intranet sites applied ($msg)."
  else
    rm -f "$backup"
    logger -t suite366-update "browser-egress: apply failed, previous configuration restored" 2>/dev/null || true
    if [[ "$has_request" == 1 ]]; then
      write_browser_egress_json error apply_failed 0 "the release could not be rolled; the previous configuration is back (journalctl -t suite366-update on the box)" "$who"
    else
      write_browser_egress_json
      return 1
    fi
  fi
  return 0
}

# --- certificates: the customer's own authorities (from the app) ---------------
# The customer has no access to the system of the box. An appliance administrator
# adds the CA of their network in the app (Appliance → Certificates): the app
# drops `certificates-requested` in $UPDATES_DIR (the FULL wanted list), the
# .path unit runs `update.sh certificates consume-trigger`, and what is accepted
# lands in values.yaml's `customCA.caCert`, after the box's own CA: the chart
# hands it to drive-app and to the agents' browser (NODE_EXTRA_CA_CERTS).
#   $CLIENT_CA_FILE   the customer's certificates alone. What tells them from
#                     the box's CA, and what a re-run of install.sh puts back
#                     into the values.yaml it regenerates (lib/suite.sh).
# The pod is not trusted: every certificate is parsed again here. Never a
# private key, never a certificate that is not an authority, never an expired
# one — except one already in place, which would otherwise block every other
# change until it is removed.
CERTIFICATES_MIN_CHART="${CERTIFICATES_MIN_CHART:-0.15.0}"
# Left behind by a roll that was killed: values.yaml may then hold a list the
# release never got, so the same request must roll again.
CERTIFICATES_PENDING="$PRIVATE_DIR/certificates-pending"

#   plan VALUES CLIENT REQUEST   validate REQUEST, rewrite VALUES and CLIENT when
#                                they differ. Prints five lines:
#                                ok(0|1) changed(0|1) code message who.
#   state CLIENT OUT PREV [STATUS CODE MESSAGE WHO]
#                                write the app's state file to OUT; without a
#                                status the `apply` record of PREV is kept.
#   show CLIENT                  the certificates, for the operator.
certificates_tool() { # certificates_tool plan|state|show ARGS…
  NOW_UTC="$(now_utc)" python3 - "$@" <<'PY'
import json, os, re, subprocess, sys

MAX_COUNT, MAX_BYTES, MAX_TOTAL = 20, 48 * 1024, 64 * 1024
PEM = re.compile(r"-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----")

class Refused(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code, self.message = code, message

def openssl(pem, *args):
    r = subprocess.run(["openssl", "x509", *args], input=pem.encode(), capture_output=True)
    return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else None

def read(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return ""

def canonical(pem):
    return openssl(pem, "-outform", "PEM")

def certificates(text):
    out = []
    # Line by line: in values.yaml the block is indented, which openssl rejects.
    for block in PEM.findall("\n".join(l.strip() for l in text.splitlines())):
        pem = canonical(block)
        if pem and pem not in out:
            out.append(pem)
    return out

def validated(raw, in_place, rank):
    where = "certificate %d" % rank
    if not isinstance(raw, str):
        raise Refused("invalid_request", where + " is not text")
    if "PRIVATE KEY-----" in raw:
        raise Refused("private_key", where + " carries a private key")
    pem = canonical(raw) if PEM.fullmatch(raw.strip()) else None
    if pem is None:
        raise Refused("unreadable", where + " cannot be read")
    if pem in in_place:
        return pem
    if "CA:TRUE" not in (openssl(pem, "-noout", "-ext", "basicConstraints") or ""):
        raise Refused("not_ca", where + " is not a certificate authority")
    if openssl(pem, "-noout", "-checkend", "0") is None:
        raise Refused("expired", where + " has expired")
    return pem

def wanted(request, in_place):
    if not isinstance(request, dict) or request.get("schema") != 1 or not isinstance(request.get("certificates"), list):
        raise Refused("invalid_request", "the request could not be read")
    raw = request["certificates"]
    if len(raw) > MAX_COUNT:
        raise Refused("too_many", "more than %d certificates" % MAX_COUNT)
    out = []
    for rank, item in enumerate(raw, 1):
        pem = validated(item, in_place, rank)
        if pem not in out:
            out.append(pem)
    if len("".join(out)) > MAX_BYTES:
        raise Refused("too_large", "more than %d KB of certificates" % (MAX_BYTES // 1024))
    return out

def split_values(text):
    """values.yaml as (before, customCA block, after)."""
    lines = text.splitlines(keepends=True)
    start = next((i for i, l in enumerate(lines) if re.match(r"customCA:\s*(#.*)?$", l)), None)
    if start is None:
        return (text if not text or text.endswith("\n") else text + "\n"), "", ""
    end = start + 1
    while end < len(lines) and re.match(r"[ \t]+\S", lines[end]):
        end += 1
    return "".join(lines[:start]), "".join(lines[start:end]), "".join(lines[end:])

def custom_ca(pems):
    if not pems:
        return "customCA:\n  enabled: false\n"
    body = "".join("    " + l + "\n" for l in "".join(pems).splitlines())
    return "customCA:\n  enabled: true\n  caCert: |\n" + body

def write(path, text, mode):
    tmp = path + ".certificates.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)

def one_line(value):
    return re.sub(r"[\x00-\x1f\x7f]+", " ", str(value))[:200]

def plan(values, client, request_file):
    who = ""
    try:
        try:
            request = json.loads(read(request_file))
        except ValueError:
            request = None
        if isinstance(request, dict) and isinstance(request.get("requested_by"), str):
            who = one_line(request["requested_by"])
        in_place = certificates(read(client))
        before, block, after = split_values(read(values))
        present = certificates(block)
        if any(canonical(b) is None for b in re.findall(r"-----BEGIN.*?-----END [A-Z ]+-----", re.sub(r"(?m)^[ \t]+", "", block), re.S)):
            raise Refused("apply_failed", "customCA in values.yaml holds a certificate that cannot be read: left as it is")
        own = [p for p in present if p not in in_place]
        new = [p for p in wanted(request, in_place) if p not in own]
        if len("".join(own + new)) > MAX_TOTAL:
            raise Refused("too_large", "more than %d KB with the box's own authorities" % (MAX_TOTAL // 1024))
        changed = own + new != present or new != in_place
        if changed:
            # In this order, so that a certificate of the customer's is never in
            # values.yaml without being in their file: a run killed in between
            # would make it one of the box's own, impossible to remove.
            write(client, "".join(in_place + [p for p in new if p not in in_place]), 0o644)
            write(values, before + custom_ca(own + new) + after, 0o600)
            write(client, "".join(new), 0o644)
        result = [1, int(changed), "", "%d certificate(s)" % len(new), who]
    except Refused as e:
        result = [0, 0, e.code, e.message, who]
    print("\n".join(str(v) for v in result))

def state(client, out, prev, status=None, code="", message="", who=""):
    now = os.environ["NOW_UTC"]
    apply = dict(status="idle", code="", message="", requested_by="", updated_at="")
    if status:
        apply = dict(status=status, code=code, message=message, requested_by=one_line(who), updated_at=now)
    elif prev:
        try:
            old = json.loads(read(prev)).get("apply")
            if isinstance(old, dict):
                apply.update({k: str(old[k]) for k in apply if k in old})
        except (ValueError, AttributeError):
            pass
    with open(out, "w", encoding="utf-8") as f:
        json.dump(dict(schema=1, certificates=certificates(read(client)), apply=apply, updated_at=now), f, indent=2)
        f.write("\n")

def show(client):
    found = certificates(read(client))
    for pem in found:
        print(openssl(pem, "-noout", "-subject", "-enddate", "-fingerprint", "-sha256"))
    if not found:
        print("no certificate added")

{"plan": plan, "state": state, "show": show}[sys.argv[1]](*sys.argv[2:])
PY
}

# certificates.json, the app's side of the bridge. Its PRESENCE is the app's cue
# that this host takes requests, so it is published only on a chart that hands
# the certificates to the agents' browser too, and withdrawn on an older one. A
# cluster that does not answer changes nothing to what is published.
write_certificates_json() { # write_certificates_json [STATUS CODE MESSAGE WHO] — no argument keeps the last result
  have python3 && have openssl || return 0
  [[ -f "$DATA_DIR/values.yaml" ]] || return 0
  ensure_updates_dir
  local tmp prev="" chart
  if [[ $# == 0 ]]; then
    chart="$(helm list -n "$NAMESPACE" --filter "^${RELEASE}$" -o json 2>/dev/null \
      | sed -n 's/.*"chart":"[^"]*-\([0-9][^"]*\)".*/\1/p' | head -1 || true)"
    [[ -n "$chart" ]] || return 0
    if ver_gt "$CERTIFICATES_MIN_CHART" "$chart"; then rm -f "$CERTIFICATES_JSON"; return 0; fi
  fi
  tmp="$(private_tmp certificates.json)"
  if published_ok "$CERTIFICATES_JSON"; then prev="$CERTIFICATES_JSON"; fi
  if certificates_tool state "$CLIENT_CA_FILE" "$tmp" "$prev" "$@" && [[ -s "$tmp" ]]; then
    publish_file "$tmp" "$CERTIFICATES_JSON"
  else
    rm -f "$tmp"
    warn "certificates: the state file could not be written."
  fi
  return 0
}

do_certificates() { # do_certificates consume-trigger | show
  local vals="$DATA_DIR/values.yaml" trigger="$UPDATES_DIR/certificates-requested"
  local moved="" req="" backup="" client_backup="" ok="" changed="" code="" msg="" who=""
  case "${1:-}" in
    consume-trigger) ;;
    show) certificates_tool show "$CLIENT_CA_FILE"; return 0 ;;
    *) die "usage: update.sh certificates consume-trigger | show" ;;
  esac
  ensure_updates_dir

  # Same handling as browser-egress: the trigger goes first whatever happens
  # next, and is read ONCE, into a file only root ever held.
  [[ -e "$trigger" || -L "$trigger" ]] || { info "certificates: no request pending."; return 0; }
  moved="$(mktemp -u "$PRIVATE_DIR/certificates-moved.XXXXXX")"
  if ! trigger_ok "$trigger" || ! mv -fT "$trigger" "$moved" 2>/dev/null || [[ -L "$moved" || ! -f "$moved" ]]; then
    rm -f "$moved" "$trigger"
    warn "certificates: the request file was refused."
    write_certificates_json error invalid_request "the request file was refused (not a plain file from the app)" ""
    return 0
  fi
  req="$(mktemp "$PRIVATE_DIR/certificates-request.XXXXXX")"
  head -c 65537 -- "$moved" > "$req" 2>/dev/null || true
  rm -f "$moved"
  info "trigger certificates-requested consumed"
  if ! have python3 || ! have openssl || [[ ! -f "$vals" ]]; then
    rm -f "$req"
    die "certificates: python3, openssl and $vals are required."
  fi

  # The lock is browser-egress's: both roll the same release.
  exec 9>"$BROWSER_EGRESS_LOCK"
  if ! flock -n 9 || browser_egress_busy; then
    rm -f "$req"
    warn "certificates: the box is busy (an update, a model switch or another request is running)."
    write_certificates_json error busy "an update or a model switch is running on the box: try again when it is over" ""
    return 0
  fi
  require_cluster_tools
  read_current_state
  if [[ -z "${cur_chart:-}" ]] || ver_gt "$CERTIFICATES_MIN_CHART" "$cur_chart"; then
    rm -f "$req"
    write_certificates_json error apply_failed "chart ${cur_chart:-unreadable}: $CERTIFICATES_MIN_CHART or later is needed (is the cluster up?)" ""
    return 0
  fi

  backup="$(mktemp "$PRIVATE_DIR/values.certificates.XXXXXX")"
  client_backup="$(mktemp "$PRIVATE_DIR/client-ca.XXXXXX")"
  cp -f "$vals" "$backup"
  [[ ! -f "$CLIENT_CA_FILE" ]] || cp -f "$CLIENT_CA_FILE" "$client_backup"
  { IFS= read -r ok; IFS= read -r changed; IFS= read -r code; IFS= read -r msg; IFS= read -r who; } \
    < <(certificates_tool plan "$vals" "$CLIENT_CA_FILE" "$req") || true
  rm -f "$req"

  if [[ "$ok" != 1 ]]; then
    warn "certificates: request refused (${code:-invalid_request}): ${msg:-unreadable}"
    logger -t suite366-update "certificates: request refused (${code:-invalid_request})${who:+ (by: $who)}" 2>/dev/null || true
    write_certificates_json error "${code:-invalid_request}" "${msg:-the request could not be evaluated}" "$who"
  elif [[ "$changed" != 1 && ! -e "$CERTIFICATES_PENDING" ]]; then
    info "certificates: nothing to change ($msg)."
    write_certificates_json success "" "$msg, already in place" "$who"
  else
    log "Certificates: applying $msg${who:+ — requested by $who}"
    logger -t suite366-update "certificates: applying $msg${who:+ (by: $who)}" 2>/dev/null || true
    : > "$CERTIFICATES_PENDING"
    write_certificates_json running "" "applying: $msg" "$who"
    # Longer than the egress proxy's roll: drive-app itself restarts.
    if browser_egress_roll "$cur_chart" "$backup" certificates 10m; then
      rm -f "$CERTIFICATES_PENDING"
      write_certificates_json success "" "$msg applied" "$who"
      log "Certificates: $msg applied."
    else
      install -m 0644 "$client_backup" "$CLIENT_CA_FILE"
      logger -t suite366-update "certificates: apply failed, previous configuration restored" 2>/dev/null || true
      write_certificates_json error apply_failed "the release could not be rolled; the previous certificates are back (journalctl -t suite366-update on the box)" "$who"
    fi
  fi
  rm -f "$backup" "$client_backup"
  return 0
}

# --- Current state on this box ------------------------------------------------
read_current_state() {
  # helm list reports the chart as "<chart-name>-<version>" (e.g. drive-0.7.0);
  # grab the trailing version (first char a digit) regardless of the chart name.
  # `|| true` is load-bearing, not defensive noise: under `set -euo pipefail` an
  # assignment takes the pipeline's status, so a `helm list` that cannot reach the
  # cluster killed this script HERE — silently, exit 1, no output — and the warn
  # below plus the values.yaml fallback further down were unreachable code. That
  # is the degraded box this whole offline path exists for: k3s down, a verified
  # USB package waiting, and `check` dying before it can report it.
  cur_chart="$(helm list -n "$NAMESPACE" --filter "^${RELEASE}$" -o json 2>/dev/null \
    | sed -n 's/.*"chart":"[^"]*-\([0-9][^"]*\)".*/\1/p' | head -1 || true)"
  [[ -n "$cur_chart" ]] || warn "Could not read current chart version (release '$RELEASE' in ns '$NAMESPACE')."

  cur_vllm=""
  [[ -f "$DATA_DIR/llm/.env" ]] && cur_vllm="$(sed -n 's/^VLLM_IMAGE=//p' "$DATA_DIR/llm/.env" | head -1)"

  # The host layer only means something on a box that runs the vLLM stack
  # (llm/.env exists); a SKIP_VLLM box must never see it as a pending update.
  # No stamp = a box from before the bundle existed: stale by definition.
  host_applicable=0; cur_host=""
  if [[ -f "$DATA_DIR/llm/.env" ]]; then
    host_applicable=1
    [[ -s "$HOST_LAYER_STAMP" ]] && cur_host="$(head -1 "$HOST_LAYER_STAMP" | tr -dc 'a-f0-9')"
  fi

  # App release train = the image tag of the RUNNING drive-app deployment.
  # Do NOT read it from the values.yaml pins: apply rewrites those BEFORE the
  # helm upgrade, so if the upgrade fails the pins are ahead of reality and a
  # re-run would wrongly conclude "up to date". Fall back to the pin only when
  # the cluster is unreadable.
  cur_app="$(kc -n "$NAMESPACE" get deploy \
    -o jsonpath='{range .items[*].spec.template.spec.containers[*]}{.image}{"\n"}{end}' 2>/dev/null \
    | sed -n 's|.*/suite-366:||p' | head -1 || true)"
  if [[ -z "$cur_app" && -f "$DATA_DIR/values.yaml" ]]; then
    cur_app="$(sed -n 's/^  tag: "\(.*\)"/\1/p' "$DATA_DIR/values.yaml" | head -1)"
    [[ -n "$cur_app" ]] && warn "App version read from values.yaml pin (cluster unreadable) — may be ahead of the running pod."
  fi
}

# --- Version comparison --------------------------------------------------------
# True when A is strictly newer than B (dotted numeric versions; `sort -V`
# handles 1.8.9 < 1.8.10 correctly, which a string compare does not).
ver_gt() { # ver_gt A B
  [[ -n "$1" ]] || return 1
  [[ -n "$2" ]] || return 0
  [[ "$1" != "$2" ]] || return 1
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

# --- Target state: source 1, the online channel manifest ------------------------
# Soft failure by design: a box whose owner cut outbound access must still be
# able to update from a signed USB package, so an unreachable manifest is
# RECORDED, not fatal.
fetch_manifest_online() {
  online_reachable=0; online_error=""; online_signed=0
  online_chart=""; online_app=""; online_vllm=""; online_channel=""; online_notes=""
  online_updater_sha=""; online_backup_sha=""; online_host_sha=""
  online_restic_ver=""; online_restic_sha=""
  log "Fetching channel manifest"
  info "$MANIFEST_URL"

  # To a file, not a variable: a signature is over exact bytes, and command
  # substitution strips trailing newlines.
  local tmp; tmp="$(mktemp)"
  if ! curl -fsSL -m 20 "$MANIFEST_URL" -o "$tmp" 2>/dev/null || [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"
    online_error="manifest unreachable ($MANIFEST_URL)"
    warn "$online_error — offline package (if any) still applies."
    return 1
  fi

  if ! verify_manifest_signature "$tmp"; then
    rm -f "$tmp"
    return 1
  fi

  local manifest; manifest="$(cat "$tmp")"
  rm -f "$tmp"
  if ! check_manifest_freshness "$manifest"; then
    rm -f "$tmp"; warn "$online_error"; return 1
  fi
  online_channel="$(json_get channel        <<<"$manifest")"
  online_chart="$(json_get chart_version    <<<"$manifest")"
  online_vllm="$(json_get vllm_image        <<<"$manifest")"
  online_app="$(json_get app_version        <<<"$manifest")"
  online_notes="$(json_get notes            <<<"$manifest")"
  online_updater_sha="$(json_get updater_sha256 <<<"$manifest")"
  online_backup_sha="$(json_get backup_sha256  <<<"$manifest")"
  online_host_sha="$(json_get host_layer_sha256 <<<"$manifest")"
  online_restic_ver="$(json_get restic_version <<<"$manifest")"
  case "$(uname -m)" in
    aarch64) online_restic_sha="$(json_get restic_sha256_arm64 <<<"$manifest")" ;;
    x86_64)  online_restic_sha="$(json_get restic_sha256_amd64 <<<"$manifest")" ;;
  esac
  if [[ -z "$online_chart" ]]; then
    online_error="manifest has no chart_version"
    warn "$online_error ($MANIFEST_URL)"
    return 1
  fi
  if ! validate_target_fields online "$online_chart" "$online_app" "$online_vllm" \
     || ! valid_sha256 "$online_updater_sha" || ! valid_sha256 "$online_backup_sha" || ! valid_sha256 "$online_host_sha"; then
    online_error="${online_error:-refusing online: malformed sha256 pin}"
    warn "$online_error"; online_chart=""; online_app=""; online_vllm=""; return 1
  fi
  remember_manifest_serial "$manifest"
  online_reachable=1
  overlay_beta
  return 0
}

# Whoever controls MANIFEST_URL decides which chart version and which vLLM image
# every appliance is told to run. TLS proves we reached the right HOST; it says
# nothing about whether the file is ours. So when the appliance holds our public
# key, the manifest must be signed by it — and a bad signature makes the manifest
# UNUSABLE rather than merely suspicious (fail closed; a verified USB package can
# still carry the box forward).
#
# Every appliance is strict since 2026-10-13: the key is embedded in this
# script and in the installer, and written where it is missing
# (ensure_package_public_key). The graduated "no key = TLS-only" rung that
# kept the public one-command install unchanged is gone — it is what made
# a push to `main` root on every box within a day.
verify_manifest_signature() { # verify_manifest_signature FILE
  local f="$1"
  ensure_package_public_key
  have openssl || { online_error="openssl missing, cannot verify the manifest signature"; warn "$online_error"; return 1; }

  local sig; sig="$(mktemp)"
  if ! curl -fsSL -m 20 "$MANIFEST_SIG_URL" -o "$sig" 2>/dev/null || [[ ! -s "$sig" ]]; then
    rm -f "$sig"
    online_error="manifest signature unavailable ($MANIFEST_SIG_URL)"
    warn "$online_error — refusing the manifest (this appliance requires signed channels)."
    return 1
  fi
  if ! verify_sig "$f" "$sig"; then
    rm -f "$sig"
    online_error="manifest signature INVALID — not signed by this appliance's key"
    warn "$online_error"
    warn "  Refusing it. Either the channel was tampered with, or it was published without signing."
    return 1
  fi
  rm -f "$sig"
  online_signed=1
  info "manifest       : signature verified"
  return 0
}

# --- replay / rollback of a signed manifest --------------------------------------
# Every channel.json ever published, with its signature, is in the git
# history: a MITM or a compromised host could serve an old pair and walk a box
# back to an updater, a backup agent, a host layer and a vLLM image it had
# moved past — all "signed". So the signer stamps a `serial` (seconds since
# the epoch at signing) and an `expires`, and the box keeps the highest serial
# it accepted (root-only): a manifest older than that, or past its expiry, is
# refused. A manifest with no serial is only accepted by a box that never saw
# one (the transition), never by one that did.
CHANNEL_SERIAL_FILE="$PRIVATE_DIR/channel-serial"
check_manifest_freshness() { # check_manifest_freshness MANIFEST_TEXT -> 0 fresh, 1 refused (online_error set)
  local manifest="$1" serial expires stored now
  serial="$(json_get serial  <<<"$manifest")"
  expires="$(json_get expires <<<"$manifest")"
  now="$(date -u +%s)"
  if [[ -n "$serial" && ! "$serial" =~ ^[0-9]{1,12}$ ]]; then
    online_error="manifest serial '$serial' is not a number"; return 1
  fi
  if [[ -n "$expires" ]]; then
    local exp_s; exp_s="$(date -u -d "$expires" +%s 2>/dev/null || true)"
    if [[ -z "$exp_s" ]]; then online_error="manifest expiry '$expires' is not a date"; return 1; fi
    if (( now > exp_s )); then
      online_error="manifest expired on $expires — a newer channel must be published"; return 1
    fi
  fi
  stored="$(cat "$CHANNEL_SERIAL_FILE" 2>/dev/null || true)"
  if [[ -n "$stored" ]]; then
    if [[ -z "$serial" ]]; then
      online_error="manifest carries no serial while this box already accepted serial $stored (replay of an older channel?)"; return 1
    fi
    if (( serial < stored )); then
      online_error="manifest serial $serial is older than the last accepted ($stored) — replay or rollback refused"; return 1
    fi
  fi
  return 0
}
remember_manifest_serial() { # remember_manifest_serial MANIFEST_TEXT
  local serial; serial="$(json_get serial <<<"$1")"
  [[ "$serial" =~ ^[0-9]{1,12}$ ]] || return 0
  ensure_updates_dir
  local stored; stored="$(cat "$CHANNEL_SERIAL_FILE" 2>/dev/null || echo 0)"
  (( serial > stored )) || return 0
  ( umask 077; printf '%s\n' "$serial" > "$CHANNEL_SERIAL_FILE" )
}

# --- the beta channel ------------------------------------------------------------
# An unreleased app on the boxes that asked for it, without a release and
# without a hand on the cluster. It is an OVERLAY, not a second channel.json:
# the box reads the stable manifest first, exactly as every other box does, and
# channel-beta.json may then replace three of its fields — app_version,
# chart_version, notes — and nothing else.
#
# That is what lets it be published without the review a stable roll goes
# through. It is signed by its OWN key, which only a subscribed box holds, and
# everything that runs as root on the host (update.sh, backup.sh, the host
# layer, restic) and the vLLM image still come from the stable manifest, under
# the release key. Whoever holds the beta key picks which published app the beta
# boxes run; not what root executes there, and nothing at all on any other box.
#
# The version is <the stable app>-beta.N, and that is a rule, not a habit:
# `sort -V` puts 1.42.0-beta.1 above 1.42.0 and below 1.42.1, so the box takes
# the beta now and the next stable release later, by itself. (1.43.0-beta.1
# would sort above 1.43.0 and hold the box back from it.) A beta built on a
# stable app the channel has moved past is over, and the box is back on stable.
#
# Nothing here can take the stable channel away: whatever is wrong with the
# overlay (unreachable, unsigned, replayed, malformed), it is ignored, with the
# reason in the log, and the box follows stable.
UPDATE_CHANNEL_FILE="$PRIVATE_DIR/update-channel"
BETA_SERIAL_FILE="$PRIVATE_DIR/channel-beta-serial"
BETA_PUBLIC_KEY="${BETA_PUBLIC_KEY:-$DATA_DIR/package-beta.pub}"
BETA_MANIFEST_URL="${BETA_MANIFEST_URL:-https://raw.githubusercontent.com/Scriptor-Group/suite366-deploy/beta/channel-beta.json}"

# A root-only file rather than a line in update.env: a re-run of install.sh
# writes update.env from scratch, and would silently move the box to stable.
subscribed_channel() { # -> beta | stable
  local c=""
  [[ -f "$UPDATE_CHANNEL_FILE" ]] && c="$(head -1 "$UPDATE_CHANNEL_FILE")"
  if [[ "$c" == "beta" ]]; then printf 'beta\n'; else printf 'stable\n'; fi
}

overlay_beta() { # after a verified stable manifest: online_app / _chart / _notes / _channel
  box_channel="$(subscribed_channel)"
  [[ "$box_channel" == "beta" ]] || return 0
  online_channel=beta
  local why="" dir
  dir="$(mktemp -d)"
  why="$(fetch_beta_manifest "$dir/beta.json")" || {
    rm -rf "$dir"
    warn "beta channel ignored: ${why:-unknown error} — following stable."
    return 0
  }
  local manifest app chart base notes_beta
  manifest="$(cat "$dir/beta.json")"; rm -rf "$dir"
  app="$(json_get app_version     <<<"$manifest")"
  chart="$(json_get chart_version <<<"$manifest")"
  notes_beta="$(json_get notes    <<<"$manifest")"
  base="${app%-beta.*}"
  if [[ "$base" != "$online_app" ]]; then
    if ver_gt "$online_app" "$base"; then
      info "beta           : $app is over (stable is at $online_app) — following stable until the next beta."
    else
      warn "beta channel ignored: $app is built on $base, which the stable channel has not reached ($online_app) — following stable."
    fi
    return 0
  fi
  # An older chart than stable's would be a rollback; the same one is the norm.
  if [[ -n "$chart" && "$chart" != "$online_chart" ]]; then
    if ver_gt "$chart" "$online_chart"; then online_chart="$chart"
    else info "beta           : chart $chart is older than stable's, keeping $online_chart."; fi
  fi
  online_app="$app"
  online_notes="${notes_beta:-Beta $app}"
  info "beta           : signature verified, app $app"
}

# Fetch and verify; every refusal is one line on stdout and a non-zero status.
fetch_beta_manifest() { # fetch_beta_manifest DEST
  local dest="$1" m
  # check_manifest_freshness and remember_manifest_serial work on whatever these
  # two name: the beta has its own serial, so that a beta signed after the last
  # stable roll does not make the stable manifest look like a replay.
  local CHANNEL_SERIAL_FILE="$BETA_SERIAL_FILE" online_error=""
  [[ -s "$BETA_PUBLIC_KEY" ]] || { echo "no beta key on this box ($BETA_PUBLIC_KEY)"; return 1; }
  if ! curl -fsSL -m 20 "$BETA_MANIFEST_URL" -o "$dest" 2>/dev/null || [[ ! -s "$dest" ]]; then
    echo "manifest unreachable ($BETA_MANIFEST_URL)"; return 1
  fi
  if ! curl -fsSL -m 20 "$BETA_MANIFEST_URL.sig" -o "$dest.sig" 2>/dev/null || [[ ! -s "$dest.sig" ]]; then
    echo "signature unavailable ($BETA_MANIFEST_URL.sig)"; return 1
  fi
  verify_sig "$dest" "$dest.sig" "$BETA_PUBLIC_KEY" \
    || { echo "signature INVALID — not signed by the beta key this box holds"; return 1; }
  m="$(cat "$dest")"
  [[ "$(json_get channel <<<"$m")" == "beta" ]] || { echo "not a beta manifest"; return 1; }
  [[ -n "$(json_get serial <<<"$m")" && -n "$(json_get expires <<<"$m")" ]] \
    || { echo "manifest carries no serial or no expiry"; return 1; }
  check_manifest_freshness "$m" || { echo "$online_error"; return 1; }
  [[ "$(json_get app_version <<<"$m")" =~ ^[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]{1,4}$ ]] \
    || { echo "app_version is not a <stable>-beta.N"; return 1; }
  local chart; chart="$(json_get chart_version <<<"$m")"
  [[ -z "$chart" ]] || valid_version "$chart" || { echo "malformed chart_version"; return 1; }
  remember_manifest_serial "$m"
}

do_channel() { # do_channel show | beta [KEY] | stable
  local was; was="$(subscribed_channel)"
  case "${1:-show}" in
    show)
      log "This box follows the $was channel." ;;
    beta)
      [[ -z "${2:-}" ]] || install_beta_key "$2"
      [[ -s "$BETA_PUBLIC_KEY" ]] \
        || die "this box does not hold the beta key. First time: update.sh channel beta <the key's base64 line>"
      ensure_updates_dir
      ( umask 077; printf 'beta\n' > "$UPDATE_CHANNEL_FILE" )
      logger -t suite366-update "channel: $was -> beta" 2>/dev/null || true
      log "This box follows the beta channel."
      warn "A beta runs its database migrations, and going back to stable does not undo them."
      info "Next: sudo $DATA_DIR/update.sh check, then apply (or the app's update page)." ;;
    stable)
      # The key goes too: a box on stable trusts the release key and no other.
      rm -f "$UPDATE_CHANNEL_FILE" "$BETA_PUBLIC_KEY"
      logger -t suite366-update "channel: $was -> stable" 2>/dev/null || true
      log "This box follows the stable channel."
      info "Next: sudo $DATA_DIR/update.sh check, then apply: a box still on a beta is offered the stable app." ;;
    *)
      die "usage: update.sh channel [show] | channel beta [KEY] | channel stable" ;;
  esac
}

install_beta_key() { # install_beta_key BASE64LINE
  local key="$1" tmp
  # The one line between the PEM markers of an Ed25519 public key.
  [[ "$key" =~ ^MCowBQYDK2VwAyEA[A-Za-z0-9+/]{43}=$ ]] \
    || die "that is not an Ed25519 public key (expected the 60-character line starting with MCowBQYDK2VwAyEA)."
  ensure_package_public_key
  # One key for both channels would hand whoever publishes a beta the whole
  # fleet: the reason the beta has its own.
  if grep -qF -- "$key" "$PACKAGE_PUBLIC_KEY" "$PACKAGE_PUBLIC_KEY_NEXT" 2>/dev/null; then
    die "that is the release key: the beta channel has its own."
  fi
  tmp="$(mktemp)"
  printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$key" > "$tmp"
  if ! openssl pkey -pubin -in "$tmp" -noout 2>/dev/null; then
    rm -f "$tmp"; die "openssl does not read that key."
  fi
  chmod 0644 "$tmp"; mv -f "$tmp" "$BETA_PUBLIC_KEY"
  info "beta key installed at $BETA_PUBLIC_KEY."
}

# --- Target state: source 2, a staged offline package --------------------------
load_offline_source() {
  usb_status=none; usb_error=""; usb_label=""
  usb_chart=""; usb_app=""; usb_vllm=""; usb_notes=""; usb_channel=""; usb_verified_at=""; usb_host_sha=""
  [[ -f "$OFFLINE_SRC" ]] || return 0
  local src; src="$(cat "$OFFLINE_SRC" 2>/dev/null)" || return 0
  usb_status="$(json_get status      <<<"$src")"
  usb_error="$(json_get error        <<<"$src")"
  usb_label="$(json_get label        <<<"$src")"
  usb_channel="$(json_get channel    <<<"$src")"
  usb_chart="$(json_get chart_version <<<"$src")"
  usb_app="$(json_get app_version    <<<"$src")"
  usb_vllm="$(json_get vllm_image    <<<"$src")"
  usb_notes="$(json_get notes        <<<"$src")"
  usb_verified_at="$(json_get verified_at <<<"$src")"
  usb_host_sha="$(json_get host_layer_sha256 <<<"$src")"
  usb_status="${usb_status:-none}"
  # A staged package whose content vanished (manual cleanup, disk wipe) must not
  # keep advertising itself.
  if [[ "$usb_status" == "ready" && ! -f "$OFFLINE_PKG/manifest.json" ]]; then
    usb_status=none; usb_error="staged package missing"
  fi
}

write_offline_source() { # write_offline_source STATUS ERROR
  mkdir -p "$OFFLINE_DIR"; chmod 0700 "$OFFLINE_DIR"
  local tmp="$OFFLINE_SRC.tmp"
  cat > "$tmp" <<EOF
{
  "schema": 1,
  "status": "$(json_esc "$1")",
  "error": "$(json_esc "$2")",
  "label": "$(json_esc "${usb_label:-}")",
  "channel": "$(json_esc "${usb_channel:-}")",
  "chart_version": "$(json_esc "${usb_chart:-}")",
  "app_version": "$(json_esc "${usb_app:-}")",
  "vllm_image": "$(json_esc "${usb_vllm:-}")",
  "notes": "$(json_esc "${usb_notes:-}")",
  "host_layer_sha256": "$(json_esc "${usb_host_sha:-}")",
  "verified_at": "$(json_esc "${usb_verified_at:-}")"
}
EOF
  chmod 0600 "$tmp"; mv -f "$tmp" "$OFFLINE_SRC"
  usb_status="$1"; usb_error="$2"
}

# --- Resolve the best target across both sources -------------------------------
# Highest app version wins. On a tie the ONLINE source wins: same result, no
# multi-GB image import. A source is only a candidate if it is actually newer
# than what runs — so an online apply that overtakes a staged USB package
# silently retires it instead of proposing a downgrade.
resolve_target() {
  local online_ok=0 usb_ok=0
  [[ "${online_reachable:-0}" == "1" ]] && online_ok=1
  [[ "${usb_status:-none}" == "ready" ]] && usb_ok=1

  UPDATE_SOURCE=none
  channel=""; want_chart=""; want_app=""; want_vllm=""; want_host=""; notes=""

  if [[ "$online_ok" == 1 && "$usb_ok" == 1 ]]; then
    if ver_gt "$usb_app" "$online_app"; then UPDATE_SOURCE=usb; else UPDATE_SOURCE=online; fi
  elif [[ "$online_ok" == 1 ]]; then UPDATE_SOURCE=online
  elif [[ "$usb_ok" == 1 ]]; then UPDATE_SOURCE=usb
  fi

  case "$UPDATE_SOURCE" in
    online) channel="$online_channel"; want_chart="$online_chart"
            want_app="$online_app";    want_vllm="$online_vllm"; notes="$online_notes"
            want_host="${online_host_sha:-}" ;;
    usb)    channel="${usb_channel:-offline}"; want_chart="$usb_chart"
            want_app="$usb_app";       want_vllm="$usb_vllm";    notes="$usb_notes"
            want_host="${usb_host_sha:-}" ;;
  esac
}

compute_diffs() {
  chart_diff=0; vllm_diff=0; app_diff=0; host_diff=0; values_diff=0; ingress_diff=0; summary_line=""
  if [[ "${UPDATE_SOURCE:-none}" == "none" ]]; then
    warn "No usable update source (network unreachable, no verified offline package)."
    return 0
  fi
  info "source         : $UPDATE_SOURCE"
  info "channel        : ${channel:-?}"
  info "chart  running : ${cur_chart:-unknown}    target : ${want_chart:-?}"
  info "app    running : ${cur_app:-unknown}    target : ${want_app:-unchanged}"
  info "vLLM   running : ${cur_vllm:-unknown}    target : ${want_vllm:-unchanged}"
  if [[ "${host_applicable:-0}" == 1 ]]; then
    local _ch="${cur_host:-}" _wh="${want_host:-}"
    _ch="${_ch:0:12}"; _wh="${_wh:0:12}"
    info "host   layer   : ${_ch:-none (pre-bundle box)}    target : ${_wh:-unpinned}"
  fi

  # STRICTLY NEWER, not merely different. The channel is rolled deliberately and
  # the installer's own default runs ahead of it between rolls, so a box
  # installed in that window found itself one button away from going backwards:
  # observed on the GB10 as `update_available: true, "chart 0.9.0 -> 0.8.0"`,
  # with the admin UI offering it as an update. A silent downgrade takes back
  # whatever the newer chart added — which is exactly the kind of loss nobody
  # attributes to an update that presented itself as one.
  #
  # A genuine rollback is still possible: publish it as a HIGHER version of the
  # older content, which is a deliberate act and leaves a trace. Reaching it by
  # lowering a number is not something a fleet should follow automatically.
  if ver_gt "$want_chart" "$cur_chart" && [[ -n "$cur_chart" ]]; then chart_diff=1; fi
  if ver_gt "$want_app"  "$cur_app"  && [[ -n "$cur_app"  ]]; then app_diff=1; fi
  # The one step back that is offered: a box that left the beta channel, still
  # on <stable>-beta.N, back to <stable>. Someone asked for it (`channel
  # stable`), and without it the box would sit on the beta until the next
  # release. Never on a box that follows beta: there, a beta manifest that is
  # briefly unreachable must not read as an update to stable.
  local leaving_beta=0
  if [[ "${box_channel:-stable}" == "stable" && "$UPDATE_SOURCE" == "online" \
        && -n "$want_app" && "$cur_app" == "$want_app"-beta.* ]]; then
    app_diff=1; leaving_beta=1
  fi
  # The vLLM image is a tag, not a version: `cu130-nightly` does not order, so
  # difference is the only signal available and a change is always a roll.
  if [[ -n "$want_vllm" && -n "$cur_vllm" && "$cur_vllm" != "$want_vllm" ]]; then vllm_diff=1; fi
  # The host layer is a content hash, like the vLLM image a tag: different is
  # the only signal, and a channel that pins one this box does not carry — or a
  # box that carries none — is an update. Only where the vLLM stack runs.
  if [[ "${host_applicable:-0}" == 1 && -n "${want_host:-}" && "${cur_host:-}" != "${want_host:-}" ]]; then host_diff=1; fi
  # values.yaml lagging the template (a bridge, the workbench block) is an
  # update too: it is what `apply` converges, and without this line an
  # up-to-date box could only get it from a root shell. Guarded so the diffs
  # self-test, which extracts this function alone, is unaffected.
  if declare -F ensure_appliance_values >/dev/null && ensure_appliance_values --check; then values_diff=1; fi
  if [[ "$values_diff" == 1 ]]; then info "config values : behind the template (bridges / workbench / browser / OnlyOffice image) — converged on apply"; fi
  # The tunnel's Traefik entrypoint (lib/ingress.sh), same idea: READ here,
  # converged by `apply` only (it restarts Traefik). Guarded like the line above.
  if declare -F public_ingress_missing >/dev/null && public_ingress_missing; then ingress_diff=1; fi
  if [[ "$ingress_diff" == 1 ]]; then info "ingress        : public entrypoint :${PUBLIC_INGRESS_PORT:-8443} missing — added on apply (Traefik restarts once)"; fi

  # A channel BEHIND the box is not an update, but it is worth saying out loud:
  # it usually means the channel has not been rolled since this box was built,
  # and someone is waiting for a fix that is already installed here.
  local behind=""
  if [[ -n "$cur_chart" ]] && ver_gt "$cur_chart" "$want_chart"; then
    behind="chart $want_chart < $cur_chart"
  fi
  if [[ -n "$cur_app" && "$leaving_beta" == 0 ]] && ver_gt "$cur_app" "$want_app"; then
    behind="${behind:+$behind; }app $want_app < $cur_app"
  fi
  if [[ -n "$behind" ]]; then
    info "channel is BEHIND this box ($behind) — not offered as an update."
  fi

  # One-line human summary of what's available.
  local parts=()
  [[ "$chart_diff" == 1 ]] && parts+=("chart ${cur_chart:-?} -> $want_chart")
  [[ "$app_diff"   == 1 ]] && parts+=("app ${cur_app:-?} -> $want_app$( [[ "$leaving_beta" == 1 ]] && printf ' (leaving beta)' || true )")
  [[ "$vllm_diff"  == 1 ]] && parts+=("vLLM image -> $want_vllm")
  [[ "$host_diff"  == 1 ]] && parts+=("host layer (model switch, transcription) -> ${want_host:0:12}")
  [[ "$values_diff" == 1 ]] && parts+=("configuration (values.yaml: bridges, workbench, agents' browser, OnlyOffice image)")
  [[ "${ingress_diff:-0}" == 1 ]] && parts+=("public ingress entrypoint (:${PUBLIC_INGRESS_PORT:-8443})")
  [[ "$UPDATE_SOURCE" == "usb" && ${#parts[@]} -gt 0 ]] && parts+=("from USB package")
  summary_line="$(IFS='; '; echo "${parts[*]}")"
}

# Full pipeline shared by check / apply / scan-usb.
survey() {
  read_current_state
  fetch_manifest_online || true
  load_offline_source
  resolve_target
  compute_diffs
}

up_to_date() { [[ "$chart_diff" == 0 && "$vllm_diff" == 0 && "$app_diff" == 0 && "${host_diff:-0}" == 0 && "${values_diff:-0}" == 0 && "${ingress_diff:-0}" == 0 ]]; }

# --- Offline package: verification + staging -----------------------------------
# Layout produced by tools/build-offline-package.sh:
#   manifest.json          flat JSON, same keys as channel.json + min_from_version
#   SHA256SUMS             covers EVERY other file, manifest.json included
#   SHA256SUMS.sig         raw Ed25519 signature over SHA256SUMS
#   chart/<name>-<ver>.tgz
#   images/*.tar           containerd/docker image exports
#   scripts/update.sh      the updater this package expects (see self_update)
#
# ONE signature, over SHA256SUMS. Everything else derives its authenticity from
# a checksum line in that signed file — so there is never a question of which
# signature is authoritative, and a file the builder forgot to list simply is
# not trusted. Verification is all-or-nothing: one bad byte anywhere and the
# whole package is refused.
pkg_error=""

# Accept either a package root or a drive whose top level holds exactly one
# (the "plug the key in and we find it" case: `./` on the drive).
pkg_root() { # pkg_root MOUNT  -> prints the package root
  local m="$1" d
  [[ -f "$m/manifest.json" ]] && { printf '%s' "$m"; return 0; }
  for d in "$m"/suite366-update-*/; do
    [[ -f "$d/manifest.json" ]] && { printf '%s' "${d%/}"; return 0; }
  done
  return 1
}

pkg_verify() { # pkg_verify ROOT — sets pkg_* on success, pkg_error on failure
  local root="$1" f
  pkg_error=""
  pkg_chart=""; pkg_app=""; pkg_vllm=""; pkg_channel=""; pkg_notes=""; pkg_min_from=""; pkg_host_sha=""

  ensure_package_public_key
  for f in manifest.json SHA256SUMS SHA256SUMS.sig; do
    [[ -s "$root/$f" ]] || { pkg_error="incomplete package: $f missing"; return 1; }
  done
  # 0. Nothing but regular files and directories. `find -type f` below cannot
  #    see a symlink, so a signed package with `images/zz.tar -> /some/path`
  #    or `scripts/host-layer.sh -> /opt/suite366/updates/x` (pod-writable)
  #    added beside the real files passed every later check and was then
  #    imported or executed as root through the link. Reviewed 2026-10-13.
  if [[ -n "$(find "$root" ! -type f ! -type d -print -quit 2>/dev/null)" ]]; then
    pkg_error="package contains a symlink or a special file — refused"; return 1
  fi

  # 1. Is the checksum list itself authentic?
  if ! verify_sig "$root/SHA256SUMS" "$root/SHA256SUMS.sig"; then
    pkg_error="signature check failed — package not signed by this appliance's key"; return 1
  fi
  # 2. Is the manifest actually covered by it? (a manifest outside SHA256SUMS
  #    would be attacker-controlled while everything else verified fine)
  if ! grep -qE '[[:space:]]\*?\./?manifest\.json$' "$root/SHA256SUMS"; then
    pkg_error="manifest.json is not covered by the signed SHA256SUMS"; return 1
  fi
  # 3. Does every listed file match?
  if ! ( cd "$root" && sha256sum -c --strict --quiet SHA256SUMS ) >/dev/null 2>&1; then
    pkg_error="checksum mismatch — package corrupt or truncated"; return 1
  fi

  # 3b. sha256sum -c validates every file it LISTS, but is SILENT about files
  #     that are present and NOT listed — and import_package_images globs
  #     images/*.tar / docker-images/*.tar, so an unsigned tar dropped in beside
  #     the real ones would be imported while every check above still passed.
  #     Require the present set to equal the signed set exactly, nothing extra.
  local listed present
  listed="$(sed 's/^[0-9a-f]\{64\} [ *]//' "$root/SHA256SUMS" | sort)"
  present="$( ( cd "$root" && find . -type f ! -name SHA256SUMS ! -name SHA256SUMS.sig ) | sort )"
  if [[ "$listed" != "$present" ]]; then
    pkg_error="extra file(s) not covered by the signed SHA256SUMS"; return 1
  fi

  local mf; mf="$(cat "$root/manifest.json")"
  pkg_channel="$(json_get channel        <<<"$mf")"
  pkg_chart="$(json_get chart_version    <<<"$mf")"
  pkg_app="$(json_get app_version        <<<"$mf")"
  if ! validate_target_fields pkg "$pkg_chart" "$pkg_app" "$pkg_vllm" || ! valid_sha256 "$pkg_host_sha"; then
    pkg_error="${pkg_error:-refusing pkg: malformed sha256 pin}"; return 1
  fi
  pkg_vllm="$(json_get vllm_image        <<<"$mf")"
  pkg_notes="$(json_get notes            <<<"$mf")"
  pkg_min_from="$(json_get min_from_version <<<"$mf")"
  # Optional: packages built before the host layer existed ship none. Its hash
  # is what the stamp on the box is compared with, and SHA256SUMS already vouches
  # for the file.
  if [[ -s "$root/scripts/host-layer.sh" ]]; then
    pkg_host_sha="$(sha256sum "$root/scripts/host-layer.sh" | awk '{print $1}')"
  fi
  [[ -n "$pkg_chart" && -n "$pkg_app" ]] \
    || { pkg_error="manifest lacks chart_version / app_version"; return 1; }

  # Exactly one chart archive, or `helm upgrade` would be ambiguous.
  local charts=( "$root"/chart/*.tgz )
  [[ -f "${charts[0]:-}" ]] || { pkg_error="no chart archive under chart/"; return 1; }
  [[ ${#charts[@]} -eq 1 ]] || { pkg_error="${#charts[@]} chart archives found, expected 1"; return 1; }

  # 4. Version policy. A strict downgrade is refused outright: rolling the app
  #    backwards past a Prisma migration is not recoverable from the UI.
  if [[ -n "$cur_app" ]] && ver_gt "$cur_app" "$pkg_app"; then
    pkg_error="package targets app $pkg_app but $cur_app is installed (downgrade refused)"; return 1
  fi
  if [[ -n "$pkg_min_from" && -n "$cur_app" ]] && ver_gt "$pkg_min_from" "$cur_app"; then
    pkg_error="package requires app >= $pkg_min_from first (installed: $cur_app)"; return 1
  fi
  return 0
}

# Copy a verified package off the removable drive, then re-verify the COPY: a
# key pulled mid-copy, or a drive that lies about writes, both show up here.
pkg_stage() { # pkg_stage ROOT
  local root="$1" need avail
  # `|| true` guards: a failing pipeline inside an assignment would abort the
  # whole script under `set -e` (see the same note in lib/preflight.sh).
  need="$(du -sk "$root" 2>/dev/null | cut -f1 || true)"; need="${need:-0}"
  avail="$(df -Pk "$DATA_DIR" 2>/dev/null | awk 'NR==2{print $4}' || true)"; avail="${avail:-0}"
  if (( avail < need * 12 / 10 )); then
    pkg_error="not enough free space in $DATA_DIR ($((need/1024)) MiB needed, $((avail/1024)) MiB free)"
    return 1
  fi
  mkdir -p "$OFFLINE_DIR"; chmod 0700 "$OFFLINE_DIR"
  rm -rf "$OFFLINE_PKG.new"
  log "Staging package into $OFFLINE_PKG ($((need/1024)) MiB)"
  cp -a "$root/." "$OFFLINE_PKG.new/" || { pkg_error="copy from the drive failed"; return 1; }
  # The whole verification again, on the COPY: the signature was checked on
  # the drive, and a device can serve other bytes the second time it is read
  # (TOCTOU). What is applied is what was verified, or nothing.
  if ! pkg_verify "$OFFLINE_PKG.new"; then
    rm -rf "$OFFLINE_PKG.new"
    pkg_error="staged copy failed verification (${pkg_error}) — drive removed or swapped mid-copy?"; return 1
  fi
  rm -rf "$OFFLINE_PKG"
  mv "$OFFLINE_PKG.new" "$OFFLINE_PKG"
  return 0
}

do_scan_usb() { # do_scan_usb MOUNT
  local mount="${1:-}"
  [[ -n "$mount" ]] || die "scan-usb needs a directory (usage: update.sh scan-usb /mnt/key)"
  [[ -d "$mount" ]] || die "not a directory: $mount"

  read_current_state
  load_offline_source

  local root
  if ! root="$(pkg_root "$mount")"; then
    info "no offline package found under $mount — nothing to do."
    return 0
  fi
  log "Offline package found: $root"
  usb_label="$(basename "$root")"

  if pkg_verify "$root"; then
    usb_channel="$pkg_channel"; usb_chart="$pkg_chart"; usb_app="$pkg_app"
    usb_vllm="$pkg_vllm";       usb_notes="$pkg_notes"; usb_host_sha="$pkg_host_sha"
    if pkg_stage "$root"; then
      usb_verified_at="$(now_utc)"
      write_offline_source ready ""
      log "Package verified and staged: app $pkg_app, chart $pkg_chart"
      logger -t suite366-update "offline package staged: $usb_label (app $pkg_app)" 2>/dev/null || true
    else
      write_offline_source rejected "$pkg_error"
      warn "Package REJECTED: $pkg_error"
      logger -t suite366-update "offline package rejected: $usb_label ($pkg_error)" 2>/dev/null || true
    fi
  else
    # Keep the versions we could not trust out of state.json.
    usb_channel=""; usb_chart=""; usb_app=""; usb_vllm=""; usb_notes=""; usb_verified_at=""; usb_host_sha=""
    write_offline_source rejected "$pkg_error"
    warn "Package REJECTED: $pkg_error"
    logger -t suite366-update "offline package rejected: $usb_label ($pkg_error)" 2>/dev/null || true
  fi

  # Refresh the app-facing state either way: a rejection must be visible in the
  # UI, not just in the journal.
  fetch_manifest_online || true
  load_offline_source
  resolve_target
  compute_diffs
  if up_to_date; then write_state_json 0; else write_state_json 1; fi
}

# --- check (notify-only) -------------------------------------------------------
notify() {
  consume_trigger check-requested
  if [[ "${UPDATE_SOURCE:-none}" == "none" ]]; then
    # Neither source usable. Report it as a failed check rather than "up to
    # date" — silently claiming health while blind is how a fleet drifts.
    warn "Update check inconclusive: ${online_error:-no source}${usb_error:+ / USB: $usb_error}"
    rm -f "$MARKER"
    write_state_json 0
    return 0
  fi
  if up_to_date; then
    log "Up to date (chart ${cur_chart:-?}, app ${cur_app:-?}, channel ${channel:-?})."
    rm -f "$MARKER"
    write_state_json 0
    return 0
  fi
  warn "UPDATE AVAILABLE (channel ${channel:-?}): $summary_line"
  ( umask 077
    cat > "$MARKER" <<EOF
Suite 366 update available — channel ${channel:-?}
  $summary_line
Apply with:  sudo $DATA_DIR/update.sh apply
EOF
  )
  write_state_json 1
  logger -t suite366-update "update available: $summary_line" 2>/dev/null || true
  if [[ -n "$UPDATE_WEBHOOK" ]]; then
    curl -fsS -m 10 -H 'Content-Type: application/json' \
      -d "{\"text\":\"Suite 366 update available ($(hostname)): $summary_line\"}" \
      "$UPDATE_WEBHOOK" >/dev/null 2>&1 \
      && info "webhook notified." || warn "webhook POST failed (non-blocking)."
  fi
  info "Run 'sudo $DATA_DIR/update.sh apply' to upgrade (or use the app's admin UI)."
}

# --- apply ---------------------------------------------------------------------
# --- values.yaml: every app <-> host bridge, IN PLACE ------------------------------
# The app hides a feature whose hostPath bridge is missing (update, backup, the
# model page, remote access). install.sh renders all five from the template;
# a box installed earlier keeps the values.yaml of its day, and `helm upgrade`
# from a NEWER chart does not add what values.yaml does not say. Seen on a
# client Spark at app 1.11.7 with no model page: the bridge only install.sh knew.
#
# In place, not as a `-f` overlay: switch-model.sh (and any operator) runs
# `helm upgrade -f values.yaml` on its own, and an overlay it does not know
# about would silently fall off the release at that moment. One file, every
# writer sees the same thing. The legacy overlay of the update bridge is folded
# in and removed. Idempotent: returns 0 when something was added, 1 when not.
#
# `config.VLLM_MODEL_TRANSCRIPTION` rides along: the app reads it from the
# ConfigMap, and it must exist — empty for a profile without transcription —
# before switch-model.sh can keep it in step. Its value follows the profile
# the box runs (llm/profiles.sh), which is why the host layer is laid down
# BEFORE this runs.
#
# So does `sandbox.workbench`: the per-user workbench landed in the template on
# 2026-08-05 and the chart defaults it OFF, so every box installed before that
# date runs 1.11.x with `workbenchEnabled: false` and no way to turn it on from
# an update — the pin rewrite above only touches lines that exist. The block is
# added whole when absent, pinned on the app version this apply installs, and
# never edited when present: an admin who turned it off keeps it off.
#
# And the top-level `browser:` block (agents' web browser, chart drive >=
# 0.11.0), on the same terms: added whole when absent, never edited when
# present. A chart older than 0.11.0 ignores it. Its API address is the node-ip
# of /etc/rancher/k3s/config.yaml (the stable internal IP); without one the
# chart reads the `kubernetes` EndpointSlice at upgrade time.
#
# And `config.PERSONIA_VOICE_CALL_ENABLED` (PersonIA voice call, suite-366
# #1253): added "true" right after VLLM_MODEL_TRANSCRIPTION when absent, never
# edited when present: an admin who set it "false" keeps it off. Inert on an
# app that predates the call; each PersonIA still has its own switch, off.
detect_stt_model() { # -> the transcription model the box's profile serves, or empty
  local envf="$DATA_DIR/llm/.env" profiles="$DATA_DIR/llm/profiles.sh" prof model
  [[ -f "$envf" && -f "$profiles" ]] || return 0
  prof="$(sed -n 's/^LLM_PROFILE=//p' "$envf" | head -1)"
  model="$(sed -n 's/^LLM_MODEL=//p' "$envf" | head -1)"
  ( set +u
    # shellcheck disable=SC1090
    source "$profiles" 2>/dev/null || exit 0
    if [[ -z "$prof" ]]; then
      for p in ${LLM_PROFILES:-}; do
        if llm_profile_apply "$p" base tag 2>/dev/null && [[ "${LLM_P_MODEL:-}" == "$model" ]]; then prof="$p"; break; fi
      done
    fi
    [[ -n "$prof" ]] || exit 0
    llm_profile_apply "$prof" base tag 2>/dev/null && printf '%s' "${LLM_P_STT_MODEL:-}" ) || true
}

extra_vals=()
# `--check`: report what WOULD be added and write nothing — what `check` uses
# to offer the convergence as an update, so an up-to-date box gets the Apply
# button in the UI instead of a root shell.
ensure_appliance_values() { # ensure_appliance_values [--check] -> 0 changed/would change, 1 nothing
  local vals="$DATA_DIR/values.yaml" out stt d check=0
  [[ "${1:-}" == "--check" ]] && check=1
  [[ -f "$vals" ]] || return 1
  if ! have python3; then
    [[ "$check" == 1 ]] || warn "python3 missing — values.yaml bridges NOT converged (the model page stays hidden)."
    return 1
  fi
  stt="$(detect_stt_model)"
  out="$(DATA_DIR="$DATA_DIR" STT_MODEL="$stt" APP_VERSION="${want_app:-${cur_app:-}}" ONLYOFFICE_IMAGE="${ONLYOFFICE_IMAGE:-}" K3S_CONFIG="${K3S_CONFIG:-/etc/rancher/k3s/config.yaml}" CHECK_ONLY="$check" python3 - "$vals" <<'PY'
import os, re, sys
path = sys.argv[1]
data_dir = os.environ["DATA_DIR"]
stt = os.environ.get("STT_MODEL", "")
app_version = os.environ.get("APP_VERSION", "")
onlyoffice_image = os.environ.get("ONLYOFFICE_IMAGE", "")
check_only = os.environ.get("CHECK_ONLY", "0") == "1"
text = open(path, encoding="utf-8").read()
lines = text.split("\n")
if lines and lines[-1] == "":
    lines.pop()
# name, env var, mount path, host dir -- the five bridges values.yaml renders.
BRIDGES = [
    ("appliance-update", "APPLIANCE_UPDATE_DIR", "/appliance-update", "updates"),
    ("support-access",   "SUPPORT_ACCESS_DIR",   "/support-access",   "support"),
    ("appliance-backup", "APPLIANCE_BACKUP_DIR", "/appliance-backup", "backup"),
    ("appliance-llm",    "APPLIANCE_LLM_DIR",    "/appliance-llm",    "llm-state"),
    ("appliance-remote", "APPLIANCE_REMOTE_DIR", "/appliance-remote", "remote"),
]
def item(kind, b):
    name, env, mount, sub = b
    if kind == "extraEnv":
        return ["  - name: " + env, "    value: " + mount]
    if kind == "extraVolumeMounts":
        return ["  - name: " + name, "    mountPath: " + mount]
    return ["  - name: " + name, "    hostPath:", "      path: " + data_dir + "/" + sub, "      type: DirectoryOrCreate"]
def marker(kind, b):
    return "name: " + (b[1] if kind == "extraEnv" else b[0])
def region(key):
    """(index of the top-level key line, end index exclusive), or (None, None)."""
    for i, l in enumerate(lines):
        if re.match(r"^" + re.escape(key) + r":\s*(\[\]\s*)?(#.*)?$", l):
            j = i + 1
            while j < len(lines) and (lines[j] == "" or lines[j].startswith(" ") or lines[j].startswith("#")):
                j += 1
            return i, j
    return None, None
added = 0
for kind in ("extraEnv", "extraVolumeMounts", "extraVolumes"):
    i, j = region(kind)
    if i is None:
        lines.append("")
        lines.append(kind + ":")
        for b in BRIDGES:
            lines.extend(item(kind, b)); added += 1
        continue
    if re.match(r"^" + re.escape(kind) + r":\s*\[\]", lines[i]):
        lines[i] = kind + ":"
    body = "\n".join(lines[i:j])
    ins = []
    for b in BRIDGES:
        if marker(kind, b) not in body:
            ins.extend(item(kind, b)); added += 1
    lines[i + 1:i + 1] = ins
# sandbox.workbench: the whole block, as the template renders it, when the
# sandbox block has none. Placed right after `runnerImage:` (or after the key
# line) so it reads like a fresh render; two-space children of `sandbox:`.
si, sj = region("sandbox")
if si is not None and app_version and not any(re.match(r"^  workbench:", l) for l in lines[si:sj]):
    at = si + 1
    for k in range(si + 1, sj):
        if re.match(r"^  runnerImage:", lines[k]):
            at = k + 1
    lines[at:at] = [
        "  workbench:",
        "    enabled: true",
        "    runnerImage: ghcr.io/scriptor-group/suite-366-workbench-runner:" + app_version,
        "    pullPolicy: IfNotPresent",
        "    storageClass: local-path",
        "    limits:",
        '      idleStopMs: "7200000"',
        # Several organisations on one box: without a cap one of them can
        # take the whole pod quota. Only when the block is created here; a
        # box that already has it keeps whatever its operator set.
        '      maxPerOrg: "8"',
        "    resourceQuota:",
        '      pods: "10"',
        '      requestsCpu: "4"',
        '      requestsMemory: "4Gi"',
        '      limitsCpu: "20"',
        '      limitsMemory: "40Gi"',
        '      persistentVolumeClaims: "30"',
        '      requestsStorage: "300Gi"',
    ]
    added += 1
# The two idle limits, QUOTED: Helm 3.21.1 renders a plain 1800000 as "1.8e+06"
# and sandbox-api's parseInt makes 1 ms of it -- every session and workbench
# then dies at the reaper's first pass. A string renders verbatim on every
# Helm. Added under sandbox.limits and sandbox.workbench.limits when absent,
# never edited when present (an operator may have tuned them).
def sub_block(start, end, indent):
    # Lines after `start` that belong to the mapping opened there (deeper than `indent`).
    j = start + 1
    while j < end and (lines[j] == "" or lines[j].startswith(" " * (indent + 1)) or lines[j].lstrip().startswith("#")):
        j += 1
    return j
def ensure_quoted_limit(parent_start, parent_end, indent, key, value):
    # Within a mapping (children at `indent`), make sure `limits:` holds key: "value". 1 when added.
    global lines
    pad = " " * indent
    for k in range(parent_start + 1, parent_end):
        if re.match(r"^" + pad + r"limits:\s*$", lines[k]):
            lend = sub_block(k, parent_end, indent)
            if any(re.match(r"^" + pad + r"  " + re.escape(key) + r":", l) for l in lines[k:lend]):
                return 0
            lines[k + 1:k + 1] = [pad + "  " + key + ': "' + value + '"']
            return 1
    lines[parent_start + 1:parent_start + 1] = [pad + "limits:", pad + "  " + key + ': "' + value + '"']
    return 1
si, sj = region("sandbox")
if si is not None:
    added += ensure_quoted_limit(si, sj, 2, "idleTimeoutMs", "1800000")
    si, sj = region("sandbox")
    for k in range(si + 1, sj):
        if re.match(r"^  workbench:\s*$", lines[k]):
            added += ensure_quoted_limit(k, sub_block(k, sj, 2), 4, "idleStopMs", "7200000")
            break
# browser: the whole block, as the template renders it, when the file has none.
# Appended at the end (a top-level key). Present = left alone (an admin who set
# `enabled: false` keeps it off).
if app_version and not any(re.match(r"^browser:", l) for l in lines):
    node_ip = ""
    try:
        for l in open(os.environ.get("K3S_CONFIG", "/etc/rancher/k3s/config.yaml"), encoding="utf-8"):
            m = re.match(r'^node-ip:\s*"?([0-9.]+)"?\s*$', l)
            if m:
                node_ip = m.group(1)
                break
    except OSError:
        pass
    block = [
        "",
        "# Agents' web browser (chart drive >= 0.11.0), added by update.sh: see the",
        "# template's values.yaml for the details. Images follow image.tag.",
        "browser:",
        "  enabled: true",
        "  singleNode: true",
        "  live:",
        "    enabled: true",
        "  hostUsers: false",
        "  maxSessions: 4",
        "  maxPerOrg: 4",
        "  maxPerUser: 2",
    ]
    if node_ip:
        block += ["  networkPolicy:", '    apiserverCidrs: ["' + node_ip + '/32"]']
    while lines and lines[-1] == "":
        lines.pop()
    lines.extend(block)
    added += 1
# browser.egress: the sub-block, when an ENABLED browser block has none. The
# chart's default neverCidrs is every private range, under which no intranet
# can ever be opened; a box narrows it to what must never open here — the pod
# and Service ranges and the node. That alone opens nothing: a private address
# still needs an allowHosts entry (the proxy) and an intranetCidrs network (the
# NetworkPolicy), both written by `update.sh browser-egress` only. Not added
# without the node's address: the proxy refuses to start when neverCidrs does
# not cover it. Present = left alone.
bi, bj = region("browser")
if bi is not None and any(re.match(r"^  enabled:\s*true\b", l) for l in lines[bi:bj]) \
        and not any(re.match(r"^  egress:", l) for l in lines[bi:bj]):
    k3s = {"node-ip": "", "cluster-cidr": "10.42.0.0/16", "service-cidr": "10.43.0.0/16"}
    try:
        for l in open(os.environ.get("K3S_CONFIG", "/etc/rancher/k3s/config.yaml"), encoding="utf-8"):
            m = re.match(r'^(node-ip|cluster-cidr|service-cidr):\s*"?([0-9./]+)"?\s*$', l)
            if m:
                k3s[m.group(1)] = m.group(2)
    except OSError:
        pass
    if k3s["node-ip"]:
        at = bi + 1
        for k in range(bi + 1, bj):
            if lines[k].startswith("  "):
                at = k + 1
        lines[at:at] = [
            "  # Egress proxy (chart drive >= 0.12.0), added by update.sh. neverCidrs: the",
            "  # cluster and the node, never openable. The three other keys belong to",
            "  # `update.sh browser-egress` (Appliance -> Agents' browser in the app).",
            "  egress:",
            '    neverCidrs: "%s,%s,%s/32"' % (k3s["cluster-cidr"], k3s["service-cidr"], k3s["node-ip"]),
            '    allowHosts: ""',
            "    intranetCidrs: []",
            '    denyCidrs: ""',
        ]
        added += 1
# rclone: the remote-storage sidecar (chart drive >= 0.13.0), the whole block
# as the template renders it, appended at the end when the file has none.
# Present = left alone (an admin who set `enabled: false` keeps it off).
if app_version and not any(re.match(r"^rclone:", l) for l in lines):
    while lines and lines[-1] == "":
        lines.pop()
    lines.extend([
        "",
        "# Remote storages (chart drive >= 0.13.0), added by update.sh: see the",
        "# template's values.yaml for the details. NFS exports go under hostPath.",
        "rclone:",
        "  enabled: true",
        "  localVolumes:",
        "    hostPath: " + data_dir + "/remote-storage",
        "    readOnly: true",
    ])
    added += 1
# Deliberately NOT converged here: `config.APPLIANCE_ADMIN_EMAIL` and
# `config.APPLIANCE_CLAIM_LAN_ONLY` (both only gate the FIRST organisation of a
# virgin box — every box that runs this has one already, and adding either
# would misdescribe the box) and `secrets:` (the instance licence is
# provisioned by `update.sh license set`, never guessed).
ci, cj = region("config")
if ci is not None:
    if not any(re.match(r"^\s+VLLM_MODEL_TRANSCRIPTION:", l) for l in lines[ci:cj]):
        at = ci + 1
        for k in range(ci + 1, cj):
            if re.match(r"^\s+VLLM_MODEL_EMBEDDING:", lines[k]):
                at = k + 1
        lines[at:at] = ['  VLLM_MODEL_TRANSCRIPTION: "' + stt + '"']
        added += 1
# config.PERSONIA_VOICE_CALL_ENABLED: on when absent, left alone when present.
ci, cj = region("config")
if ci is not None:
    if not any(re.match(r"^\s+PERSONIA_VOICE_CALL_ENABLED:", l) for l in lines[ci:cj]):
        at = ci + 1
        for k in range(ci + 1, cj):
            if re.match(r"^\s+VLLM_MODEL_TRANSCRIPTION:", lines[k]):
                at = k + 1
        lines[at:at] = ['  PERSONIA_VOICE_CALL_ENABLED: "true"']
        added += 1
# onlyoffice.image: the upstream image (any tag) or an older tag of ours moves
# to ONLYOFFICE_IMAGE -- upstream reinstalls its AI plugin at every pod start.
# Any other image is an operator's choice and is left alone.
oi, oj = region("onlyoffice")
if onlyoffice_image and oi is not None:
    for k in range(oi + 1, oj):
        m = re.match(r'^(  image:\s*)"?((?:docker\.io/)?onlyoffice/documentserver|ghcr\.io/scriptor-group/suite-366-onlyoffice)(:[^"\s#]*)?"?(.*)$', lines[k])
        if m:
            if m.group(2) + (m.group(3) or "") != onlyoffice_image:
                lines[k] = m.group(1) + onlyoffice_image + m.group(4)
                added += 1
            break
new = "\n".join(lines) + "\n"
if new != text:
    if not check_only:
        open(path, "w", encoding="utf-8").write(new)
    print("changed: %d entr%s added" % (added, "y" if added == 1 else "ies"))
else:
    print("unchanged")
PY
)" || { [[ "$check" == 1 ]] || warn "could not converge values.yaml: $out"; return 1; }
  if [[ "$check" == 1 ]]; then
    case "$out" in changed*) return 0 ;; *) return 1 ;; esac
  fi
  # The host dirs behind the bridges, owned like install.sh makes them (the pod
  # is uid/gid 1001 and k8s does not fsGroup-chown a hostPath).
  for d in updates support backup remote llm-state; do
    mkdir -p "$DATA_DIR/$d"
    chown "root:$APP_GID" "$DATA_DIR/$d" 2>/dev/null || true   # not root under the self-test
    chmod 0770 "$DATA_DIR/$d" 2>/dev/null || true
  done
  # The rclone pod's volumes, like lib/suite.sh makes them: read by the pod,
  # never written by it.
  mkdir -p "$DATA_DIR/remote-storage"
  chown "root:$APP_GID" "$DATA_DIR/remote-storage" 2>/dev/null || true
  chmod 0750 "$DATA_DIR/remote-storage" 2>/dev/null || true
  if [[ -f "$DATA_DIR/values-appliance-update.yaml" ]]; then
    rm -f "$DATA_DIR/values-appliance-update.yaml"
    info "legacy values-appliance-update.yaml overlay removed (folded into values.yaml)."
  fi
  case "$out" in
    changed*) info "values.yaml: $out (app <-> host bridges)"; return 0 ;;
    *) return 1 ;;
  esac
}

# --- the host layer: fetch, verify, lay down, converge --------------------------
# Same trust ladder as backup.sh, for the same reason: switch-model.sh runs as
# root and rewrites the vLLM stack. Key present + signed manifest + matching
# hash -> lay down; anything else -> REFUSE. The key is always present since
# 2026-10-13 (ensure_package_public_key): there is no TLS-only rung any more.
# Staging (files on disk) and applying (containers, units) are separate so
# that the compose in place is the NEW one before any container is recreated:
# on a legacy compose a base-image move would drag the LLM along with it.
host_layer_new_sha=""
stage_host_layer_online() {
  ensure_package_public_key
  local strict=1
  if [[ "$strict" == 1 ]]; then
    if [[ "${online_signed:-0}" != "1" ]]; then
      warn "not laying down the host layer: the channel manifest was not signature-verified."; return 1
    fi
    if [[ -z "${online_host_sha:-}" ]]; then
      warn "not laying down the host layer: the signed manifest carries no host_layer_sha256."
      warn "  Publish it with tools/sign-channel.sh, or this box keeps the host side it was installed with."
      return 1
    fi
  fi
  local tmp; tmp="$(mktemp)"
  if ! curl -fsSL -m 60 "$HOST_LAYER_URL" -o "$tmp" || [[ ! -s "$tmp" ]]; then
    warn "could not fetch host-layer.sh from $HOST_LAYER_URL (non-blocking)."; rm -f "$tmp"; return 1
  fi
  local got; got="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "$strict" == 1 && "$got" != "$online_host_sha" ]]; then
    warn "REFUSING host-layer.sh from $HOST_LAYER_URL — hash does not match the signed manifest."
    warn "  expected $online_host_sha"
    warn "  got      $got"
    rm -f "$tmp"; return 1
  fi
  local origin="$HOST_LAYER_URL"
  [[ "$strict" == 1 ]] && origin="$origin (signature-verified)"
  stage_host_layer_file "$tmp" "$got" "$origin"
  local rc=$?; rm -f "$tmp"; return $rc
}
stage_host_layer_from_package() {
  local src="$OFFLINE_PKG/scripts/host-layer.sh"
  [[ -s "$src" ]] || { warn "the staged package ships no host-layer.sh — host side left as is."; return 1; }
  stage_host_layer_file "$src" "$(sha256sum "$src" | awk '{print $1}')" "the signed package"
}
stage_host_layer_file() { # stage_host_layer_file FILE SHA ORIGIN
  if ! bash -n "$1" 2>/dev/null; then warn "host-layer.sh does not parse — not laid down."; return 1; fi
  log "Laying down the host layer from $3"
  if ! bash "$1" extract "$DATA_DIR"; then
    warn "host-layer.sh could not unpack into $DATA_DIR — host side left as is."; return 1
  fi
  host_layer_new_sha="$2"
  info "switch-model.sh + llm/ updated (bundle ${2:0:12})."
}
# Recreates what the new compose or the new base image changed, in ONE pass,
# through the operator script that owns the stack. The stamp is written only
# when convergence succeeded, so a failed run is retried by the next apply.
apply_host_layer() { # apply_host_layer STAGED(0|1) VLLM_MOVED(0|1)
  local sw="$DATA_DIR/switch-model.sh"
  if [[ -x "$sw" && -f "$DATA_DIR/llm/profiles.sh" ]]; then
    log "Converging the vLLM host side (switch-model.sh converge)"
    if DATA_DIR="$DATA_DIR" "$sw" converge; then
      if [[ "$1" == 1 && -n "$host_layer_new_sha" ]]; then
        printf '%s\n' "$host_layer_new_sha" > "$HOST_LAYER_STAMP"; chmod 0644 "$HOST_LAYER_STAMP"
        cur_host="$host_layer_new_sha"; host_diff=0
        info "host layer stamped ${host_layer_new_sha:0:12}."
      fi
    else
      warn "host-side convergence reported errors — the stamp is NOT written; the next apply retries."
      apply_step_warn
      warn "  Details: sudo $sw converge"
    fi
  elif [[ "$2" == 1 ]]; then
    # No host layer on this box (a fetch that was refused): the pre-bundle
    # behaviour, a plain recreate on the new image. Offline: the image is
    # already loaded, so `pull` would only fail.
    local vllm_ok=0
    if [[ "$UPDATE_SOURCE" == "usb" ]]; then
      ( cd "$DATA_DIR/llm" && docker compose up -d ) && vllm_ok=1
    else
      ( cd "$DATA_DIR/llm" && docker compose pull && docker compose up -d ) && vllm_ok=1
    fi
    if [[ "$vllm_ok" == 1 ]]; then info "vLLM containers recreated."
    else warn "vLLM image update failed — check: docker logs suite366-vllm-llm"; apply_step_warn; fi
  fi
}

# One helm roll, from whichever source is in play. Offline: the chart comes
# from the signed package as a local .tgz, so no `--version` (the archive IS
# the version) and no OCI pull.
roll_release() { # roll_release CHART_VERSION
  local vals="$DATA_DIR/values.yaml" chart_args=()
  if [[ "$UPDATE_SOURCE" == "usb" ]]; then
    local pkg_charts=( "$OFFLINE_PKG"/chart/*.tgz )
    [[ -f "${pkg_charts[0]:-}" ]] || die "staged package has no chart archive."
    chart_args=( "${pkg_charts[0]}" )
    info "chart from package: $(basename "${pkg_charts[0]}")"
  else
    chart_args=( "$CHART_REF" --version "$1" )
  fi
  helm upgrade "$RELEASE" "${chart_args[@]}" \
    -n "$NAMESPACE" -f "$vals" "${extra_vals[@]}" \
    --wait --timeout 15m \
    || die "helm upgrade failed — roll back with: sudo helm rollback $RELEASE -n $NAMESPACE"
}

# --- DNS: what the cluster's resolver forwards to, and what it must not -----------
# Two things left the box through CoreDNS that had no business outside it.
#
# 1. Where it forwards. CoreDNS forwards what it does not serve to the
#    nameservers of ITS resolv.conf, which the kubelet copies into the pod when
#    it creates it. k3s picks the file once, at start — and when the host has
#    no usable DNS server yet (the wifi comes up after k3s at boot), it writes
#    its own with `nameserver 8.8.8.8` and uses that until the next start.
#    CoreDNS then asks Google for every name, on any network, for ever: nothing
#    resolves on a site without Internet, the customer's intranet names never
#    do, and every lookup of the box is visible outside. Seen on gb10-812nqm4
#    and promaxgb10-6452 (2026-12-01).
#    So the kubelet is given a file of ours (`resolv-conf:` in the k3s
#    config, never k3s's choice again), holding the DNS servers of the
#    connected interface as systemd-resolved lists them, rewritten when that
#    list changes; and CoreDNS, whose copy is frozen at pod creation, is
#    restarted when its copy no longer matches.
#
# 2. What it forwards. A pod's resolv.conf says `ndots:5` and carries the
#    host's search domain after the cluster's. A name like
#    service-drive-app.suite366.svc.cluster.local has four dots: the resolver
#    tries it with every search suffix first, and the last one —
#    …svc.cluster.local.<the LAN's domain> — is not in the cluster zone, so
#    CoreDNS forwarded it. Every in-cluster call leaked the name of a service
#    to the upstream resolver. A `template` in the server block answers
#    NXDOMAIN to any name with `cluster.local.` in the middle: it never leaves.
#    It goes in the `coredns-custom` ConfigMap, which k3s's Corefile imports
#    and never rewrites.
K3S_CONFIG_FILE="${K3S_CONFIG:-/etc/rancher/k3s/config.yaml}"
DNS_UPSTREAM_FILE="${DNS_UPSTREAM_FILE:-$DATA_DIR/dns/resolv.conf}"
# Where the host's real upstream servers are listed. systemd-resolved's file
# first: /etc/resolv.conf is its stub (127.0.0.53), which a pod cannot reach.
DNS_SOURCES="${DNS_SOURCES:-/run/systemd/resolve/resolv.conf /etc/resolv.conf}"
COREDNS_SANDBOXES="${COREDNS_SANDBOXES:-/var/lib/rancher/k3s/agent/containerd/io.containerd.grpc.v1.cri/sandboxes}"

dns_usable_ns() { # dns_usable_ns ADDRESS -> prints 4 or 6 for a server CoreDNS can forward to, nothing otherwise
  local a="$1"
  if [[ "$a" =~ ^([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    # Loopback is CoreDNS itself from inside the pod (a forwarding loop, and
    # CoreDNS exits on one); link-local and multicast are not servers.
    case "$a" in 127.*|0.*|169.254.*) return 0 ;; esac
    (( 10#${BASH_REMATCH[1]} < 224 )) || return 0
    printf 4
  elif [[ "$a" == *:* && "$a" =~ ^[0-9A-Fa-f:.]+$ ]]; then
    # A scoped address (fe80::1%eth0) fails the test above; link-local ones
    # without a scope cannot be routed from a pod either.
    case "${a,,}" in ::1|::|fe8*|fe9*|fea*|feb*|ff*) return 0 ;; esac
    printf 6
  fi
}

# The file the kubelet hands to CoreDNS. IPv4 servers first and, when there is
# one, alone: the pod network is IPv4, and an IPv6 upstream CoreDNS cannot
# reach is one more server it has to learn is down. Three at most (the
# kubelet's limit). The search line is kept: a pod resolves a short intranet
# name the way the host does.
# With no server to name, a placeholder on the box itself (the node address,
# where nothing answers DNS): CoreDNS must still START, because it also serves
# the cluster's own names, and a file without a nameserver stops it. Exit
# status 1 says the result is that placeholder.
render_dns_upstream() { # render_dns_upstream NODE_IP -> resolv.conf on stdout; 0 real servers, 1 placeholder
  local node_ip="$1" src kw val rest fam v4=() v6=() search="" picked=() a
  for src in $DNS_SOURCES; do
    [[ -f "$src" && -r "$src" ]] || continue
    v4=(); v6=(); search=""
    while read -r kw val rest; do
      case "$kw" in
        nameserver)
          fam="$(dns_usable_ns "$val")"
          # The placeholder of an earlier run, read back from a host that
          # points at itself: not a server.
          if [[ "$val" == "$node_ip" ]]; then fam=""; fi
          case " ${v4[*]} ${v6[*]} " in *" $val "*) fam="" ;; esac
          if [[ "$fam" == 4 ]]; then v4+=("$val"); elif [[ "$fam" == 6 ]]; then v6+=("$val"); fi ;;
        search|domain)
          val="$val${rest:+ $rest}"
          if [[ -z "$search" && "$val" =~ ^[A-Za-z0-9._\ -]+$ ]]; then search="$val"; fi ;;
      esac
    done < "$src"
    if (( ${#v4[@]} + ${#v6[@]} > 0 )); then break; fi
  done
  if (( ${#v4[@]} > 0 )); then picked=("${v4[@]}"); else picked=("${v6[@]}"); fi
  printf '# Suite 366 — the DNS servers the cluster forwards to: those of the connected\n'
  printf '# interface, as systemd-resolved lists them. The kubelet reads this file (k3s\n'
  printf '# resolv-conf) and CoreDNS gets a copy. Written by `update.sh dns-upstream`:\n'
  printf '# an edit here is overwritten at the next change of network.\n'
  if (( ${#picked[@]} == 0 )); then
    printf '# No DNS server is known on this host: a placeholder on the box itself, where\n'
    printf '# nothing answers, so that CoreDNS starts and serves the cluster names.\n'
    printf 'nameserver %s\n' "$node_ip"
    return 1
  fi
  [[ -z "$search" ]] || printf 'search %s\n' "$search"
  for a in "${picked[@]:0:3}"; do printf 'nameserver %s\n' "$a"; done
}

dns_nameservers_of() { # dns_nameservers_of FILE -> its nameserver addresses, sorted, one line
  { awk '$1 == "nameserver" { print $2 }' "$1" 2>/dev/null || true; } | sort | tr '\n' ' '
}

k3s_node_ip() {
  local ip
  ip="$(sed -n 's/^node-ip:[[:space:]]*//p' "$K3S_CONFIG_FILE" 2>/dev/null | head -1 | tr -d "\"' ")" || true
  if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then printf '%s' "$ip"; fi
}

# Nothing better to say than what the file already holds: a boot where the
# network is not up yet must not replace yesterday's servers with a
# placeholder — on the same network they are still the right ones.
write_dns_upstream() { # -> 0 the file changed, 1 it did not, 2 it cannot be written (no node address)
  local ip tmp rc=0
  ip="$(k3s_node_ip)"
  [[ -n "$ip" ]] || return 2
  mkdir -p "$(dirname "$DNS_UPSTREAM_FILE")"
  tmp="$(mktemp "$DNS_UPSTREAM_FILE.XXXXXX")" || return 2
  render_dns_upstream "$ip" > "$tmp" || rc=1
  chmod 0644 "$tmp"
  if [[ "$rc" == 1 && -f "$DNS_UPSTREAM_FILE" && ! -L "$DNS_UPSTREAM_FILE" \
        && -n "$(dns_nameservers_of "$DNS_UPSTREAM_FILE" | tr -d ' ')" \
        && "$(dns_nameservers_of "$DNS_UPSTREAM_FILE")" != "$ip " ]]; then
    rm -f "$tmp"; return 1
  fi
  if [[ -f "$DNS_UPSTREAM_FILE" && ! -L "$DNS_UPSTREAM_FILE" ]] && cmp -s "$tmp" "$DNS_UPSTREAM_FILE"; then
    rm -f "$tmp"; return 1
  fi
  mv -f "$tmp" "$DNS_UPSTREAM_FILE"
  return 0
}

cluster_answers() { kc --request-timeout=5s get --raw /readyz >/dev/null 2>&1; }

# The path the running kubelet reads, from the kubelet itself (it is embedded
# in k3s: no command line to look at).
kubelet_resolv_conf() {
  local node
  node="$(kc --request-timeout=5s get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)" || return 0
  [[ -n "$node" ]] || return 0
  { kc --request-timeout=5s get --raw "/api/v1/nodes/$node/proxy/configz" 2>/dev/null || true; } \
    | sed -n 's/.*"resolvConf":"\([^"]*\)".*/\1/p' | head -1
}

# CoreDNS's own copy: the resolv.conf of its pod sandbox, on the host (its image
# has no shell to read it from inside).
coredns_nameservers() { # -> sorted nameservers of the running CoreDNS, or nothing when it cannot be read
  local id f
  id="$(k3s crictl pods --namespace kube-system --label k8s-app=kube-dns --state ready -q 2>/dev/null | head -1)" || return 0
  [[ "$id" =~ ^[0-9a-f]+$ ]] || return 0
  f="$COREDNS_SANDBOXES/$id/resolv.conf"
  [[ -f "$f" ]] || return 0
  dns_nameservers_of "$f"
}

restart_coredns() { # restart_coredns REASON
  kc -n kube-system get deploy coredns >/dev/null 2>&1 || return 0
  if kc -n kube-system rollout restart deploy/coredns >/dev/null 2>&1; then
    kc -n kube-system rollout status deploy/coredns --timeout=90s >/dev/null 2>&1 \
      || warn "CoreDNS rollout incomplete — names may take ~30s to resolve again."
    info "CoreDNS restarted ($1)."
    logger -t suite366-update "dns: CoreDNS restarted ($1)" 2>/dev/null || true
  else
    warn "could not restart CoreDNS — it keeps its previous upstream servers until its pod is recreated."
  fi
}

# `dns-upstream`: the file, then CoreDNS if its copy is another list. Cheap and
# idempotent — systemd-resolved rewrites its file several times while a link
# comes up, and each time lands here.
do_dns_upstream() {
  local rc=0 want cur
  write_dns_upstream || rc=$?
  if [[ "$rc" == 2 ]]; then
    info "dns: no node-ip in $K3S_CONFIG_FILE — the cluster's upstream DNS is left to k3s."
    return 0
  fi
  if [[ "$rc" == 0 ]]; then info "dns: upstream servers now $(dns_nameservers_of "$DNS_UPSTREAM_FILE")($DNS_UPSTREAM_FILE)"; fi
  # Before k3s at boot, or on a box without a cluster yet: the file is all
  # there is to do, and the pods created next read it.
  have k3s && cluster_answers || return 0
  # Until the kubelet reads OUR file (the next apply sets it and restarts k3s),
  # a new CoreDNS pod would only get k3s's choice again.
  [[ "$(kubelet_resolv_conf)" == "$DNS_UPSTREAM_FILE" ]] || return 0
  want="$(dns_nameservers_of "$DNS_UPSTREAM_FILE")"; cur="$(coredns_nameservers)"
  if [[ -n "$cur" && "$cur" != "$want" ]]; then
    restart_coredns "upstream DNS ${cur% } -> ${want% }"
  fi
}

# The template of point 2 above. `fallthrough` is not optional: without it a
# name the regex does not match is answered SERVFAIL instead of going on to
# the kubernetes and forward plugins — every lookup of the cluster.
COREDNS_OVERRIDE_KEY="suite366.override"
coredns_override() {
  # printf, not a heredoc: the self-tests extract a function up to its closing
  # brace, and the template's own `}` at column 0 would end it early.
  printf '%s\n' \
    '# Suite 366 (update.sh) — a cluster name with a search suffix appended' \
    '# (…svc.cluster.local.<LAN domain>, what ndots:5 makes every pod try first)' \
    '# is answered here and never forwarded to the upstream resolver.' \
    'template ANY ANY . {' \
    '    match "(^|\.)cluster\.local\..+$"' \
    '    rcode NXDOMAIN' \
    '    fallthrough' \
    '}'
}

ensure_coredns_override() { # -> 0 the ConfigMap changed, 1 it did not (or could not)
  local want cur patch
  # A CoreDNS that does not import the custom directory (a k3s from before the
  # feature, a Corefile someone replaced) would ignore the ConfigMap.
  kc -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' 2>/dev/null \
    | grep -q 'import /etc/coredns/custom/\*\.override' || return 1
  want="$(coredns_override)"
  cur="$(kc -n kube-system get cm coredns-custom -o "jsonpath={.data.${COREDNS_OVERRIDE_KEY//./\\.}}" 2>/dev/null || true)"
  [[ "$cur" == "$want" ]] && return 1
  have python3 || { warn "python3 missing — the CoreDNS filter for cluster names was not installed."; return 1; }
  # One key of a ConfigMap an operator may share: created when absent, merged
  # otherwise.
  patch="$(printf '%s' "$want" | python3 -c 'import json,sys; print(json.dumps({"data": {sys.argv[1]: sys.stdin.read() + "\n"}}))' "$COREDNS_OVERRIDE_KEY")"
  if ! kc -n kube-system get cm coredns-custom >/dev/null 2>&1; then
    kc -n kube-system create cm coredns-custom >/dev/null 2>&1 \
      || { warn "could not create the coredns-custom ConfigMap."; return 1; }
  fi
  kc -n kube-system patch cm coredns-custom --type merge -p "$patch" >/dev/null 2>&1 \
    || { warn "could not write $COREDNS_OVERRIDE_KEY into the coredns-custom ConfigMap."; return 1; }
  return 0
}

# What an apply (and the install) converge. In this order: the file first, so
# that the kubelet never reads a path that does not exist; then the k3s
# setting, with the one k3s restart it costs on a box that did not have it (the
# containers keep running, KillMode=process); then CoreDNS, restarted once for
# whatever changed. Best-effort: it never fails the apply.
converge_cluster_dns() {
  have k3s || return 0
  local rc=0 restart="" i want cur
  write_dns_upstream || rc=$?
  if [[ "$rc" == 2 ]]; then
    warn "dns: no node-ip in $K3S_CONFIG_FILE — the cluster's upstream DNS is left to k3s."
  elif [[ ! -f "$K3S_CONFIG_FILE" ]]; then
    :
  elif grep -q '^resolv-conf:' "$K3S_CONFIG_FILE"; then
    if ! grep -qxF "resolv-conf: $DNS_UPSTREAM_FILE" "$K3S_CONFIG_FILE"; then
      warn "dns: $K3S_CONFIG_FILE names its own resolv-conf — left as it is (the cluster does not follow the host's DNS)."
    fi
  else
    printf 'resolv-conf: %s\n' "$DNS_UPSTREAM_FILE" >> "$K3S_CONFIG_FILE"
    log "k3s: the cluster's upstream DNS follows the host ($(dns_nameservers_of "$DNS_UPSTREAM_FILE")) — restarting k3s"
    if systemctl restart k3s; then
      for i in $(seq 1 60); do kc get nodes >/dev/null 2>&1 && break; sleep 2; done
      kc wait --for=condition=Ready node --all --timeout=120s >/dev/null 2>&1 \
        || warn "node not Ready yet after the k3s restart — check: sudo k3s kubectl get nodes"
    else
      warn "k3s restart failed — check: journalctl -u k3s"
    fi
  fi
  cluster_answers || return 0
  if ensure_coredns_override; then restart="filter for cluster names installed"; fi
  if [[ "$(kubelet_resolv_conf)" == "$DNS_UPSTREAM_FILE" ]]; then
    want="$(dns_nameservers_of "$DNS_UPSTREAM_FILE")"; cur="$(coredns_nameservers)"
    if [[ -n "$cur" && "$cur" != "$want" ]]; then
      restart="${restart:+$restart, }upstream DNS ${cur% } -> ${want% }"
    fi
  fi
  [[ -z "$restart" ]] || restart_coredns "$restart"
}

# --- CVE-2026-126533: the garbage collector never goes through a proxy -----------
# kube-controller-manager up to v1.36.7 (every k3s this product has installed:
# K3S_VERSION is v1.36.2+k3s1) can be steered by a crafted ownerReference into
# the pods, services or nodes proxy subresource while it looks up an owner. Its
# token, which reads and writes every Secret of the cluster, then goes to
# whatever answers behind that proxy. Creating one object and controlling a pod
# is enough: on a box, any workload whose service account may create something.
#
# The mitigation is the upstream advisory's own (kubernetes/kubernetes#144790):
# deny the proxy CONNECT to the two identities the garbage collector runs as. It
# never makes such a request in normal operation, so the policy is in Deny from
# the start. It stays: nothing upgrades k3s on an installed box, so for the
# appliances already out there it is the fix, not a stopgap until the next k3s.
# Converged by the install, the daily check and every apply. Best-effort: an API
# that is down, or that does not serve ValidatingAdmissionPolicy (k3s before
# 1.30), leaves it for the next run, and it never fails either.
gc_proxy_policy() {
  cat <<'EOF'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: deny-garbage-collector-proxy
  labels:
    app.kubernetes.io/managed-by: suite366-deploy
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
    - apiGroups:   [""]
      apiVersions: ["v1"]
      operations:  ["CONNECT"]
      resources:   ["pods/proxy", "services/proxy", "nodes/proxy"]
  matchConditions:
  - name: garbage-collector
    expression: >-
      request.userInfo.username == 'system:serviceaccount:kube-system:generic-garbage-collector' ||
      request.userInfo.username == 'system:kube-controller-manager'
  validations:
  - expression: "false"
    message: "the garbage collector does not use proxy subresources (CVE-2026-126533)"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: deny-garbage-collector-proxy
  labels:
    app.kubernetes.io/managed-by: suite366-deploy
spec:
  policyName: deny-garbage-collector-proxy
  validationActions: ["Deny"]
EOF
}

converge_gc_proxy_policy() {
  have k3s || return 0
  cluster_answers || return 0
  local out
  # Read whole, then searched: grep -q in a pipe under pipefail can make the
  # pipeline fail on a SIGPIPE of kubectl after a match.
  out="$(kc api-resources --api-group=admissionregistration.k8s.io -o name 2>/dev/null || true)"
  if ! grep -qx 'validatingadmissionpolicies.admissionregistration.k8s.io' <<<"$out"; then
    warn "admission: this k3s does not serve ValidatingAdmissionPolicy — the garbage collector stays exposed to CVE-2026-126533."
    return 0
  fi
  if ! out="$(gc_proxy_policy | kc apply -f - 2>&1)"; then
    warn "admission: the policy against CVE-2026-126533 was not applied: $out"
    return 0
  fi
  if grep -qE ' (created|configured)$' <<<"$out"; then
    info "admission: proxy requests by the garbage collector are denied (CVE-2026-126533)."
  fi
  return 0
}

# --- DNS: a fallback for when the LAN's resolver stops answering ------------------
# Everything the box does outside starts with a lookup on the LAN's DNS server,
# the one DHCP hands out: the tunnel (frpc looks up proxy.box.diwy.ai at every
# reconnection), the heartbeat, the certificate, the backup, the update channel,
# and through dns-upstream above, every pod. When that server dies, all of it
# stops while the network itself works. Seen on gb10-f95fb1 (2026-12-02): the
# customer's router refused port 53 from 05:10 to 12:45; the heartbeat went
# silent, then the tunnel dropped and could not come back (`lookup
# proxy.box.diwy.ai: i/o timeout`), while 1.1.1.1 and the proxy answered by
# address.
#
# So a fallback, and only a fallback. `dns-fallback` runs every minute and asks
# each of the LAN's servers for one name, directly. While one of them answers,
# even NXDOMAIN, nothing changes: the customer's resolver stays the only one,
# its intranet names and split-horizon answers stay exact, and no lookup goes to
# a public resolver. After DNS_FALLBACK_DOWN_AFTER checks in a row where none
# answers, and provided a fallback server does, a drop-in in /run gives
# systemd-resolved the fallback servers as global servers. resolved then asks
# them alongside the LAN's, and its rewritten list reaches CoreDNS through
# dns-upstream. The drop-in goes once the LAN's servers have answered
# DNS_FALLBACK_UP_AFTER checks in a row, and with the next boot (it lives in
# /run): the customer's resolver always has the last word.
#
# The default servers are DNS4EU's unfiltered resolvers (operated in the EU, no
# filtering, IPv4 and IPv6). DNS_FALLBACK_SERVERS in update.env replaces them;
# `off` disables the fallback.
DNS_FALLBACK_SERVERS="${DNS_FALLBACK_SERVERS:-86.54.11.100 86.54.11.200 2a13:1001::86:54:11:100 2a13:1001::86:54:11:200}"
DNS_FALLBACK_DROPIN="${DNS_FALLBACK_DROPIN:-/run/systemd/resolved.conf.d/90-suite366-dns-fallback.conf}"
DNS_FALLBACK_STATE="${DNS_FALLBACK_STATE:-/run/suite366/dns-fallback.state}"
DNS_FALLBACK_DOWN_AFTER="${DNS_FALLBACK_DOWN_AFTER:-2}"
DNS_FALLBACK_UP_AFTER="${DNS_FALLBACK_UP_AFTER:-3}"
DNS_PROBE_TIMEOUT="${DNS_PROBE_TIMEOUT:-2}"
DNS_PROBE_PORT="${DNS_PROBE_PORT:-53}"

# The name asked: the host of the update channel, which every box needs anyway.
dns_probe_name() {
  local h="${DNS_PROBE_NAME:-}"
  if [[ -z "$h" ]]; then h="${MANIFEST_URL:-}"; h="${h#*://}"; h="${h%%/*}"; h="${h%%:*}"; fi
  if [[ ! "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ || "$h" != *.* ]]; then
    h="raw.githubusercontent.com"
  fi
  printf '%s' "$h"
}

# The servers the interfaces got (DHCP, or the customer's static setting), as
# systemd-resolved holds them per link: never its global ones, where the
# fallback itself goes.
dns_lan_servers() { # -> addresses, one per line
  local line a fb=" $DNS_FALLBACK_SERVERS "
  {
    if have resolvectl; then
      resolvectl dns 2>/dev/null | while IFS= read -r line; do
        [[ "$line" == Link\ * ]] || continue
        for a in ${line#*:}; do printf '%s\n' "$a"; done
      done
    else
      # shellcheck disable=SC2086
      awk '$1 == "nameserver" { print $2 }' $DNS_SOURCES 2>/dev/null || true
    fi
  } | while read -r a; do
    a="${a%%#*}"   # resolvectl prints a DNS-over-TLS server as address#name
    case "$a" in ""|127.*|::1) continue ;; esac
    case "$fb" in *" $a "*) continue ;; esac
    printf '%s\n' "$a"
  done | awk '!seen[$0]++'
}

# One query, straight to SERVER, bypassing resolved and its cache. "Answers"
# means a reply: an address or NXDOMAIN. A timeout, a refused port, SERVFAIL or
# REFUSED is a server that does not work.
# The socket is connected: a refused port (the router of 2026-12-02) fails at
# once instead of waiting out the timeout, and only that server's replies count.
dns_server_answers() { # dns_server_answers SERVER NAME -> 0 when SERVER answers for NAME
  python3 -I - "$1" "$2" "$DNS_PROBE_PORT" "$DNS_PROBE_TIMEOUT" >/dev/null 2>&1 <<'PY'
import os, socket, struct, sys, time
server, name = sys.argv[1], sys.argv[2]
try:
    port, timeout = int(sys.argv[3]), float(sys.argv[4])
    query = struct.pack(">HHHHHH", int.from_bytes(os.urandom(2), "big"), 0x0100, 1, 0, 0, 0)
    for label in name.rstrip(".").split("."):
        if not 0 < len(label) < 64:
            raise ValueError(name)
        query += bytes([len(label)]) + label.encode("ascii")
    query += b"\x00" + struct.pack(">HH", 1, 1)
    family, _, _, _, address = socket.getaddrinfo(server, port, 0, socket.SOCK_DGRAM)[0]
    sock = socket.socket(family, socket.SOCK_DGRAM)
    sock.connect(address)
    sock.send(query)
    deadline = time.monotonic() + timeout
    while True:
        sock.settimeout(max(0.01, deadline - time.monotonic()))
        reply = sock.recv(4096)
        if len(reply) >= 12 and reply[:2] == query[:2] and reply[2] & 0x80:
            break
except (OSError, ValueError):
    sys.exit(1)
sys.exit(0 if (reply[3] & 0x0F) in (0, 3) else 1)
PY
}

dns_any_answers() { # dns_any_answers NAME SERVER... -> 0 when one of them answers
  local name="$1" s
  shift
  for s in "$@"; do dns_server_answers "$s" "$name" && return 0; done
  return 1
}

dns_fallback_set() { # dns_fallback_set on|off REASON
  local tmp
  if [[ "$1" == on ]]; then
    mkdir -p "$(dirname "$DNS_FALLBACK_DROPIN")"
    tmp="$(mktemp "$DNS_FALLBACK_DROPIN.XXXXXX")" || { warn "dns: cannot write $DNS_FALLBACK_DROPIN."; return 0; }
    printf '%s\n' \
      "# Suite 366 (update.sh dns-fallback): $2." \
      "# Removed once the LAN's DNS answers again, and at the next boot." \
      "[Resolve]" \
      "DNS=$DNS_FALLBACK_SERVERS" > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$DNS_FALLBACK_DROPIN"
  else
    rm -f "$DNS_FALLBACK_DROPIN"
  fi
  systemctl try-reload-or-restart systemd-resolved >/dev/null 2>&1 \
    || warn "dns: could not reload systemd-resolved."
  warn "dns: fallback resolvers $1 ($2)."
  logger -t suite366-update "dns: fallback resolvers $1 ($2)" 2>/dev/null || true
}

# `dns-fallback`, every minute (suite366-dns-fallback.timer). The counters live
# in /run with the drop-in: a boot starts from the LAN's servers again.
do_dns_fallback() {
  local name lan=() down=0 up=0 active=0 k v
  [[ -f "$DNS_FALLBACK_DROPIN" ]] && active=1
  if [[ "$DNS_FALLBACK_SERVERS" == off ]]; then
    if (( active )); then dns_fallback_set off "disabled in update.env"; fi
    return 0
  fi
  have python3 || { warn "dns: python3 missing, no DNS fallback."; return 0; }
  [[ "$DNS_FALLBACK_DOWN_AFTER" =~ ^[1-9][0-9]?$ ]] || DNS_FALLBACK_DOWN_AFTER=2
  [[ "$DNS_FALLBACK_UP_AFTER" =~ ^[1-9][0-9]?$ ]] || DNS_FALLBACK_UP_AFTER=3
  name="$(dns_probe_name)"
  mapfile -t lan < <(dns_lan_servers)
  if [[ -f "$DNS_FALLBACK_STATE" && ! -L "$DNS_FALLBACK_STATE" ]]; then
    while IFS='=' read -r k v; do
      [[ "$v" =~ ^[0-9]{1,3}$ ]] || continue
      case "$k" in down) down=$v ;; up) up=$v ;; esac
    done < "$DNS_FALLBACK_STATE"
  fi
  if (( ${#lan[@]} > 0 )) && dns_any_answers "$name" "${lan[@]}"; then
    up=$(( up < 999 ? up + 1 : up )); down=0
    if (( active && up >= DNS_FALLBACK_UP_AFTER )); then
      dns_fallback_set off "the LAN's DNS (${lan[*]}) answers again"
    fi
  else
    down=$(( down < 999 ? down + 1 : down )); up=0
    if (( ! active && down >= DNS_FALLBACK_DOWN_AFTER )); then
      # shellcheck disable=SC2086
      if dns_any_answers "$name" $DNS_FALLBACK_SERVERS; then
        dns_fallback_set on "the LAN's DNS (${lan[*]:-none}) has not answered for $down checks"
      else
        info "dns: neither the LAN's DNS nor the fallback resolvers answer (no Internet?): nothing changed."
      fi
    fi
  fi
  mkdir -p "$(dirname "$DNS_FALLBACK_STATE")"
  printf 'down=%s\nup=%s\n' "$down" "$up" > "$DNS_FALLBACK_STATE"
}

# --- k3s: a PID ceiling per pod -----------------------------------------------
# Kubernetes has no per-container equivalent of the Docker driver's
# BROWSER_PIDS_LIMIT: the cap is the kubelet's podPidsLimit, which lib/k3s.sh
# writes into /etc/rancher/k3s/config.yaml on install. A box installed earlier
# gets it here, once, when the agents' browser is on — in the very layout
# lib/k3s.sh renders, so a later install.sh re-run sees no difference. A k3s
# restart leaves the containers running (KillMode=process). Best-effort: it
# never fails the apply.
ensure_k3s_pid_limit() {
  local cfg="${K3S_CONFIG:-/etc/rancher/k3s/config.yaml}" pids="${K3S_POD_PIDS:-4096}" i
  [[ -f "$cfg" ]] || return 0
  grep -q 'pod-max-pids=' "$cfg" && return 0
  if grep -q '^kubelet-arg:' "$cfg"; then
    warn "k3s config has its own kubelet-arg list: pod-max-pids not added (add pod-max-pids=$pids by hand)."
    return 0
  fi
  printf 'kubelet-arg:\n  - pod-max-pids=%s\n' "$pids" >> "$cfg"
  log "k3s: pod-max-pids=$pids (agents' browser runners) — restarting k3s"
  if ! systemctl restart k3s; then
    warn "k3s restart failed — check: journalctl -u k3s"; return 0
  fi
  for i in $(seq 1 60); do kc get nodes >/dev/null 2>&1 && break; sleep 2; done
  kc wait --for=condition=Ready node --all --timeout=120s >/dev/null 2>&1 \
    || warn "node not Ready yet after the k3s restart — check: sudo k3s kubectl get nodes"
}

# sandbox-api reads its configuration through `envFrom` on configmap-sandbox-api
# at start, and the chart puts no checksum on its pod template: a converged
# values.yaml that turned the workbench on rewrites the ConfigMap and nothing
# restarts the pod. Seen on the client Spark: workbench tab present, "service
# unreachable", sandbox-api still on its pre-workbench environment. Two seconds
# to restart; done whenever values.yaml was converged and rolled.
restart_sandbox_api() {
  local ns
  ns="$(awk '/^sandbox:/{f=1;next} f&&/^[a-z]/{f=0} f&&/^  namespace:/{print $2; exit}' "$DATA_DIR/values.yaml" 2>/dev/null | tr -d '"')"
  [[ -n "$ns" ]] || return 0
  kc -n "$ns" get deploy sandbox-api >/dev/null 2>&1 || return 0
  if kc -n "$ns" rollout restart deploy/sandbox-api >/dev/null 2>&1 \
     && kc -n "$ns" rollout status deploy/sandbox-api --timeout=120s >/dev/null 2>&1; then
    info "sandbox-api restarted on the converged configuration (workbench)."
  else
    warn "sandbox-api did not come back after the restart — check: sudo k3s kubectl -n $ns get pods"
  fi
}

apply_exit_trap() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    write_apply_json error "update failed (exit $rc) — see 'journalctl -t suite366-update' / 'journalctl -u suite366-update-apply' on the appliance" || true
  fi
}

do_apply() {
  local vals="$DATA_DIR/values.yaml"
  [[ -f "$vals" ]] || die "values.yaml not found at $vals — was this box installed by install.sh?"

  consume_trigger apply-requested

  if [[ "${UPDATE_SOURCE:-none}" == "none" ]]; then
    write_apply_json error "no usable update source: ${online_error:-network unreachable}${usb_error:+ / USB: $usb_error}"
    die "Nothing to apply: no reachable channel and no verified offline package."
  fi

  if up_to_date; then
    log "Up to date (chart ${cur_chart:-?}, app ${cur_app:-?}, host layer ${cur_host:0:12}) — nothing to apply."
    rm -f "$MARKER"
    # values.yaml can lag the template while every version matches: a box
    # installed before a block existed (the bridges, the workbench) stays
    # without it until something else moves. Converge it here too, and roll the
    # release when it changed — this is what a manual `apply` on an up-to-date
    # box is for.
    if [[ -n "${cur_chart:-}" ]] && ensure_appliance_values; then
      log "helm upgrade $RELEASE: chart $cur_chart (values.yaml converged)"
      roll_release "$cur_chart"
      kc -n "$NAMESPACE" wait --for=condition=Available deploy --all --timeout=180s \
        || warn "Not all deployments became Available — check: sudo k3s kubectl -n $NAMESPACE get pods"
      restart_sandbox_api
    fi
    write_state_json 0
    write_apply_json idle "already up to date (chart ${cur_chart:-?}, app ${cur_app:-?})"
    install_units
    converge_cluster_dns
    converge_gc_proxy_policy
    self_update
    converge_backup
    reconcile_and_check_vllm_db 0
    converge_public_ingress_env
    run_update_hooks apply
    return 0
  fi

  APPLY_STARTED_AT="$(now_utc)"
  # The steps of this run, published with every write of apply.json from here
  # on: the app draws its progress bar from them (apply_step below).
  apply_plan_from_diffs
  write_apply_json running "applying: $summary_line"
  trap apply_exit_trap EXIT

  # Offline source: load every bundled image FIRST, so the helm upgrade and the
  # compose recreate below find them locally and never reach for a registry.
  if [[ "$UPDATE_SOURCE" == "usb" ]]; then
    apply_step images
    import_package_images
  fi

  apply_step prepare

  # The host layer FIRST, files only: the compose and switch-model.sh in place
  # must be the new ones before .env moves or any container is recreated.
  local host_staged=0 vllm_moved=0
  if [[ "$host_diff" == 1 ]]; then
    if [[ "$UPDATE_SOURCE" == "usb" ]]; then
      stage_host_layer_from_package && host_staged=1
    else
      stage_host_layer_online && host_staged=1
    fi
  fi

  # The vLLM image: .env only. VLLM_IMAGE is the unified image the embed, the
  # transcription engine and three of the four profiles run (or, for a plain
  # upstream image, what the box builds the unified one over) — Flash-Next's
  # own image does NOT follow it. The recreate happens once, in
  # apply_host_layer below, after the app is upgraded (switch-model.sh converge
  # pulls or builds what the new value needs, engines down for a build).
  if [[ "$vllm_diff" == 1 ]]; then
    log "vLLM image: $cur_vllm -> $want_vllm"
    [[ -f "$DATA_DIR/llm/.env" ]] || die "$DATA_DIR/llm/.env missing — cannot retarget vLLM image."
    sed -i "s|^VLLM_IMAGE=.*|VLLM_IMAGE=$want_vllm|" "$DATA_DIR/llm/.env"
    vllm_moved=1
  fi

  if [[ "$app_diff" == 1 ]]; then
    # The appliance pins the app + sandbox images in values.yaml (offline
    # safety) — move the pins to the new release train before the upgrade.
    log "App release: $cur_app -> $want_app (rewriting values.yaml pins)"
    sed -i "s|^  tag: \".*\"|  tag: \"$want_app\"|" "$vals"
    sed -i "s|\(suite-366-sandbox-api:\)[^\"[:space:]]*|\1$want_app|" "$vals"
    sed -i "s|\(suite-366-sandbox-runner:\)[^\"[:space:]]*|\1$want_app|" "$vals"
    # The workbench runner rides the same release train and was left out while
    # it was pinned to `latest`, where nothing had to be rewritten. Pinning it
    # without adding it here would have frozen it at the version of whatever
    # release happened to pin it, silently, while the other three moved on.
    sed -i "s|\(suite-366-workbench-runner:\)[^\"[:space:]]*|\1$want_app|" "$vals"
  fi

  # Every app <-> host bridge, in place — a box updated from an older values.yaml
  # gets the model page, the backup page and remote access wired like a fresh
  # install. A change here is a reason to roll the release on its own.
  local values_changed=0 target_chart="${want_chart:-$cur_chart}"
  if ensure_appliance_values; then values_changed=1; fi
  [[ "$chart_diff" == 1 ]] || target_chart="${cur_chart:-$want_chart}"
  if [[ "$chart_diff" == 1 || "$app_diff" == 1 || "$values_changed" == 1 ]]; then
    apply_step app
    grep -q '^browser:' "$vals" && ensure_k3s_pid_limit
    log "helm upgrade $RELEASE: chart ${cur_chart:-?} -> $target_chart, app ${cur_app:-?} -> ${want_app:-unchanged}$([[ "$values_changed" == 1 ]] && printf ', values.yaml converged')"
    roll_release "$target_chart"
    # After the health check below; the flag is read there.
  fi

  apply_step health
  log "Health check"
  if ! kc -n "$NAMESPACE" wait --for=condition=Available deploy --all --timeout=180s; then
    warn "Not all deployments became Available — check: sudo k3s kubectl -n $NAMESPACE get pods"
    apply_step_warn
  fi
  if [[ "$values_changed" == 1 ]]; then restart_sandbox_api; fi

  # The vLLM stack, one pass: the new host layer and/or the new base image.
  if [[ "$host_staged" == 1 || "$vllm_moved" == 1 ]]; then
    apply_step llm
    apply_host_layer "$host_staged" "$vllm_moved"
  fi

  apply_step finish

  # The helm upgrade above re-pushed the Secret from values.yaml, so the app may
  # have restarted onto a key the database row does not carry. DEEP=1: a POST is
  # affordable once per apply, and it is the only thing that proves the path.
  reconcile_and_check_vllm_db 1

  if [[ "$app_diff" == 1 && "$UPDATE_SOURCE" != "usb" ]]; then
    # sandbox-runner is spawned on demand (not by Helm) — pre-pull it so the
    # sandbox works offline after the upgrade. Best-effort. (An offline package
    # ships it, so it was already imported above.)
    k3s crictl pull "ghcr.io/scriptor-group/suite-366-sandbox-runner:$want_app" >/dev/null 2>&1 \
      && info "sandbox-runner:$want_app pre-pulled." \
      || warn "sandbox-runner:$want_app pre-pull failed (offline restart may miss it)."
  fi
  # The agents' browser runner, same reason: spawned by browser-api, on the
  # app's image.tag. Also when values.yaml just gained the browser block.
  if [[ "$UPDATE_SOURCE" != "usb" && ( "$app_diff" == 1 || "$values_changed" == 1 ) ]] \
     && grep -q '^browser:' "$vals"; then
    local brtag
    brtag="$(sed -n 's/^  tag: "\(.*\)"/\1/p' "$vals" | head -1)"
    if [[ -n "$brtag" ]]; then
      k3s crictl pull "ghcr.io/scriptor-group/suite-366-browser-runner:$brtag" >/dev/null 2>&1 \
        && info "browser-runner:$brtag pre-pulled." \
        || warn "browser-runner:$brtag pre-pull failed (the first browser session will pull it)."
    fi
  fi

  rm -f "$MARKER"
  # Reflect the new state for the app UI (target reached).
  cur_chart="$want_chart"
  [[ "$app_diff"  == 1 ]] && cur_app="$want_app"
  [[ "$vllm_diff" == 1 ]] && cur_vllm="$want_vllm"
  # host_diff stays 1 when the layer could not be laid down or converged: the
  # state the app reads keeps offering it, and the next apply retries.
  chart_diff=0; vllm_diff=0; app_diff=0; values_diff=0; ingress_diff=0; summary_line=""

  # Fleet convergence: make sure the app-trigger units exist / are current, and
  # refresh this script for the next run. Ordered BEFORE write_state_json so the
  # retired offline source is reflected in the state the app reads.
  install_units
  # May restart k3s once, on a box that did not have the setting: here, after
  # the release has rolled and been checked.
  converge_cluster_dns
  converge_gc_proxy_policy
  # Before the staged package is retired: a hook may carry its own layer in it.
  run_update_hooks apply
  if [[ "$UPDATE_SOURCE" == "usb" ]]; then
    self_update_from_package
    # BEFORE retire_staged_package: retiring deletes the staged content, and the
    # backup agent plus the restic binary live inside it.
    converge_backup_from_package
    retire_staged_package
    load_offline_source
  else
    self_update
    converge_backup
  fi
  converge_public_ingress_env

  UPDATE_SOURCE=none
  write_state_json 0
  write_apply_json success "update complete (chart $want_chart, app ${cur_app:-?}, channel ${channel:-?})$( [[ "${VLLM_DB_VERIFIED:-}" == "stale" ]] && printf ' — WARNING: the vLLM key stored in the database is rejected by vLLM' )$( [[ "${VLLM_DB_VERIFIED:-}" == "local" && "${VLLM_APP_KEY_VERIFIED:-}" == "stale" ]] && printf ' — WARNING: the vLLM key the app holds (values.yaml) is rejected by vLLM' )"
  trap - EXIT
  log "Update complete (now on chart $want_chart, channel ${channel:-?})."
}

# --- Offline package: image import + retirement ---------------------------------
# images/       -> containerd's k8s.io namespace (everything Helm schedules)
# docker-images/ -> the Docker daemon (the vLLM stack runs on compose, not k8s)
import_package_images() {
  local tar n=0
  for tar in "$OFFLINE_PKG"/images/*.tar; do
    [[ -f "$tar" ]] || continue
    log "Importing $(basename "$tar") into containerd"
    k3s ctr -n k8s.io images import "$tar" >/dev/null \
      || die "image import failed: $(basename "$tar")"
    n=$((n+1))
  done
  for tar in "$OFFLINE_PKG"/docker-images/*.tar; do
    [[ -f "$tar" ]] || continue
    log "Loading $(basename "$tar") into Docker"
    docker load -i "$tar" >/dev/null \
      || die "docker load failed: $(basename "$tar")"
    n=$((n+1))
  done
  info "$n image archive(s) imported from the offline package."
}

# A package that has been applied must stop advertising itself — and stop
# occupying several GB. Keep the metadata (status `applied`) so the UI can still
# say where the running version came from.
retire_staged_package() {
  rm -rf "$OFFLINE_PKG"
  write_offline_source applied ""
  info "Offline package retired (staged content removed)."
}

# The updater that a signed package ships is itself covered by SHA256SUMS, so
# this is the ONLY trustworthy way to move update.sh forward on a box with no
# outbound access (see self_update for the online counterpart and its caveat).
self_update_from_package() {
  local src="$OFFLINE_PKG/scripts/update.sh"
  [[ -s "$src" ]] || return 0
  if bash -n "$src" 2>/dev/null && ! cmp -s "$src" "$DATA_DIR/update.sh"; then
    install -m 0700 "$src" "$DATA_DIR/update.sh"
    info "update.sh refreshed from the signed package."
  fi
}

# --- the updater refreshes itself FIRST ----------------------------------------
# For a long time update.sh replaced itself at the END of an apply. So the code
# that ran an apply was always the previous updater, and whatever the new one
# knew to converge (the host layer, values.yaml, the workbench block) surfaced
# one check later: every host-side feature took two applies, the first of
# them offering nothing in the UI. Seen three times in one day on the fleet.
#
# Now `check` and `apply` begin by refreshing the script — same trust ladder
# as ever: with the key installed, a signed manifest and a matching hash, or
# nothing — and, when a newer one was installed, re-execute it with the same
# arguments. The new updater sees itself equal to the channel and does not
# re-exec again; the environment marker is a second guard against a loop.
# Offline, the staged package's own update.sh plays the same role.
self_update_first() {
  [[ "${SUITE366_UPDATER_REEXEC:-0}" == 1 ]] && return 0
  [[ "$SELF_UPDATE" == "1" ]] || return 0
  local me="$DATA_DIR/update.sh" before after
  [[ -f "$me" ]] || return 0
  before="$(sha256sum "$me" | awk '{print $1}')"
  if [[ "${online_reachable:-0}" == 1 ]]; then
    self_update
  elif [[ "${usb_status:-none}" == "ready" ]]; then
    self_update_from_package
  fi
  after="$(sha256sum "$me" | awk '{print $1}')"
  [[ "$after" != "$before" ]] || return 0
  info "update.sh refreshed — continuing with the new one."
  SUITE366_UPDATER_REEXEC=1 exec "$me" "${ORIG_ARGS[@]}"
}

# --- install-units -------------------------------------------------------------
# systemd .path units watching the trigger files the app drops in
# $UPDATES_DIR. Written inline (not fetched) so $DATA_DIR paths are baked in,
# same as the daily-timer units in lib/updater.sh. Idempotent.
install_units() {
  ensure_updates_dir

  cat > "$SYSTEMD_DIR/suite366-update-apply.service" <<EOF
[Unit]
Description=Suite 366 — apply update (triggered from the app UI)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
EnvironmentFile=-$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh apply
EOF

  cat > "$SYSTEMD_DIR/suite366-update-apply.path" <<EOF
[Unit]
Description=Suite 366 — watch for apply requests from the app

[Path]
PathExists=$UPDATES_DIR/apply-requested

[Install]
WantedBy=multi-user.target
EOF

  # A check request reuses the daily-timer service (suite366-update.service,
  # installed by install.sh) — same "update.sh check" one-shot.
  cat > "$SYSTEMD_DIR/suite366-update-check.path" <<EOF
[Unit]
Description=Suite 366 — watch for check requests from the app

[Path]
PathExists=$UPDATES_DIR/check-requested
Unit=suite366-update.service

[Install]
WantedBy=multi-user.target
EOF

  # Power: one .path + one one-shot service per verb, and a boot-time one-shot
  # that closes the request in power.json once the box is back. `enable --now`
  # on the latter also runs it right here, which seeds power.json on a box
  # that never had one — the app's cue that this host takes power requests.
  local verb
  for verb in shutdown reboot; do
    # ExecStopPost: a trigger the script could not consume (an updater that
    # predates `power`, a crash before do_power) must not stay there — with
    # PathExists it re-fires the service until systemd's start limit trips and
    # the .path unit itself goes failed, deaf to every later request. Seen on
    # the test Spark 2026-10-12. The request is dropped (the journal says so),
    # and the app's pick-up timeout tells the admin.
    cat > "$SYSTEMD_DIR/suite366-power-$verb.service" <<EOF
[Unit]
Description=Suite 366 — $verb the appliance (triggered from the app UI)

[Service]
Type=oneshot
ExecStart=$DATA_DIR/update.sh power $verb
ExecStopPost=-/bin/rm -f $UPDATES_DIR/$verb-requested
EOF
    cat > "$SYSTEMD_DIR/suite366-power-$verb.path" <<EOF
[Unit]
Description=Suite 366 — watch for $verb requests from the app

[Path]
PathExists=$UPDATES_DIR/$verb-requested

[Install]
WantedBy=multi-user.target
EOF
  done
  cat > "$SYSTEMD_DIR/suite366-power-booted.service" <<EOF
[Unit]
Description=Suite 366 — record that the appliance is back after a requested shutdown or reboot
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$DATA_DIR/update.sh power booted

[Install]
WantedBy=multi-user.target
EOF

  # host.json: at boot once the network is up, and on every address change
  # through NetworkManager's dispatcher (a plain file write, no service
  # restart — not the restart storm the mDNS dispatcher hook once caused). A
  # box without NetworkManager keeps the boot write and the daily `check`.
  cat > "$SYSTEMD_DIR/suite366-host-facts.service" <<EOF
[Unit]
Description=Suite 366 — publish the box's hostname and LAN addresses for the app
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$DATA_DIR/update.sh host-facts

[Install]
WantedBy=multi-user.target
EOF
  # The agents' browser and the intranet: one .path + one one-shot for the
  # request the app drops, and a refresh that recomputes the box's own
  # addresses in browser.egress.denyCidrs — at boot, and from the dispatcher
  # hook below when an address changes (a box that took a new DHCP lease must
  # deny its NEW address inside an open network). ExecStopPost: same reason as
  # the power units, but only when the run failed — a request dropped while a
  # successful run was ending must stay for the next one. The refresh exits 75
  # when the box is busy or the cluster is not up yet: systemd tries again.
  cat > "$SYSTEMD_DIR/suite366-browser-egress.service" <<EOF
[Unit]
Description=Suite 366 — apply the intranet sites of the agents' browser (triggered from the app UI)

[Service]
Type=oneshot
EnvironmentFile=-$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh browser-egress consume-trigger
ExecStopPost=-/bin/sh -c '[ "\$SERVICE_RESULT" = success ] || rm -f $UPDATES_DIR/browser-egress-requested'
EOF
  cat > "$SYSTEMD_DIR/suite366-browser-egress.path" <<EOF
[Unit]
Description=Suite 366 — watch for intranet-site requests for the agents' browser

[Path]
PathExists=$UPDATES_DIR/browser-egress-requested

[Install]
WantedBy=multi-user.target
EOF
  cat > "$SYSTEMD_DIR/suite366-browser-egress-refresh.service" <<EOF
[Unit]
Description=Suite 366 — keep the box's own addresses out of the agents' browser's intranet
After=network-online.target k3s.service
Wants=network-online.target
StartLimitIntervalSec=3600
StartLimitBurst=10

[Service]
Type=oneshot
EnvironmentFile=-$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh browser-egress refresh
Restart=on-failure
RestartSec=120

[Install]
WantedBy=multi-user.target
EOF
  # The customer's certificates: same pair as above, for `certificates`.
  cat > "$SYSTEMD_DIR/suite366-certificates.service" <<EOF
[Unit]
Description=Suite 366 — apply the customer's certificate authorities (triggered from the app UI)

[Service]
Type=oneshot
EnvironmentFile=-$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh certificates consume-trigger
ExecStopPost=-/bin/sh -c '[ "\$SERVICE_RESULT" = success ] || rm -f $UPDATES_DIR/certificates-requested'
EOF
  cat > "$SYSTEMD_DIR/suite366-certificates.path" <<EOF
[Unit]
Description=Suite 366 — watch for certificate requests

[Path]
PathExists=$UPDATES_DIR/certificates-requested

[Install]
WantedBy=multi-user.target
EOF
  # The cluster's upstream DNS (see converge_cluster_dns): before k3s at boot,
  # so that the pods it creates read today's servers, and again whenever
  # systemd-resolved rewrites its list — a new lease, another wifi, a cable
  # plugged in. The service only restarts CoreDNS when the list really differs.
  cat > "$SYSTEMD_DIR/suite366-dns-upstream.service" <<EOF
[Unit]
Description=Suite 366 — hand the cluster the DNS servers of the connected interface
After=systemd-resolved.service
Before=k3s.service

[Service]
Type=oneshot
EnvironmentFile=-$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh dns-upstream
# Ordered before k3s: it must never be what holds the cluster back.
TimeoutStartSec=60

[Install]
WantedBy=multi-user.target
EOF
  cat > "$SYSTEMD_DIR/suite366-dns-upstream.path" <<EOF
[Unit]
Description=Suite 366 — watch the host's DNS servers for the cluster

[Path]
PathChanged=/run/systemd/resolve/resolv.conf

[Install]
WantedBy=multi-user.target
EOF
  # The DNS fallback (see do_dns_fallback): one check a minute, from boot on.
  cat > "$SYSTEMD_DIR/suite366-dns-fallback.service" <<EOF
[Unit]
Description=Suite 366 — fall back on public resolvers while the LAN's DNS does not answer
After=systemd-resolved.service

[Service]
Type=oneshot
EnvironmentFile=-$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh dns-fallback
TimeoutStartSec=60
EOF
  cat > "$SYSTEMD_DIR/suite366-dns-fallback.timer" <<EOF
[Unit]
Description=Suite 366 — check the LAN's DNS every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF
  if [[ -d "$NM_DISPATCHER_DIR" ]]; then
    cat > "$NM_DISPATCHER_DIR/90-suite366-host-facts" <<EOF
#!/bin/sh
# Suite 366 — on address changes: refresh host.json (the app's "reach me at …")
# and the box's own addresses in the agents' browser's deny list (a separate
# unit: it may roll the release, never from inside the dispatcher).
case "\$2" in
  up|down|dhcp4-change|dhcp6-change|connectivity-change)
    $DATA_DIR/update.sh host-facts >/dev/null 2>&1
    systemctl start --no-block suite366-browser-egress-refresh.service >/dev/null 2>&1
    ;;
esac
exit 0
EOF
    chmod 0755 "$NM_DISPATCHER_DIR/90-suite366-host-facts"
  fi

  systemctl daemon-reload
  systemctl enable --now suite366-update-apply.path suite366-update-check.path \
      suite366-power-shutdown.path suite366-power-reboot.path suite366-power-booted.service \
      suite366-host-facts.service suite366-browser-egress.path \
      suite366-certificates.path >/dev/null 2>&1 \
    || warn "could not enable trigger path units (systemd offline?)."
  # Enabled for the next boots, and started now WITHOUT waiting: it may roll
  # the release, and install-units also runs at the end of an apply.
  systemctl enable suite366-browser-egress-refresh.service >/dev/null 2>&1 || true
  systemctl start --no-block suite366-browser-egress-refresh.service >/dev/null 2>&1 || true
  systemctl enable suite366-dns-upstream.service >/dev/null 2>&1 || true
  systemctl enable --now suite366-dns-upstream.path >/dev/null 2>&1 || true
  systemctl enable --now suite366-dns-fallback.timer >/dev/null 2>&1 || true
  # Belt and braces for a systemd that could not start the booted unit (or a
  # stub): the app must find power.json after install-units, whatever happened.
  published_ok "$POWER_JSON" || write_power_json idle
  write_host_json
  write_browser_egress_json
  write_certificates_json
  info "App-trigger units armed (watching $UPDATES_DIR; power requests included; intranet requests for the agents' browser too; host facts published)."
}

# --- self-update ----------------------------------------------------------------
# Refresh this script from the channel repo after a successful apply, so
# changes to the update mechanism itself roll out with regular updates (no
# per-box SSH). Best-effort, syntax-checked before swapping in.
#
# Trust comes from the SIGNED manifest, not from TLS. channel.json carries
# `updater_sha256`; the manifest's signature covers that field, so a hash match
# means this exact script was published by whoever holds our private key. TLS
# alone would only prove we reached the right host — it says nothing about who
# wrote the file, and the file runs as root on the next apply.
#
# Graduated, same as the manifest check:
#   signed manifest + matching hash -> install
#   anything else                   -> REFUSE (fail closed)
# The TLS-only rung is gone (ensure_package_public_key). And this runs on
# `apply` only — `check` used to call it too, which meant the daily timer
# replaced this script without anyone asking: the admin who confirms an
# update in the UI is the consent, and the refreshed updater is what then
# performs that apply.
self_update() {
  [[ "$SELF_UPDATE" == "1" ]] || return 0
  ensure_package_public_key
  local strict=1

  if [[ "$strict" == 1 ]]; then
    if [[ "${online_signed:-0}" != "1" ]]; then
      warn "not refreshing update.sh: the channel manifest was not signature-verified."
      return 0
    fi
    if [[ -z "${online_updater_sha:-}" ]]; then
      warn "not refreshing update.sh: the signed manifest carries no updater_sha256."
      warn "  Publish it with tools/sign-channel.sh, or the updater cannot roll forward."
      return 0
    fi
  fi

  local tmp; tmp="$(mktemp)"
  if ! curl -fsSL -m 20 "$SELF_URL" -o "$tmp" || [[ ! -s "$tmp" ]]; then
    warn "could not fetch update.sh from $SELF_URL (non-blocking)."
    rm -f "$tmp"; return 0
  fi

  if [[ "$strict" == 1 ]]; then
    local got
    got="$(sha256sum "$tmp" | awk '{print $1}')"
    if [[ "$got" != "$online_updater_sha" ]]; then
      warn "REFUSING update.sh from $SELF_URL — hash does not match the signed manifest."
      warn "  expected $online_updater_sha"
      warn "  got      $got"
      warn "  Either the channel is mid-publish, or someone is serving a different script."
      rm -f "$tmp"; return 0
    fi
  fi

  if ! bash -n "$tmp" 2>/dev/null; then
    warn "fetched update.sh does not parse — keeping the current one."
    rm -f "$tmp"; return 0
  fi
  if ! cmp -s "$tmp" "$DATA_DIR/update.sh"; then
    install -m 0700 "$tmp" "$DATA_DIR/update.sh"
    info "update.sh refreshed from $SELF_URL$([[ "$strict" == 1 ]] && printf ' (signature-verified)')."
  fi
  rm -f "$tmp"
}

# --- backup agent convergence -----------------------------------------------------
# Same trust ladder as self_update, for the same reason: backup.sh runs as root,
# nightly, holding the destination's credentials.
#
#   signed manifest + matching hash -> install
#   anything else                   -> REFUSE (fail closed; the key is always there)
#
# Two things make this more than a copy of self_update:
#
#   • A box installed before the backup layer existed has NO agent. Refreshing
#     it is not enough — the timer has to be armed too, or the file sits there
#     doing nothing. So a first install also runs `install-units`.
#   • Arming a timer is not the same as being backed up. Convergence deliberately
#     does NOT invent a repository key or a destination: the key is shown exactly
#     once, to a human, at install (see lib/backup.sh), and one silently
#     generated here would exist on precisely one disk with nobody holding a
#     copy. Instead the agent is asked to publish its state, so the box reports
#     "unconfigured" to the UI rather than looking installed and being empty.
converge_backup() {
  [[ "$SELF_UPDATE" == "1" ]] || return 0
  ensure_package_public_key
  local strict=1 fresh=0
  [[ -x "$BACKUP_AGENT" ]] || fresh=1

  if [[ "$strict" == 1 ]]; then
    if [[ "${online_signed:-0}" != "1" ]]; then
      warn "not refreshing backup.sh: the channel manifest was not signature-verified."
      return 0
    fi
    if [[ -z "${online_backup_sha:-}" ]]; then
      warn "not refreshing backup.sh: the signed manifest carries no backup_sha256."
      warn "  Publish it with tools/sign-channel.sh, or the backup agent cannot roll forward"
      warn "  and this box keeps whatever agent it was installed with."
      return 0
    fi
  fi

  local tmp; tmp="$(mktemp)"
  if ! curl -fsSL -m 20 "$BACKUP_URL" -o "$tmp" || [[ ! -s "$tmp" ]]; then
    warn "could not fetch backup.sh from $BACKUP_URL (non-blocking)."
    rm -f "$tmp"; return 0
  fi

  if [[ "$strict" == 1 ]]; then
    local got; got="$(sha256sum "$tmp" | awk '{print $1}')"
    if [[ "$got" != "$online_backup_sha" ]]; then
      warn "REFUSING backup.sh from $BACKUP_URL — hash does not match the signed manifest."
      warn "  expected $online_backup_sha"
      warn "  got      $got"
      rm -f "$tmp"; return 0
    fi
  fi

  if ! bash -n "$tmp" 2>/dev/null; then
    warn "fetched backup.sh does not parse — keeping the current one."
    rm -f "$tmp"; return 0
  fi
  if ! cmp -s "$tmp" "$BACKUP_AGENT" 2>/dev/null; then
    install -m 0700 "$tmp" "$BACKUP_AGENT"
    info "backup.sh refreshed from $BACKUP_URL$([[ "$strict" == 1 ]] && printf ' (signature-verified)')."
  fi
  rm -f "$tmp"
  # Before arming: a timer whose agent has no restic can only ever report an
  # error, and it would do so nightly.
  install_restic_online || true
  arm_backup_agent "$fresh"
}

# Shared by the online and offline paths.
arm_backup_agent() { # arm_backup_agent FRESH(0|1)
  local fresh="$1"
  [[ -x "$BACKUP_AGENT" ]] || return 0
  if [[ "$fresh" == 1 ]]; then
    log "Backup agent installed on a box that had none — arming its timer"
    DATA_DIR="$DATA_DIR" "$BACKUP_AGENT" install-units \
      || warn "could not arm the backup timer."
  elif [[ ! -e "$SYSTEMD_DIR/suite366-backup-rotate-key.path" ]]; then
    # An agent that gained a trigger (rotate-key, Dec 2026) on a box armed
    # before it: without its .path unit, the app's request would sit in the
    # shared directory with nobody reading it.
    log "Backup agent gained the key-rotation trigger — re-arming its units"
    DATA_DIR="$DATA_DIR" "$BACKUP_AGENT" install-units \
      || warn "could not arm the backup trigger units."
  fi
  # Only on a first install, and only then. A box that had no agent has no
  # destination either, so this is a cheap no-op that publishes `unconfigured`
  # and lets the UI say so. On an already-converged box it would be a full
  # backup on every daily check, on top of the nightly timer.
  if [[ "$fresh" == 1 ]]; then
    DATA_DIR="$DATA_DIR" "$BACKUP_AGENT" run >/dev/null 2>&1 || true
    # The run above migrated a legacy key into the private directory if there
    # was one; the shared path is still checked for a box whose agent could not run.
    # Not during install.sh: its setup_backup comes next and provisions the key.
    if [[ "${SUITE366_INSTALLING:-0}" != 1 \
          && ! -s "$BACKUP_PRIVATE_DIR/repo.pass" && ! -s "$BACKUP_DIR/repo.pass" ]]; then
      warn "backups are NOT configured on this appliance (no repository key)."
      warn "  Run: sudo $DATA_DIR/install.sh   (or set one up per docs/restore.md)"
    fi
  fi
}

# An agent with no restic is an armed timer that can never run. The offline
# package carries the binary; a networked box has to fetch it, and the version
# and checksum come from the SIGNED manifest so the box verifies the download
# against a hash we published rather than against whatever the server served.
#
# Best effort by design: no restic means backups do not work yet, which
# `backup.sh run` reports as an error state the UI shows. It does not mean the
# update failed.
install_restic_online() {
  [[ -x "$RESTIC_BIN" ]] && return 0
  local ver="${online_restic_ver:-}" want="${online_restic_sha:-}" arch
  if [[ -z "$ver" || -z "$want" ]]; then
    warn "no restic pin in the channel manifest — the backup agent has no binary to run."
    warn "  Publish restic_version + restic_sha256_* (tools/sign-channel.sh), or run install.sh."
    return 1
  fi
  case "$(uname -m)" in
    aarch64) arch=arm64 ;;
    x86_64)  arch=amd64 ;;
    *) warn "no pinned restic for $(uname -m)."; return 1 ;;
  esac
  have bunzip2 || { warn "bzip2 missing — cannot unpack restic."; return 1; }

  local url="https://github.com/restic/restic/releases/download/v$ver/restic_${ver}_linux_${arch}.bz2"
  local tmp; tmp="$(mktemp)"
  info "Fetching restic $ver ($arch) for the backup agent…"
  if ! curl -fsSL -m 180 "$url" -o "$tmp"; then
    rm -f "$tmp"; warn "could not download restic (offline?) — backups stay unavailable."; return 1
  fi
  local got; got="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "$got" != "$want" ]]; then
    rm -f "$tmp"
    # Fail closed: this binary runs as root, nightly, holding the destination's
    # credentials and every document that goes into the repository.
    warn "REFUSING restic — checksum does not match the signed manifest."
    warn "  expected $want"
    warn "  got      $got"
    return 1
  fi
  mkdir -p "$(dirname "$RESTIC_BIN")"; chmod 0700 "$(dirname "$RESTIC_BIN")"
  if ! bunzip2 -c "$tmp" > "$RESTIC_BIN"; then
    rm -f "$tmp"; warn "could not unpack restic."; return 1
  fi
  rm -f "$tmp"; chmod 0700 "$RESTIC_BIN"
  "$RESTIC_BIN" version >/dev/null 2>&1 || { warn "the restic binary does not run here."; return 1; }
  info "restic installed: $RESTIC_BIN ($("$RESTIC_BIN" version 2>/dev/null | head -1))"
}

# The package ships both the agent and the restic binary, and both are covered
# by the signed SHA256SUMS — the only trustworthy way to move them forward on a
# box with no outbound access. Shipping restic matters more than it looks: an
# air-gapped appliance cannot download it, so without this an offline fleet
# would carry a backup agent it can never run.
converge_backup_from_package() {
  local src="$OFFLINE_PKG/scripts/backup.sh" fresh=0
  [[ -x "$BACKUP_AGENT" ]] || fresh=1

  if [[ -s "$src" ]] && bash -n "$src" 2>/dev/null; then
    if ! cmp -s "$src" "$BACKUP_AGENT" 2>/dev/null; then
      install -m 0700 "$src" "$BACKUP_AGENT"
      info "backup.sh refreshed from the signed package."
    fi
  fi

  local rsrc="$OFFLINE_PKG/bin/restic"
  if [[ -s "$rsrc" ]]; then
    # Replace only on a real difference: an identical copy every apply would
    # churn a binary the nightly timer may be executing at that very moment.
    if ! cmp -s "$rsrc" "$RESTIC_BIN" 2>/dev/null; then
      mkdir -p "$(dirname "$RESTIC_BIN")"; chmod 0700 "$(dirname "$RESTIC_BIN")"
      install -m 0700 "$rsrc" "$RESTIC_BIN" \
        && info "restic installed from the signed package ($("$RESTIC_BIN" version 2>/dev/null | head -1))."
    fi
  fi

  [[ -x "$BACKUP_AGENT" ]] && arm_backup_agent "$fresh"
  return 0
}

# >>> SHARED vllm-db BLOCK — duplicated VERBATIM into update.sh and backup.sh
# (they are fetched and run standalone and must not depend on lib/ being
# present: backup.sh:109-111). Re-sync with tools/sync-vllm-db-block.sh;
# tools/test-vllm-db.sh FAILS if the three copies drift.
# Every function here is extracted by that test with
# `sed -n "/^name() {/,/^}/p"`, so: no one-liner bodies, and no line inside a
# body may start with `}` at column 0. >>>

# The key and the URL are interpolated into a statement run as the database
# owner, so both are WHITELISTED rather than escaped — "it looks harmless" is
# not a security property (backup.sh:898-900 makes the same argument about
# repository strings). lib/preflight.sh:469 draws `sk-` + 32 base62 chars, but
# :467 parses a re-run's key out of values.yaml with `sk-[^"]*`, which a
# hand-edited file could turn into anything: assert the shape, never assume it.
vllm_key_sane() { # vllm_key_sane KEY
  [[ "$1" =~ ^[A-Za-z0-9._-]{8,200}$ ]]
}

# `_` is deliberately absent from the host class: this string also becomes the
# left side of a SQL LIKE, where `_` and `%` are wildcards. The port is
# REQUIRED — vllm_row_scope derives the LIKE prefix by stripping `:<port>/v1`,
# and a portless URL would yield the far too broad `http:%`.
vllm_url_sane() { # vllm_url_sane URL
  [[ "$1" =~ ^https?://[0-9A-Za-z.-]+:[0-9]{2,5}/v1$ ]]
}

# The rows that are aimed at THIS box, and nothing else: the app's own seed by
# name, a seed that carries no baseUrl at all, or a row already pointing here.
vllm_row_scope() { # vllm_row_scope URL -> SQL predicate
  local prefix="${1%:*}:"
  printf "provider = 'VLLM' AND (name = 'vLLM Local' OR config->>'baseUrl' IS NULL OR config->>'baseUrl' LIKE '%s%%')" "$prefix"
}

# Postgres deployment by name pattern, never hardcoded: the chart derives every
# resource name from `appName` (backup.sh:295-297). The `|| true` is not
# decoration — the pipeline's grep exits 1 when nothing matches, and under
# `set -o pipefail` that kills the CALLER before it can report why.
vllm_pg_deploy() {
  if [[ -n "${PG_DEPLOY:-}" ]]; then
    printf '%s' "$PG_DEPLOY"
    return 0
  fi
  kc -n "$NAMESPACE" get deploy -o name 2>/dev/null \
    | sed -n 's|^deployment.apps/||p' | grep -- '-postgres$' | head -1 || true
}

# The key reaches curl through a header FILE (`-H @file`, curl >= 7.55), never
# on its argv: /proc/*/cmdline is readable by every local process, and a chat
# completion probe keeps that argv alive for up to 60 seconds. mktemp's 0600
# is the whole protection; the file is removed as soon as curl returns.
vllm_auth_header_file() { # vllm_auth_header_file KEY -> PATH
  local f=""
  f="$(mktemp)" || return 1
  printf 'Authorization: Bearer %s\n' "$1" > "$f"
  printf '%s' "$f"
}

# The one curl here that is NOT `-fsS`, and it has to be: `-f` turns a 401 into
# exit 22 and throws the status code away, and the status code IS the answer.
# `|| true` sits INSIDE the substitution so curl's own "000" survives a connect
# failure (it prints 000 and exits 7).
vllm_http_code() { # vllm_http_code URL KEY TIMEOUT [JSON_BODY]
  local url="$1" key="$2" tmo="$3" body="${4:-}" code="" hdr=""
  hdr="$(vllm_auth_header_file "$key")" || { printf '000'; return 0; }
  if [[ -n "$body" ]]; then
    code="$(curl -s -o /dev/null -m "$tmo" -w '%{http_code}' \
              -H "@$hdr" -H 'Content-Type: application/json' \
              --data-binary "$body" "$url" 2>/dev/null || true)"
  else
    code="$(curl -s -o /dev/null -m "$tmo" -w '%{http_code}' \
              -H "@$hdr" "$url" 2>/dev/null || true)"
  fi
  rm -f "$hdr"
  printf '%s' "${code:-000}"
}

# vLLM's api-key check is ASGI middleware: it runs BEFORE routing and before
# body validation. So 400/404/422/500 all mean the Authorization header was
# ACCEPTED and something else was wrong — which is what makes a cheap probe
# definitive. Only 401/403 is a bad key; only a transport failure or an nginx
# upstream error means vLLM was never reached.
vllm_verdict() { # vllm_verdict HTTP_CODE -> ok|denied|down
  case "$1" in
    401|403)            printf 'denied' ;;
    000|502|503|504|"") printf 'down' ;;
    *)                  printf 'ok' ;;
  esac
}

# Realign the stored row. Idempotent, and never fatal to its caller: a database
# that is not up yet, or an app whose migrations have not run, is a normal state
# during a first install.
reconcile_vllm_db_key() { # reconcile_vllm_db_key KEY BASE_URL
  local key="$1" url="$2" pg="" out="" scope=""
  if ! vllm_key_sane "$key"; then
    warn "vLLM provider key: '$key' is not a key shape this installer produces —"
    warn "  the AIProvider row was left alone and NO SQL was built."
    return 0
  fi
  if ! vllm_url_sane "$url"; then
    warn "vLLM provider key: '$url' is not a usable base URL (host:port required) —"
    warn "  the AIProvider row was left alone and NO SQL was built."
    return 0
  fi
  pg="$(vllm_pg_deploy)"
  if [[ -z "$pg" ]]; then
    warn "vLLM provider key: no *-postgres deployment in ns/$NAMESPACE — nothing to realign."
    return 0
  fi
  scope="$(vllm_row_scope "$url")"

  # One round trip, SQL on stdin. Three deliberate choices:
  #  • the `sh -c` argument is SINGLE-quoted so $POSTGRES_* expand INSIDE the
  #    pod (backup.sh:869's rule): no password on a host argv, and the API key
  #    never reaches an argv at all — it arrives on stdin.
  #  • the heredoc is UNQUOTED so the values interpolate, which is why the SQL
  #    contains no `$`, no backtick and no backslash-escape anywhere, and why
  #    the table guard is psql's `\if` rather than a `DO $$ ... $$` block.
  #  • the guard CANNOT live inside the statement: naming a missing table fails
  #    at PARSE time. `\if` discards the branch client-side, so nothing is sent.
  # The data-modifying CTE makes stdout a deterministic `realigned=N` from a
  # SELECT rather than psql's `UPDATE n` command tag, which `-q` suppresses.
  out="$(kc -n "$NAMESPACE" exec -i "deploy/$pg" -- \
           sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -tAq -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f -' 2>/dev/null <<SQL
SELECT CASE WHEN to_regclass('"public"."AIProvider"') IS NULL THEN 'off' ELSE 'on' END AS have_ai \gset
\if :have_ai
WITH realigned AS (
  UPDATE "public"."AIProvider"
     SET config = jsonb_set(
                    jsonb_set(coalesce(config, '{}'::jsonb),
                              '{apiKey}', to_jsonb('$key'::text), true),
                    '{baseUrl}', to_jsonb('$url'::text), true),
         "updatedAt" = now()
   WHERE $scope
     AND (config->>'apiKey' IS DISTINCT FROM '$key'
       OR config->>'baseUrl' IS DISTINCT FROM '$url')
  RETURNING 1
)
SELECT 'realigned=' || count(*) FROM realigned;
\else
\echo realigned=no-table
\endif
SQL
  )" || out=""
  case "$out" in
    realigned=no-table)
      info "vLLM provider key: no AIProvider table yet (the app's migrations have not run) — nothing to realign." ;;
    realigned=0)
      info "vLLM provider key: the stored row already matches this box." ;;
    realigned=[1-9]*)
      log "vLLM provider key: realigned ${out#realigned=} AIProvider row(s) onto the current key."
      info "  That row is the only copy an LLM call reads; a key change anywhere"
      info "  else leaves it stale and every call 401s with every pod Running." ;;
    "")
      warn "vLLM provider key: could not reach the database in deploy/$pg — row NOT realigned." ;;
    *)
      warn "vLLM provider key: unexpected psql output while realigning: $out" ;;
  esac
  :
}

# Read the key back OUT of Postgres and ask vLLM about it. Never dies: it
# records its verdict in VLLM_DB_VERIFIED and lets the caller decide. DEEP=1
# also exercises chat + embeddings (the two routes the nginx proxy sends to
# DIFFERENT containers), DEEP=0 stops at /v1/models.
verify_vllm_db_key() { # verify_vllm_db_key BASE_URL [DEEP]
  VLLM_DB_VERIFIED=unknown
  local url="$1" deep="${2:-0}" pg="" raw="" base="" dbkey="" scope=""
  local code="" verdict="" tries=2 i=0 bad=0
  local -a klist=()
  if ! vllm_url_sane "$url"; then
    warn "stored vLLM key NOT verified: '$url' is not a usable base URL."
    return 0
  fi
  pg="$(vllm_pg_deploy)"
  if [[ -z "$pg" ]]; then
    warn "stored vLLM key NOT verified: no *-postgres deployment in ns/$NAMESPACE."
    return 0
  fi
  base="${url%/v1}"
  scope="$(vllm_row_scope "$url")"

  # The SAME row scope the reconcile used, so the two can never disagree about
  # which row is ours. The `rows` sentinel is what separates "the table is there
  # and empty" from "psql never ran" — both are otherwise an empty string.
  raw="$(kc -n "$NAMESPACE" exec -i "deploy/$pg" -- \
           sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -tAq -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f -' 2>/dev/null <<SQL
SELECT CASE WHEN to_regclass('"public"."AIProvider"') IS NULL THEN 'off' ELSE 'on' END AS have_ai \gset
\if :have_ai
\echo rows
SELECT DISTINCT 'k=' || coalesce(config->>'apiKey', '')
  FROM "public"."AIProvider"
 WHERE $scope;
\else
\echo no-table
\endif
SQL
  )" || raw=""

  if [[ -z "$raw" ]]; then
    warn "could not read the stored provider key out of deploy/$pg — NOT verified."
    return 0
  fi
  if [[ "$raw" == "no-table" ]]; then
    warn "no AIProvider table yet (the app's migrations have not run) — nothing to verify."
    VLLM_DB_VERIFIED=notable
    return 0
  fi
  # Every row comes back as `k=<key>`, so a row whose config carries NO apiKey
  # is an EMPTY key rather than an absent line — otherwise it would be
  # indistinguishable from "no row at all" and a stale box would pass as fresh.
  mapfile -t klist < <(awk '/^k=/ {print substr($0, 3)}' <<<"$raw")
  if (( ${#klist[@]} == 0 )); then
    warn "no vLLM provider row on this box yet — nothing to verify."
    warn "  The app seeds one per organization, at its creation. Until the"
    warn "  first exists there is nothing that can be stale."
    VLLM_DB_VERIFIED=norow
    return 0
  fi
  if (( ${#klist[@]} > 1 )); then
    warn "${#klist[@]} DIFFERENT stored keys across the vLLM rows — realignment did not converge."
    VLLM_DB_VERIFIED=stale
    return 0
  fi
  dbkey="${klist[0]}"
  if [[ -z "$dbkey" ]]; then
    warn "the stored vLLM provider row carries NO apiKey field at all."
    warn "  The app omits it when its own env var is empty (vllm-provider.ts:42-44)."
    VLLM_DB_VERIFIED=stale
    return 0
  fi

  if [[ "$deep" == "1" ]]; then
    tries=6
  fi
  verdict=down
  for (( i = 0; i < tries; i++ )); do
    code="$(vllm_http_code "$base/v1/models" "$dbkey" 5)"
    verdict="$(vllm_verdict "$code")"
    if [[ "$verdict" != "down" ]]; then
      break
    fi
    sleep 10
  done
  if [[ "$verdict" == "denied" ]]; then
    warn "the key STORED IN POSTGRES is REJECTED by vLLM (HTTP $code on /v1/models)."
    VLLM_DB_VERIFIED=stale
    return 0
  fi
  if [[ "$verdict" == "down" ]]; then
    warn "vLLM did not answer /v1/models (HTTP $code) — stored key NOT verified."
    warn "  This is NOT a failure: the models can still be loading."
    warn "  Watch: docker logs -f suite366-vllm-llm"
    return 0
  fi
  info "  stored key accepted on /v1/models (HTTP $code)."
  VLLM_DB_VERIFIED=ok
  if [[ "$deep" != "1" ]]; then
    return 0
  fi

  # /v1/embeddings is the ONLY call that proves the embed container holds the
  # same key: lib/vllm.sh:66-73 recreates the stack only when llm/.env changed,
  # so a partial restart really can leave one container on the old key.
  if [[ -n "${LLM_MODEL:-}" ]]; then
    case "$(vllm_verdict "$(vllm_http_code "$base/v1/chat/completions" "$dbkey" 60 \
              "{\"model\":\"$LLM_MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":1}")")" in
      denied) bad=1; warn "  /v1/chat/completions REJECTED the stored key." ;;
      down)   warn "  /v1/chat/completions did not answer — not verified (models loading?)." ;;
      *)      info "  stored key accepted on /v1/chat/completions." ;;
    esac
  fi
  # A profile that runs the generative model alone (orcasaq-batch) has no
  # embed container: nothing to verify there, and "did not answer" would be
  # a false alarm on every run.
  if [[ -n "${EMBED_MODEL:-}" ]] && command -v docker >/dev/null 2>&1 \
     && ! docker inspect suite366-vllm-embed >/dev/null 2>&1; then
    info "  /v1/embeddings: no embed container (the active profile serves none) — skipped."
  elif [[ -n "${EMBED_MODEL:-}" ]]; then
    case "$(vllm_verdict "$(vllm_http_code "$base/v1/embeddings" "$dbkey" 30 \
              "{\"model\":\"$EMBED_MODEL\",\"input\":\"ping\"}")")" in
      denied) bad=1; warn "  /v1/embeddings REJECTED the stored key (the embed container is on another key)." ;;
      down)   warn "  /v1/embeddings did not answer — not verified (models loading?)." ;;
      *)      info "  stored key accepted on /v1/embeddings." ;;
    esac
  fi
  if (( bad )); then
    VLLM_DB_VERIFIED=stale
  fi
  :
}

# Derive the key, the unified-proxy URL and the model names from the box itself,
# for the two standalone scripts that know none of them. llm/.env comes FIRST on
# purpose: it is the file the vLLM containers read at start, so it holds the key
# that will actually be ACCEPTED. values.yaml is only what the app was TOLD.
# Read line by line rather than sourced — llm/.env also carries HF_TOKEN, and
# these scripts have no business holding it even briefly.
# Returns NON-ZERO when no key can be found, so callers must use `if`.
vllm_local_env() {
  VLLM_KEY=""; VLLM_URL=""
  local envf="$DATA_DIR/llm/.env" vals="$DATA_DIR/values.yaml" ip="" port="" vkey=""
  if [[ -f "$envf" ]]; then
    VLLM_KEY="$(sed -n 's/^VLLM_API_KEY=//p' "$envf" | head -1)"
    ip="$(sed -n 's/^BIND_IP=//p' "$envf" | head -1)"
    port="$(sed -n 's/^PROXY_PORT=//p' "$envf" | head -1)"
    LLM_MODEL="${LLM_MODEL:-$(sed -n 's/^LLM_MODEL=//p' "$envf" | head -1)}"
    EMBED_MODEL="${EMBED_MODEL:-$(sed -n 's/^EMBED_MODEL=//p' "$envf" | head -1)}"
    if [[ -n "$ip" && -n "$port" ]]; then
      VLLM_URL="http://$ip:$port/v1"
    fi
  fi
  # A SKIP_VLLM box has no llm/.env at all; values.yaml always exists — it is
  # what lib/preflight.sh:466-467 itself reads back on a re-run.
  if [[ -z "$VLLM_KEY" && -f "$vals" ]]; then
    VLLM_KEY="$(sed -n 's/.*VLLM_API_KEY: *"\(sk-[^"]*\)".*/\1/p' "$vals" | head -1)"
  fi
  if [[ -z "$VLLM_URL" && -f "$vals" ]]; then
    VLLM_URL="$(sed -n 's|.*VLLM_BASE_URL: *"\(http://[^"]*\)".*|\1|p' "$vals" | head -1)"
  fi
  # The divergence nobody checks today: if these two disagree, the app's own env
  # and the running containers hold DIFFERENT keys, and realigning the database
  # to either one still leaves the other path 401ing. Only a re-render plus a
  # helm upgrade fixes that, so say it instead of silently picking a winner.
  if [[ -f "$envf" && -f "$vals" ]]; then
    vkey="$(sed -n 's/.*VLLM_API_KEY: *"\(sk-[^"]*\)".*/\1/p' "$vals" | head -1)"
    if [[ -n "$vkey" && -n "$VLLM_KEY" && "$vkey" != "$VLLM_KEY" ]]; then
      warn "values.yaml and llm/.env carry DIFFERENT vLLM keys — the app's own env is"
      warn "  wrong whatever the database says. Re-run: sudo $DATA_DIR/install.sh"
    fi
  fi
  [[ -n "$VLLM_KEY" && -n "$VLLM_URL" ]]
}

# --- suite-366 >= 1.19.0: the app keeps NO vLLM row ---------------------------
# From that release the box's vLLM is an INCLUDED provider, `system-local`: the
# app reads VLLM_BASE_URL / VLLM_API_KEY from its own env (values.yaml -> the
# chart's Secret) and the active model from /appliance-llm/state.json, at run
# time, and migrates the old "vLLM Local" rows away at boot. Copy (5) above is
# gone, so realigning or verifying it would test a row that no longer exists.
# Everything DB-side below is skipped on such an app; it goes entirely at the
# release after every box runs >= 1.19.0.
#
# The version is the image tag of the RUNNING drive-app deployment (update.sh
# read_current_state's rule: the values.yaml pin can be ahead of reality when a
# helm upgrade failed), the pin only when the cluster is unreadable.
suite_app_version() {
  local v=""
  v="$(kc -n "$NAMESPACE" get deploy \
         -o jsonpath='{range .items[*].spec.template.spec.containers[*]}{.image}{"\n"}{end}' 2>/dev/null \
       | sed -n 's|.*/suite-366:||p' | head -1 || true)"
  if [[ -z "$v" && -f "$DATA_DIR/values.yaml" ]]; then
    v="$(sed -n 's/^  tag: "\(.*\)"/\1/p' "$DATA_DIR/values.yaml" | head -1)"
  fi
  printf '%s' "$v"
}

# True when the installed app reads the vLLM key from its env (>= 1.19.0).
# An unknown or unparsable version (a prerelease suffix included) is FALSE: the
# old path is harmless on a new app, the new path is a silent 401 on an old one.
app_has_local_provider() {
  local v="" min="1.19.0"
  v="$(suite_app_version)"
  v="${v#v}"
  if [[ ! "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    return 1
  fi
  [[ "$(printf '%s\n%s\n' "$min" "$v" | sort -V | head -1)" == "$min" ]]
}

# The new path's check: ask vLLM with the key the APP holds — values.yaml, which
# the chart turns into the app's env — and nothing read out of Postgres. Same
# probes and the same verdicts as verify_vllm_db_key, recorded in
# VLLM_APP_KEY_VERIFIED; VLLM_DB_VERIFIED=local says "no row, by design", which
# every DB-side consumer (summary, gate, apply.json) reads as "not ours".
verify_vllm_app_key() { # verify_vllm_app_key BASE_URL KEY [DEEP]
  VLLM_DB_VERIFIED=local
  VLLM_APP_KEY_VERIFIED=unknown
  local url="$1" key="$2" deep="${3:-0}" base="" code="" verdict="" tries=2 i=0 bad=0
  if ! vllm_url_sane "$url"; then
    warn "app's vLLM key NOT verified: '$url' is not a usable base URL."
    return 0
  fi
  if [[ -z "$key" ]]; then
    warn "app's vLLM key NOT verified: no VLLM_API_KEY in values.yaml nor llm/.env."
    return 0
  fi
  base="${url%/v1}"
  if [[ "$deep" == "1" ]]; then
    tries=6
  fi
  verdict=down
  for (( i = 0; i < tries; i++ )); do
    code="$(vllm_http_code "$base/v1/models" "$key" 5)"
    verdict="$(vllm_verdict "$code")"
    if [[ "$verdict" != "down" ]]; then
      break
    fi
    sleep 10
  done
  if [[ "$verdict" == "denied" ]]; then
    warn "the key the app holds (values.yaml -> its env) is REJECTED by vLLM (HTTP $code on /v1/models)."
    VLLM_APP_KEY_VERIFIED=stale
    return 0
  fi
  if [[ "$verdict" == "down" ]]; then
    warn "vLLM did not answer /v1/models (HTTP $code) — the app's key NOT verified."
    warn "  This is NOT a failure: the models can still be loading."
    warn "  Watch: docker logs -f suite366-vllm-llm"
    return 0
  fi
  info "  the app's key accepted on /v1/models (HTTP $code)."
  VLLM_APP_KEY_VERIFIED=ok
  if [[ "$deep" != "1" ]]; then
    return 0
  fi
  if [[ -n "${LLM_MODEL:-}" ]]; then
    case "$(vllm_verdict "$(vllm_http_code "$base/v1/chat/completions" "$key" 60 \
              "{\"model\":\"$LLM_MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":1}")")" in
      denied) bad=1; warn "  /v1/chat/completions REJECTED the app's key." ;;
      down)   warn "  /v1/chat/completions did not answer — not verified (models loading?)." ;;
      *)      info "  the app's key accepted on /v1/chat/completions." ;;
    esac
  fi
  if [[ -n "${EMBED_MODEL:-}" ]] && command -v docker >/dev/null 2>&1 \
     && ! docker inspect suite366-vllm-embed >/dev/null 2>&1; then
    info "  /v1/embeddings: no embed container (the active profile serves none) — skipped."
  elif [[ -n "${EMBED_MODEL:-}" ]]; then
    case "$(vllm_verdict "$(vllm_http_code "$base/v1/embeddings" "$key" 30 \
              "{\"model\":\"$EMBED_MODEL\",\"input\":\"ping\"}")")" in
      denied) bad=1; warn "  /v1/embeddings REJECTED the app's key (the embed container is on another key)." ;;
      down)   warn "  /v1/embeddings did not answer — not verified (models loading?)." ;;
      *)      info "  the app's key accepted on /v1/embeddings." ;;
    esac
  fi
  if (( bad )); then
    VLLM_APP_KEY_VERIFIED=stale
  fi
  :
}

# reconcile_and_check_vllm_db's branch for an app >= 1.19.0: nothing to realign,
# only the env key to prove. values.yaml FIRST here — the reverse of
# vllm_local_env's order — because the question is no longer "what will the
# containers accept" but "does the key the app was given work".
check_vllm_app_key() { # check_vllm_app_key DEEP(0|1)
  local deep="${1:-0}" appkey=""
  VLLM_DB_VERIFIED=local
  VLLM_APP_KEY_VERIFIED=unknown
  info "vLLM key: the app (>= 1.19.0, included provider system-local) reads it from its env — no database row to realign."
  if ! vllm_local_env; then
    warn "vLLM key: no key in $DATA_DIR/llm/.env nor values.yaml — NOT verified."
    return 0
  fi
  if [[ -f "$DATA_DIR/values.yaml" ]]; then
    appkey="$(sed -n 's/.*VLLM_API_KEY: *"\(sk-[^"]*\)".*/\1/p' "$DATA_DIR/values.yaml" | head -1)"
  fi
  verify_vllm_app_key "$VLLM_URL" "${appkey:-$VLLM_KEY}" "$deep"
  if [[ "${VLLM_APP_KEY_VERIFIED:-unknown}" == "stale" ]]; then
    warn "The vLLM key the app holds (values.yaml -> its env) is REJECTED by vLLM —"
    warn "  every LLM call in the app will 401. Re-run: sudo $DATA_DIR/install.sh"
  fi
  :
}

# One line per call site in the standalone scripts. DEEP=1 after something that
# re-pushed the Secret or reloaded the database; DEEP=0 for the daily check,
# which must not POST to the LLM every night.
reconcile_and_check_vllm_db() { # reconcile_and_check_vllm_db DEEP(0|1)
  local deep="${1:-0}"
  if app_has_local_provider; then
    check_vllm_app_key "$deep"
    return 0
  fi
  if ! vllm_local_env; then
    warn "vLLM provider key: no key in $DATA_DIR/llm/.env nor values.yaml — DB row left alone."
    return 0
  fi
  reconcile_vllm_db_key "$VLLM_KEY" "$VLLM_URL"
  verify_vllm_db_key "$VLLM_URL" "$deep"
  if [[ "${VLLM_DB_VERIFIED:-unknown}" == "stale" ]]; then
    warn "The vLLM key stored in Postgres is REJECTED by vLLM — every LLM call in"
    warn "  the app will 401. Re-run: sudo $DATA_DIR/install.sh"
  fi
  :
}

# <<< END SHARED vllm-db BLOCK <<<

# --- Mode dispatch ---------------------------------------------------------------
# --- Instance licence -----------------------------------------------------------
# Several organisations on one box and the box-wide seat pool are unlocked by an
# instance licence the app reads from LICENSE_KEY (README "Licensing and several
# organisations"). The host never verifies it (the app does, Ed25519): it only
# checks the SHAPE (a JWT) and the SCOPE (instance, not organisation), and
# refuses any token while the app is older than the release that gates
# organisation creation on it — on an older app a licence means unlimited
# organisations with OPEN sign-up on the LAN.
# LICENSE_MIN_APP and the three decoders are duplicated from lib/config.sh and
# lib/common.sh: this script cannot source lib/ (it runs alone on the box).
LICENSE_MIN_APP="${LICENSE_MIN_APP:-1.12.0}"
license_key_sane() { # license_key_sane TOKEN -> three base64url segments
  [[ "$1" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]
}
jwt_payload() { # jwt_payload TOKEN -> the payload JSON (jose emits it compact)
  local p; p="$(cut -d. -f2 <<<"$1" | tr '_-' '/+')"
  while (( ${#p} % 4 )); do p+="="; done
  printf '%s' "$p" | base64 -d 2>/dev/null
}
jwt_field() { # jwt_field TOKEN NAME -> the value (string or number), nested keys included
  jwt_payload "$1" | sed -n "s/.*\"$2\":\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" | head -1
}
license_key_from_values() { # license_key_from_values FILE -> token or nothing
  sed -n 's/^ *LICENSE_KEY: *"\([^"]*\)".*/\1/p' "$1" | head -1
}
license_describe() { # license_describe TOKEN
  local orgs seats exp
  orgs="$(jwt_field "$1" maxOrganizations)"; [[ -z "$orgs" || "$orgs" == "-1" ]] && orgs=unlimited
  seats="$(jwt_field "$1" includedSeats)"; [[ -z "$seats" ]] && seats="$(jwt_field "$1" maxUsers)"
  [[ -z "$seats" || "$seats" == "-1" ]] && seats=unlimited
  exp="$(date -u -d "@$(jwt_field "$1" exp)" '+%Y-%m-%d' 2>/dev/null || echo '?')"
  info "licensee      : $(jwt_field "$1" licensee)  (jti $(jwt_field "$1" jti), type $(jwt_field "$1" type))"
  info "organisations : $orgs   seats pooled across the box: $seats"
  info "expires       : $exp"
}
# Write (or replace) `secrets.LICENSE_KEY` in values.yaml, in place, touching
# nothing else — same discipline as ensure_appliance_values. The file keeps its
# 0600: it now carries a token that licenses any box trusting the public key.
license_write_values() { # license_write_values FILE TOKEN
  LICENSE_TOKEN="$2" python3 - "$1" <<'PY'
import os, re, sys
path = sys.argv[1]; token = os.environ["LICENSE_TOKEN"]
lines = open(path, encoding="utf-8").read().split("\n")
if lines and lines[-1] == "": lines.pop()
line = '  LICENSE_KEY: "%s"' % token
for i, l in enumerate(lines):
    if re.match(r"^ *LICENSE_KEY:", l):
        lines[i] = line; break
else:
    si = next((i for i, l in enumerate(lines) if re.match(r"^secrets:\s*$", l)), None)
    if si is None:
        ci = next((i for i, l in enumerate(lines) if re.match(r"^config:\s*$", l)), len(lines))
        lines[ci:ci] = ["secrets:", line, ""]
    else:
        at = si + 1
        for k in range(si + 1, len(lines)):
            if lines[k] == "" or not lines[k].startswith(" "): break
            at = k + 1
        lines[at:at] = [line]
open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
  chmod 0600 "$1"
}
do_license() { # do_license set TOKEN|- | show
  local vals="$DATA_DIR/values.yaml" token="${2:-}"
  [[ -f "$vals" ]] || die "no $vals — is Suite 366 installed?"
  case "${1:-}" in
    show)
      token="$(license_key_from_values "$vals")"
      [[ -n "$token" ]] || { info "no licence on this box: a single organisation only."; return 0; }
      license_describe "$token"; return 0 ;;
    set) ;;
    *) die "usage: update.sh license set <token|-> | license show" ;;
  esac
  [[ -n "$token" ]] || die "usage: update.sh license set <token|->  (- reads the token on stdin)"
  if [[ "$token" == "-" ]]; then token="$(head -1 | tr -d '[:space:]')"; fi
  license_key_sane "$token" || die "not a licence token (expected a JWT: three base64url segments)."
  [[ "$(jwt_field "$token" scope)" == "instance" ]] \
    || die "not an instance licence (scope \"instance\") — an organisation licence is pasted in the app's Licence page, not here."
  require_cluster_tools
  read_current_state
  if [[ -z "$cur_app" ]] || ver_gt "$LICENSE_MIN_APP" "$cur_app"; then
    die "app ${cur_app:-unknown} < $LICENSE_MIN_APP — apply the update first (sudo $DATA_DIR/update.sh apply): on an older app this key would mean unlimited organisations with OPEN sign-up."
  fi
  [[ -n "$cur_chart" ]] || die "could not read the installed chart version — is the cluster up?"
  log "Installing the instance licence"
  license_describe "$token"
  license_write_values "$vals" "$token"
  info "values.yaml updated (secrets.LICENSE_KEY)"
  # The Secret only reaches the app through a helm roll; the app reads
  # LICENSE_KEY at start, so its pods are restarted on the new Secret.
  extra_vals=()
  UPDATE_SOURCE="${UPDATE_SOURCE:-online}"
  roll_release "$cur_chart"
  local app_deploy
  app_deploy="$(kc -n "$NAMESPACE" get deploy \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[*].image}{"\n"}{end}' 2>/dev/null \
    | awk '/suite-366:/ {print $1; exit}' || true)"
  if [[ -n "$app_deploy" ]]; then
    kc -n "$NAMESPACE" rollout restart "deploy/$app_deploy" >/dev/null 2>&1 || true
    kc -n "$NAMESPACE" rollout status "deploy/$app_deploy" --timeout=5m >/dev/null 2>&1 || warn "the app is still restarting — check: sudo k3s kubectl -n $NAMESPACE get pods"
  fi
  log "Licence installed — the appliance administrators can now create organisations from the app (Appliance → Organisations)."
}

# --- the public Traefik entrypoint (lib/ingress.sh) ---------------------------------
# The tunnel's own door: Traefik entrypoint suite366-public on :8443, which
# sets X-Suite366-Ingress: public, while web/websecure strip it. Converged on
# `apply` (both paths) and `update.sh public-ingress` ONLY: converging restarts
# Traefik, and `check` is notify-only -- it reports the entrypoint missing
# (ingress_diff, in compute_diffs) so the UI offers Apply. Published in
# update.env (PUBLIC_INGRESS_PORT) for suite366-fleet's frpc once live.
# Idempotent: an unchanged HelmChartConfig does not roll Traefik.
# >>> SHARED public-ingress BLOCK >>> (lib/ingress.sh, copied verbatim into update.sh — tools/test-public-ingress.sh fails on drift)
# The contract with suite366-fleet (frpc's localPort) and the app (the header):
# constants, not settings.
PUBLIC_INGRESS_PORT=8443
PUBLIC_INGRESS_HEADER="X-Suite366-Ingress"
PUBLIC_INGRESS_WAIT="${PUBLIC_INGRESS_WAIT:-60}"   # x5 s for helm-controller to roll Traefik

# The two header middlewares. Applied BEFORE the HelmChartConfig, and checked:
# an entrypoint that names a middleware Traefik cannot find fails EVERY router
# on it — websecure included, i.e. the whole LAN.
public_ingress_middlewares() {
  cat <<EOF
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata:
  name: suite366-ingress-public
  namespace: kube-system
  labels:
    app.kubernetes.io/managed-by: suite366-deploy
spec:
  headers:
    customRequestHeaders:
      $PUBLIC_INGRESS_HEADER: "public"
---
# An empty value DELETES the header (Traefik headers middleware).
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata:
  name: suite366-ingress-strip
  namespace: kube-system
  labels:
    app.kubernetes.io/managed-by: suite366-deploy
spec:
  headers:
    customRequestHeaders:
      $PUBLIC_INGRESS_HEADER: ""
EOF
}

# Merged by k3s's helm-controller over its own traefik valuesContent (maps
# merge, lists replace — web/websecure have no middlewares of their own).
# Entrypoint-level references use the provider-qualified form
# <namespace>-<name>@kubernetescrd.
public_ingress_helmchartconfig() {
  cat <<EOF
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
  labels:
    app.kubernetes.io/managed-by: suite366-deploy
spec:
  valuesContent: |-
    providers:
      kubernetesCRD:
        enabled: true
    ports:
      web:
        http:
          middlewares:
            - kube-system-suite366-ingress-strip@kubernetescrd
      websecure:
        http:
          middlewares:
            - kube-system-suite366-ingress-strip@kubernetescrd
      suite366-public:
        port: 9443
        expose:
          default: true
        exposedPort: $PUBLIC_INGRESS_PORT
        protocol: TCP
        http:
          tls:
            enabled: true
          middlewares:
            - kube-system-suite366-ingress-public@kubernetescrd
EOF
}

public_ingress_svc_ports() { # -> the Traefik Service's ports, one per line (fails when the API does not answer)
  kc -n kube-system get svc traefik -o jsonpath='{range .spec.ports[*]}{.port}{"\n"}{end}' 2>/dev/null
}

public_ingress_live() { # -> 0 when the Service exposes the port AND both middlewares exist
  public_ingress_svc_ports | grep -qx "$PUBLIC_INGRESS_PORT" || return 1
  kc -n kube-system get middlewares.traefik.io suite366-ingress-public suite366-ingress-strip >/dev/null 2>&1
}

# Read-only, for `update.sh check` (which must never restart Traefik): 0 only
# when `apply` would actually add the entrypoint — the API answers, Traefik's
# Service is there without the port, and no foreign HelmChartConfig would make
# apply refuse anyway (an Apply button that can never succeed is worse than
# none). Any doubt answers "not missing".
public_ingress_missing() {
  local ports owner
  ports="$(public_ingress_svc_ports)" || return 1
  [[ -n "$ports" ]] || return 1
  if grep -qx "$PUBLIC_INGRESS_PORT" <<<"$ports" \
     && kc -n kube-system get middlewares.traefik.io suite366-ingress-public suite366-ingress-strip >/dev/null 2>&1; then
    return 1
  fi
  if kc -n kube-system get helmchartconfig traefik >/dev/null 2>&1; then
    owner="$(kc -n kube-system get helmchartconfig traefik -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
    [[ "$owner" == "suite366-deploy" ]] || return 1
  fi
  return 0
}

converge_public_ingress() { # -> 0 live, 1 not (nothing is published then)
  local i owner out
  # A fresh cluster may still be running k3s's traefik-crd install job.
  for i in $(seq 1 36); do
    kc get crd middlewares.traefik.io >/dev/null 2>&1 && break
    sleep 5
  done
  if ! kc wait --for=condition=Established crd/middlewares.traefik.io --timeout=60s >/dev/null 2>&1; then
    warn "public entrypoint: Traefik's Middleware CRD is not there (k3s Traefik disabled?) — not configured."
    return 1
  fi
  # One HelmChartConfig per chart: an operator's own would be clobbered.
  if kc -n kube-system get helmchartconfig traefik >/dev/null 2>&1; then
    owner="$(kc -n kube-system get helmchartconfig traefik -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
    if [[ "$owner" != "suite366-deploy" ]]; then
      warn "public entrypoint: kube-system/traefik HelmChartConfig was not written by suite366-deploy — left alone, entrypoint NOT configured."
      warn "  Merge public_ingress_helmchartconfig (lib/ingress.sh) into it by hand, then re-run."
      return 1
    fi
  fi
  if ! out="$(public_ingress_middlewares | kc apply -f - 2>&1)"; then
    warn "public entrypoint: middlewares not applied: $out"; return 1
  fi
  if ! kc -n kube-system get middlewares.traefik.io suite366-ingress-public suite366-ingress-strip >/dev/null 2>&1; then
    warn "public entrypoint: middlewares not readable after apply — HelmChartConfig NOT applied."; return 1
  fi
  if ! out="$(public_ingress_helmchartconfig | kc apply -f - 2>&1)"; then
    warn "public entrypoint: HelmChartConfig not applied: $out"; return 1
  fi
  case "$out" in
    *unchanged*) ;;
    *) info "public entrypoint: HelmChartConfig applied — k3s rolls Traefik (a few seconds without ingress)." ;;
  esac
  for i in $(seq 1 "$PUBLIC_INGRESS_WAIT"); do
    public_ingress_live && break
    sleep 5
  done
  if ! public_ingress_live; then
    warn "public entrypoint: Traefik does not expose :$PUBLIC_INGRESS_PORT yet — check: sudo k3s kubectl -n kube-system get job,pod | grep traefik"
    return 1
  fi
  if ! kc -n kube-system rollout status deploy/traefik --timeout=180s >/dev/null 2>&1; then
    warn "public entrypoint: Traefik rollout incomplete — check: sudo k3s kubectl -n kube-system get pods"
    return 1
  fi
  info "public entrypoint: suite366-public live on :$PUBLIC_INGRESS_PORT (sets $PUBLIC_INGRESS_HEADER; web/websecure strip it)."
  return 0
}

# PUBLIC_INGRESS_PORT=… in update.env: present iff the entrypoint is live.
# Removed only on a POSITIVE observation (the API answers, the port is not
# there): a transient API failure must not swing the tunnel back and forth.
record_public_ingress_port() { # record_public_ingress_port FILE LIVE(0|1)
  local f="$1" live="$2" cur new
  [[ -f "$f" ]] || return 0
  cur="$(cat "$f")"
  if [[ "$live" != 1 ]]; then
    local ports
    ports="$(public_ingress_svc_ports)" || return 0
    if grep -qx "$PUBLIC_INGRESS_PORT" <<<"$ports"; then return 0; fi
  fi
  new="$(grep -v '^PUBLIC_INGRESS_PORT=' <<<"$cur" || true)"
  if [[ "$live" == 1 ]]; then
    new="${new:+$new
}PUBLIC_INGRESS_PORT=$PUBLIC_INGRESS_PORT"
  fi
  [[ "$new" == "$cur" ]] && return 0
  if ! { ( umask 077; printf '%s\n' "$new" > "$f.tmp" ) && mv -f "$f.tmp" "$f"; }; then
    warn "could not rewrite $f (PUBLIC_INGRESS_PORT)."; rm -f "$f.tmp"; return 0
  fi
  if [[ "$live" == 1 ]]; then info "update.env: PUBLIC_INGRESS_PORT=$PUBLIC_INGRESS_PORT published."
  else warn "update.env: PUBLIC_INGRESS_PORT withdrawn (Traefik does not expose it)."; fi
}
# <<< END SHARED public-ingress BLOCK <<<

converge_public_ingress_env() {
  if converge_public_ingress; then
    record_public_ingress_port "$DATA_DIR/update.env" 1
  else
    record_public_ingress_port "$DATA_DIR/update.env" 0
  fi
}

# --- Extension hooks ------------------------------------------------------------
# A layer installed on top of this product — suite366-fleet's support access,
# console, hardening and remote publication on a rented box — is root code this
# updater knows nothing about. Without a way in, it stayed as it was installed:
# the channel rolled the app, the chart and the host layer forward and left the
# fleet layer behind, security fixes included, on boxes nobody can SSH into
# outside a support window. So the layer puts an executable in $HOOKS_DIR and is
# called with the same verb as this run (`check` daily, `apply` from the UI);
# what it fetches, verifies and converges is its own business.
#
# Trust: root runs these, so only what root alone could have written is run — a
# directory and regular files (no symlinks) owned by the user running this
# script (root; the self-test runs unprivileged), writable by nobody else.
# Anything else is skipped and said. A hook never fails the update: its exit
# code is logged, nothing more.
run_update_hooks() { # run_update_hooks check|apply
  local mode="$1" hook own perm rc me
  [[ -d "$HOOKS_DIR" ]] || return 0
  if [[ -L "$HOOKS_DIR" ]]; then warn "hooks: $HOOKS_DIR is a symlink — no hook run."; return 0; fi
  me="$(id -u)"
  read -r own perm < <(stat -c '%u %a' "$HOOKS_DIR")
  if [[ "$own" != "$me" ]] || (( 8#$perm & 8#022 )); then
    warn "hooks: $HOOKS_DIR is not root-owned or is writable by others — no hook run."; return 0
  fi
  shopt -s nullglob
  for hook in "$HOOKS_DIR"/*; do
    [[ -L "$hook" || ! -f "$hook" || ! -x "$hook" ]] && { warn "hooks: skipping $hook (not a regular executable file)."; continue; }
    read -r own perm < <(stat -c '%u %a' "$hook")
    if [[ "$own" != "$me" ]] || (( 8#$perm & 8#022 )); then
      warn "hooks: skipping $hook (not root-owned, or writable by others)."; continue
    fi
    log "Hook $(basename "$hook") $mode"
    rc=0
    DATA_DIR="$DATA_DIR" UPDATE_SOURCE="${UPDATE_SOURCE:-none}" OFFLINE_PKG="$OFFLINE_PKG" \
      PACKAGE_PUBLIC_KEY="$PACKAGE_PUBLIC_KEY" PACKAGE_PUBLIC_KEY_NEXT="$PACKAGE_PUBLIC_KEY_NEXT" \
      timeout "${HOOK_TIMEOUT:-1800}" "$hook" "$mode" || rc=$?
    if [[ "$rc" != 0 ]]; then
      warn "hook $(basename "$hook") $mode exited $rc (non-blocking)."
      logger -t suite366-update "hook $(basename "$hook") $mode exited $rc" 2>/dev/null || true
    fi
  done
  shopt -u nullglob
}

require_cluster_tools() {
  have helm || die "helm not found."
  have k3s  || die "k3s not found."
  have curl || die "curl required."
}

case "$MODE" in
  check)
    require_cluster_tools
    ensure_package_public_key
    fetch_manifest_online || true
    load_offline_source
    survey
    notify
    write_host_json
    # Convergence belongs here, not only in `apply`. `apply` runs when there is
    # something to apply; a box sitting on the current version never triggers
    # it, so putting convergence there alone means the appliances that need the
    # backup agent most — the ones nobody has touched in months — are exactly
    # the ones that never receive it.
    converge_backup
    # Same argument, applied to the vLLM key the app reads out of Postgres: the
    # box that has drifted is the box nobody has touched, so the daily check is
    # what turns "undetected until a customer complains" into "self-healed
    # within 24 hours". DEEP=0 — no nightly POST to the LLM.
    reconcile_and_check_vllm_db 0
    # And for the admission policy against CVE-2026-126533: on a box that has
    # the new updater, someone deleting it gets it back within the day.
    converge_gc_proxy_policy
    # Same argument once more, for the layers installed on top of this one.
    run_update_hooks check
    ;;
  apply)
    require_cluster_tools
    ensure_package_public_key
    fetch_manifest_online || true
    load_offline_source
    self_update_first
    survey
    do_apply
    ;;
  scan-usb)
    have openssl || die "openssl required to verify offline packages."
    require_cluster_tools
    do_scan_usb "${2:-}"
    ;;
  install-units)
    install_units
    # The end of an install: the cluster is up, with whatever DNS k3s chose.
    converge_cluster_dns
    converge_gc_proxy_policy
    ;;
  license)
    do_license "${2:-}" "${3:-}"
    ;;
  channel)
    do_channel "${2:-show}" "${3:-}"
    ;;
  power)
    do_power "${2:-}"
    ;;
  host-facts)
    do_host_facts
    ;;
  dns-upstream)
    do_dns_upstream
    ;;
  dns-fallback)
    do_dns_fallback
    ;;
  browser-egress)
    do_browser_egress "${2:-}"
    ;;
  certificates)
    do_certificates "${2:-}"
    ;;
  public-ingress)
    # What check/apply already do, on its own: for suite366-fleet, which wants
    # the entrypoint (and PUBLIC_INGRESS_PORT) before it re-points frpc.
    have k3s || die "k3s not found."
    converge_public_ingress_env
    ;;
  *)
    die "Unknown mode '$MODE' (use: check | apply | scan-usb DIR | install-units | license set <token|-> | license show | channel [show|beta [KEY]|stable] | power shutdown|reboot | host-facts | dns-upstream | dns-fallback | browser-egress consume-trigger|refresh|show | certificates consume-trigger|show | public-ingress)"
    ;;
esac
