# shellcheck shell=bash
# =============================================================================
# lib/updater.sh — installs update.sh + a daily systemd timer that polls the
# channel manifest and NOTIFIES on a new release (never auto-applies).
# =============================================================================

# --- 5b. Update checker (daily systemd timer, notify-only) ------------------
# Installs update.sh + a daily timer that polls the channel manifest and
# NOTIFIES when a newer chart/vLLM image is published (it never auto-applies —
# `update.sh apply` is the manual trigger). The manifest lives in the repo, so
# rolling the fleet forward is a single commit on your side.
setup_update_timer() {
  log "Update checker (daily timer, notify-only)"
  fetch "update.sh" > "$DATA_DIR/update.sh"
  chmod 0700 "$DATA_DIR/update.sh"

  # Stage the uninstaller alongside update.sh so the box can be cleanly torn
  # down offline + interactively (`sudo $DATA_DIR/uninstall.sh`), without
  # re-fetching. 0700 — it's destructive and lives in the root-only $DATA_DIR.
  fetch "uninstall.sh" > "$DATA_DIR/uninstall.sh"
  chmod 0700 "$DATA_DIR/uninstall.sh"

  # The signing key, so that the first `check` already runs strict (update.sh
  # writes it too when missing, from the same embedded default). Never
  # overwritten: a box whose operator installed another key keeps it.
  if [[ ! -s "$PACKAGE_PUBLIC_KEY" ]]; then
    ( umask 022; printf '%s\n' "$PACKAGE_PUBLIC_KEY_PEM" > "$PACKAGE_PUBLIC_KEY" )
    info "package signing key installed at $PACKAGE_PUBLIC_KEY (signed channels required)."
  fi

  # Config consumed by update.sh both on manual runs (sourced) and via the
  # systemd unit (EnvironmentFile). 0600 — it just carries non-secret config,
  # but lives in the root-only $DATA_DIR anyway.
  #
  # The hostname/TLS identity is recorded here too, because it is the box's
  # install-time identity and three other things need it later without asking
  # anyone: uninstall.sh (to find its own CoreDNS entries), the fleet inventory,
  # and any future re-render of values.yaml.
  ( umask 077
    cat > "$DATA_DIR/update.env" <<EOF
MANIFEST_URL=$MANIFEST_URL
DOMAIN=$DOMAIN
HOST_MODE=$HOST_MODE
APP_HOST=$APP_HOST
OFFICE_HOST=$OFFICE_HOST
LIVEKIT_HOST=$LIVEKIT_HOST
TURN_HOST=$TURN_HOST
LOCAL_DOMAIN=$LOCAL_DOMAIN
LOCAL_APP_HOST=$LOCAL_APP_HOST
LOCAL_OFFICE_HOST=$LOCAL_OFFICE_HOST
LOCAL_LIVEKIT_HOST=$LOCAL_LIVEKIT_HOST
LOCAL_TURN_HOST=$LOCAL_TURN_HOST
PASSBOLT_MODE=$PASSBOLT_MODE
PASSBOLT_HOST=$PASSBOLT_HOST
TLS_MODE=$TLS_MODE
CHART_REF=$CHART_REF
NAMESPACE=$NAMESPACE
RELEASE=$RELEASE
DATA_DIR=$DATA_DIR
KUBECONFIG_PATH=$KUBECONFIG_PATH
UPDATE_WEBHOOK=$UPDATE_WEBHOOK
PACKAGE_PUBLIC_KEY=$PACKAGE_PUBLIC_KEY
EOF
  )
  # The tunnel's entrypoint, for suite366-fleet's frpc — only when
  # setup_public_ingress saw it live (update.sh keeps it converged after that).
  record_public_ingress_port "$DATA_DIR/update.env" "${PUBLIC_INGRESS_LIVE:-0}"

  # Units generated inline (not fetched) so the $DATA_DIR path is baked in,
  # matching how suite366-vllm.service is created.
  cat > /etc/systemd/system/suite366-update.service <<EOF
[Unit]
Description=Suite 366 — update check (notify-only)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
EnvironmentFile=$DATA_DIR/update.env
ExecStart=$DATA_DIR/update.sh check
EOF

  cat > /etc/systemd/system/suite366-update.timer <<EOF
[Unit]
Description=Suite 366 — daily update check

[Timer]
# Once a day, with up to 1h of jitter so a fleet doesn't hit the manifest in
# lockstep. Persistent: runs on next boot if a scheduled tick was missed.
OnCalendar=daily
RandomizedDelaySec=3600
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now suite366-update.timer
  info "Timer armed. Check now: sudo $DATA_DIR/update.sh check ; apply: … apply"

  # App <-> host update bridge: $DATA_DIR/updates is hostPath-mounted into the
  # drive-app pod (see values.yaml extraVolumes). update.sh prepares the dir
  # (root:1001 0770 — the pod runs as 1001 and k8s does not fsGroup-chown
  # hostPath volumes) and installs the .path units that fire check/apply when
  # the app drops a trigger file. DATA_DIR is passed explicitly: update.sh
  # would otherwise fall back to its default when the install overrides it.
  # shellcheck disable=SC2097,SC2098  # DATA_DIR is already set; the prefix only re-exports it into the child
  DATA_DIR="$DATA_DIR" "$DATA_DIR/update.sh" install-units
  # First state.json so the app UI has something to show before the first
  # daily tick (non-blocking — the box may be offline right after install).
  # SUITE366_INSTALLING: setup_backup runs right after this and provisions the
  # key, so the check must not announce "backups are NOT configured" here.
  # shellcheck disable=SC2097,SC2098  # DATA_DIR is already set; the prefix only re-exports it into the child
  DATA_DIR="$DATA_DIR" SUITE366_INSTALLING=1 "$DATA_DIR/update.sh" check || warn "initial update check failed (non-blocking)."
}
