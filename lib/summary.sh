# shellcheck shell=bash
# =============================================================================
# lib/summary.sh — final post-install summary printed to the operator.
# =============================================================================

# --- 6. Summary --------------------------------------------------------------
summary() {
  local ai db_line db_block
  # The verdict of the only check that exercises the key the app really uses —
  # the one stored in Postgres (lib/vllm-db.sh). `unknown` is not a failure:
  # vLLM may simply not have answered yet.
  case "${VLLM_DB_VERIFIED:-unknown}" in
    ok)      db_line="verified — vLLM accepted it on /v1/models, chat and embeddings" ;;
    stale)   db_line="!! STALE — every LLM call in the app will return 401 (see the error below)" ;;
    norow)   db_line="not created yet (no organisation on the box) — nothing to verify" ;;
    notable) db_line="no AIProvider table yet (the app's migrations have not run)" ;;
    skipped) db_line="not verified (SKIP_VLLM)" ;;
    *)       db_line="NOT verified — vLLM did not answer; the models may still be loading" ;;
  esac
  db_block="   • Key stored in Postgres      : $db_line
       That row is what an LLM call actually reads; the four other copies of the
       key are only what fed it. See lib/vllm-db.sh."
  # suite-366 >= 1.19.0 keeps no row: the app reads the key from its own env
  # (included provider system-local), so that is the copy the verdict is about.
  if [[ "${VLLM_DB_VERIFIED:-unknown}" == "local" ]]; then
    case "${VLLM_APP_KEY_VERIFIED:-unknown}" in
      ok)    db_line="verified — vLLM accepted it on /v1/models, chat and embeddings" ;;
      stale) db_line="!! REJECTED by vLLM — every LLM call in the app will return 401" ;;
      *)     db_line="NOT verified — vLLM did not answer; the models may still be loading" ;;
    esac
    db_block="   • Key the app reads (env)     : $db_line
       Read from values.yaml through the chart's Secret; the app keeps no copy
       in its database (included provider system-local, app >= 1.19.0)."
  fi
  if [[ "$SKIP_VLLM" == "1" ]]; then
    ai=" Local AI (vLLM): NOT deployed (test mode)."
  else
    ai=$(cat <<AI
 Local AI (wired AUTOMATICALLY into Suite 366 via PR #325 env contract):
   • Unified endpoint (nginx)    : http://$SUITE_IP:$PROXY_PORT/v1
       /v1/embeddings -> vllm-embed ; /v1/audio/* -> vllm-stt ; everything else -> vllm-llm.
       ($SUITE_IP is the stable internal IP — reach it from the box; it is
        network-independent so the app keeps working across LAN changes/offline.)
   • Direct vLLM endpoints (debug, from the box):
       - Generative : http://$SUITE_IP:$LLM_PORT/v1   (model: $LLM_MODEL)
       - Embeddings : ${EMBED_MODEL_SERVED:+http://$SUITE_IP:$EMBED_PORT/v1 (model: $EMBED_MODEL)}${EMBED_MODEL_SERVED:-none — the $LLM_PROFILE profile runs the generative model alone}
       - Transcription : ${LLM_STT_MODEL:+http://$SUITE_IP:$STT_PORT/v1 (model: $LLM_STT_MODEL)}${LLM_STT_MODEL:-none — the $LLM_PROFILE profile leaves no room for it}
   • API key (shared by vLLM + Suite 366): fingerprint $(printf '%s' "$VLLM_API_KEY" | sha256sum | cut -c1-12)
       In clear in $DATA_DIR/llm/.env (root-only) — not reprinted here, for the
       reason given for the backup key below.
$db_block
   -> The chart receives VLLM_BASE_URL + VLLM_MODEL_* + VLLM_API_KEY via
      values.yaml; chooseDefaultModel() picks vLLM by default.
   -> Org admins can still register additional "CUSTOM" providers for
      per-org overrides; the system defaults stay on local vLLM.
AI
)
  fi
  # DNS / TLS guidance depends on the two choices made in gather_hosts(); a
  # summary that told every box to install a local CA and wait for mDNS was
  # actively misleading on a box using the customer's DNS and certificates.
  local dns_block tls_block mdns_on=""
  if [[ "$HOST_MODE" == "mdns" || -n "${LOCAL_APP_HOST:-}" ]]; then mdns_on=1; fi
  if [[ "$HOST_MODE" == "mdns" ]]; then
    dns_block=" DNS: these names are published via mDNS on the current LAN IP.
      LAN machines with mDNS (macOS, Windows 10+, Linux+nss-mdns) resolve them
      with no configuration. mDNS does not cross VPNs or multicast-blocking
      networks — fallback: add the names to those clients' /etc/hosts."
  elif [[ "$HOST_MODE" == "proxy" ]]; then
    # Nothing to create: the public names are ours and already point at the
    # proxy, and the LAN names are published over multicast by this box. Saying
    # "required records" here would send an operator to configure a zone they
    # do not own for a box that is already reachable.
    dns_block=" DNS: nothing to create. $DOMAIN is resolved publicly and points at
      Scriptor's proxy, which reaches this box through the tunnel remote.sh
      opens."
    if [[ -n "${LOCAL_APP_HOST:-}" ]]; then
      dns_block+="
      The LAN names are published over mDNS on the current LAN IP, exactly as
      on an unpublished box — so LAN clients need no configuration either.
      mDNS does not cross VPNs or multicast-blocking networks; those clients
      can use the public names, which work from anywhere."
    fi
    if (( ${#DNS_TODO[@]} )); then
      local ptodo
      dns_block+="
   !! Still to check:"
      for ptodo in "${DNS_TODO[@]}"; do dns_block+="
        $ptodo"; done
    fi
  else
    local w=0 h
    for h in "$APP_HOST" "$OFFICE_HOST" "$LIVEKIT_HOST" "$TURN_HOST"; do
      (( ${#h} > w )) && w=${#h}
    done
    dns_block=" DNS: resolved by YOUR DNS servers (no mDNS is installed).
      Required records, all pointing at this host:"
    for h in "$APP_HOST" "$OFFICE_HOST" "$LIVEKIT_HOST" "$TURN_HOST"; do
      dns_block+="
        $(printf '%-*s' "$w" "$h")  A  $HOST_IP"
    done
    dns_block+="
      A single wildcard (*.$DOMAIN A $HOST_IP) covers all four."
    if (( ${#DNS_TODO[@]} )); then
      dns_block+="
   !! ${#DNS_TODO[@]} of these do NOT resolve to $HOST_IP yet — the appliance
      is not reachable by name until they do:"
      local todo
      for todo in "${DNS_TODO[@]}"; do dns_block+="
        $todo"; done
    fi
  fi

  # The LAN names, when the box keeps them. Worth its own block rather than a
  # line in the DNS one: an operator reading this has to know both that the old
  # URL still works and that signing in on one name does not sign them in on
  # the other.
  local lan_block=""
  if [[ -n "${LOCAL_APP_HOST:-}" ]]; then
    lan_block="
 On the LAN, unchanged and with no configuration anywhere:

 Application :   https://$LOCAL_APP_HOST
 OnlyOffice  :   https://$LOCAL_OFFICE_HOST
 LiveKit     :   wss://$LOCAL_LIVEKIT_HOST

      A browser gets the editor and the meeting socket matching the name it
      arrived on, so both keep working with the WAN down — LiveKit media goes
      straight to this box over UDP. The TURN relay stays on $TURN_HOST
      alone: a WAN client cannot reach the LAN address LiveKit advertises and
      must relay, while a LAN client reaches it directly and does not.
      Sessions are per-name: signing in on one does not sign you in on the
      other, and e-mailed links always point at $APP_HOST."
  fi

  if [[ "$TLS_MODE" == "provided" ]]; then
    tls_block=" TLS: your own certificates are installed (TLS_MODE=provided).
      Nothing to deploy on client machines, as long as they already trust the
      issuing CA.$( [[ -f "$DATA_DIR/suite366-issuing-ca.crt" ]] && printf '
      A copy of the CA you supplied: /usr/local/share/suite366-issuing-ca.crt' )
      Renewal is YOUR process: replace the certificate in the Secrets
      $APP_TLS_SECRET / $OFFICE_TLS_SECRET / $LIVEKIT_TLS_SECRET /
      $TURN_TLS_SECRET$( [[ "${PASSBOLT_ENABLED:-false}" == "true" ]] && printf ' / %s' "$PASSBOLT_TLS_SECRET" ) (namespace $NAMESPACE), then restart livekit for TURN.
      Nothing on this box watches their expiry."
  elif [[ "$TLS_MODE" == "pushed" ]]; then
    tls_block=" TLS: the public names use a certificate issued by the Scriptor proxy
      and renewed by it — nothing to install on any client."
    if [[ -n "${LOCAL_APP_HOST:-}" ]]; then
      tls_block+="
      The LAN names use the local CA instead (a public issuer cannot validate
      a .local name), so clients that browse by LAN name need it once:
      /usr/local/share/suite366-local-ca.crt   (world-readable, ready to scp)
      $DATA_DIR/suite366-local-ca.crt          (same file, root-only)"
    fi
  else
    tls_block=" TLS trust: install the local CA on each client machine
      /usr/local/share/suite366-local-ca.crt   (world-readable, ready to scp)
      $DATA_DIR/suite366-local-ca.crt          (same file, root-only)"
  fi

  # The key itself was printed once, when it was generated (lib/backup.sh).
  # Only its fingerprint is repeated here: re-printing a secret at the end of
  # every re-install is how it ends up in a ticket.
  local backup_block
  if [[ "${SKIP_BACKUP:-0}" == "1" ]]; then
    backup_block=" Backups         : NOT installed (SKIP_BACKUP=1)."
  elif [[ -n "${BACKUP_REPO:-}" ]]; then
    backup_block=" Backups         : nightly at $BACKUP_SCHEDULE -> $BACKUP_REPO
                   keep ${BACKUP_KEEP_DAILY}d/${BACKUP_KEEP_WEEKLY}w/${BACKUP_KEEP_MONTHLY}m ; key fingerprint $(sha256sum "$BACKUP_PRIVATE_DIR/repo.pass" 2>/dev/null | cut -c1-12)
                   Now      : sudo $DATA_DIR/backup.sh run
                   State    : sudo $DATA_DIR/backup.sh status
                   !! The encryption key exists ONLY on this box. Store it."
  else
    backup_block=" Backups         : mechanism installed, NO DESTINATION SET.
                   Nothing is being backed up. To turn it on:
                     sudo \$EDITOR $BACKUP_PRIVATE_DIR/backup.env   (BACKUP_REPO=…)
                     sudo $DATA_DIR/backup.sh init && sudo $DATA_DIR/backup.sh run"
  fi

  # Passbolt (lib/passbolt.sh): which one the organisations get by default, and
  # how the first administrator reaches it — the one thing a box without SMTP
  # cannot tell anybody by mail.
  local passbolt_block
  case "$PASSBOLT_MODE" in
    bundled)
      passbolt_block=" Passbolt        : https://$PASSBOLT_HOST — the default password manager of
                   every organisation (agents' browser sign-in).
                   ${ADMIN_EMAIL:+First administrator: $ADMIN_EMAIL (set-up link by mail$( [[ -z "$PASSBOLT_SMTP_HOST" ]] && printf ' — none: no SMTP' )).
                   }Set-up / recovery link for anyone, without mail:
                     sudo $DATA_DIR/update.sh passbolt link <e-mail> [--admin]
                   Organisation administrators may pick another one in the app."
      if [[ "$HOST_MODE" == "proxy" ]]; then
        passbolt_block+="
                   LAN name only: members open it from the office network."
      fi
      ;;
    external)
      passbolt_block=" Passbolt        : $PASSBOLT_EXTERNAL_URL (yours) — the default of every
                   organisation; administrators may pick another one in the app."
      ;;
    *)
      passbolt_block=" Passbolt        : none by default; organisation administrators may give
                   their own in the app (Settings > Organisation > Integrations)."
      ;;
  esac

  # The licence decides how many organisations the box may host and pools the
  # seats across them; its ABSENCE is the common case on a fresh box and is
  # said plainly rather than left for the first "cannot create organisation".
  local lic_block first_block
  if [[ -n "${LICENSE_KEY:-}" ]]; then
    lic_block=" Licence         : $(jwt_field "$LICENSE_KEY" licensee) — up to $(jwt_field "$LICENSE_KEY" maxOrganizations | sed 's/^-1$/unlimited/;s/^$/unlimited/') organisations,
                   $(jwt_field "$LICENSE_KEY" includedSeats | sed 's/^-1$/unlimited/;s/^$/?/') seats pooled across the box,
                   expires $(date -u -d "@$(jwt_field "$LICENSE_KEY" exp)" '+%Y-%m-%d' 2>/dev/null || echo '?') (jti $(jwt_field "$LICENSE_KEY" jti)).
                   Rotate   : sudo $DATA_DIR/update.sh license set -"
  else
    lic_block=" Licence         : NONE — this box hosts a SINGLE organisation.
                   To license it: sudo $DATA_DIR/update.sh license set -
                   (token from the owner, README \"Licensing and several organisations\")"
  fi
  if [[ "${APPLIANCE_CLAIM_LAN_ONLY:-}" == "1" ]]; then
    first_block=" First sign-in   : first administrator: created from the LAN (unclaimed box).
                   Not through the public tunnel (APPLIANCE_CLAIM_LAN_ONLY)${ADMIN_EMAIL:+;
                   only $ADMIN_EMAIL may claim it}. Update, model, backups,
                   publication and support windows are box-wide and reserved to
                   that role."
  else
    first_block=" First sign-in   : only $ADMIN_EMAIL may register the first organisation
                   (APPLIANCE_ADMIN_EMAIL); that account becomes the appliance
                   administrator. Update, model, backups, publication and support
                   windows are box-wide and reserved to that role."
  fi

  cat <<EOF

$(printf "${c_g}========================================================================${c_0}")
$(printf "${c_b} Suite 366 installed on the DGX Spark${c_0}")
$(printf "${c_g}========================================================================${c_0}")

 Application :   https://$APP_HOST
 OnlyOffice  :   https://$OFFICE_HOST
 LiveKit     :   wss://$LIVEKIT_HOST
 TURN        :   $TURN_HOST:5349
$lan_block

$ai

$tls_block

$dns_block

 Network     : cluster pinned to $SUITE_IP on $SUITE_IFACE (stable, survives
                   LAN changes/offline). External access follows the current
                   LAN IP via Traefik$( [[ -n "$mdns_on" ]] && printf ' + dynamic mDNS' ).
 systemd services: suite366-net, suite366-vllm$( [[ -n "$mdns_on" ]] && printf ', suite366-avahi-aliases' ), k3s
$backup_block
$passbolt_block
$lic_block
$first_block
 Updates         : checked daily (suite366-update.timer, notify-only).
                   Check now : sudo $DATA_DIR/update.sh check
                   Apply     : sudo $DATA_DIR/update.sh apply
                   A pending update drops a marker at $DATA_DIR/update-available.
 Diagnostics     : sudo k3s kubectl -n $NAMESPACE get pods
 Uninstall       : sudo $DATA_DIR/uninstall.sh   (KEEP_MODELS=1 to keep models)
 Security        : $DATA_DIR is 0700 (root-only); the kubeconfig at
                   $KUBECONFIG_PATH is 0600 — use sudo to inspect.

$(printf "${c_g}========================================================================${c_0}")
EOF
}
