# shellcheck shell=bash
# =============================================================================
# lib/passbolt.sh — the password manager of the agents' browser (assisted
# sign-in, suite-366 documentation/37 § « Connexion assistée et Passbolt »).
#
# PASSBOLT_MODE decides which Passbolt the app offers EVERY organisation by
# default (the chart sets PASSBOLT_DEFAULT_URL on drive-app; chart drive
# >= 0.13.0). An organisation administrator can still pick another Passbolt, or
# none, in the app (Settings > Organisation > Integrations).
#   bundled  : Passbolt CE + its own MariaDB, deployed by the chart next to the
#              app, at PASSBOLT_HOST (default passbolt.<DOMAIN>). The default.
#   external : the customer's own Passbolt, at PASSBOLT_URL. Nothing deployed.
#   off      : no default Passbolt; each organisation may still give its own.
#
# ONE name, never a LAN/public pair: Passbolt has a single APP_FULL_BASE_URL,
# which is the domain of the JWT sign-in challenge drive-app answers and the
# domain the members' browser extension binds to. So in `proxy` mode the
# bundled Passbolt lives on the LAN name only (passbolt.<LOCAL_DOMAIN>): the
# public names and their certificates belong to the Scriptor proxy, which does
# not know about a fifth one yet. Without LAN names there is nowhere to put it,
# and it is not deployed.
#
# Mail: invitations and set-up links go out through PASSBOLT_SMTP_* when set.
# Without SMTP they stay queued in Passbolt, and the appliance administrator
# gets the links with `update.sh passbolt link <e-mail>` instead.
# =============================================================================

# Bundled images, pinned like every other image on the box (offline restarts).
# Also pre-pulled by prepull_images and bundled by tools/build-offline-package.sh.
PASSBOLT_IMAGE="${PASSBOLT_IMAGE:-passbolt/passbolt:5.19.0-1-ce-non-root}"
PASSBOLT_MARIADB_IMAGE="${PASSBOLT_MARIADB_IMAGE:-mariadb:11.8.10}"

# Values substituted into values.yaml by deploy_suite (lib/suite.sh). Derived
# here, never read from the environment.
PASSBOLT_ENABLED=false
PASSBOLT_EXTERNAL_URL=""
PASSBOLT_CLUSTER_ISSUER=""

# A value going into a double-quoted YAML scalar AND a sed replacement: YAML
# escapes first (backslash, double quote), then the sed specials (& | \).
# Newlines are refused upstream: neither layer can carry one.
passbolt_yaml_sed_esc() { # passbolt_yaml_sed_esc VALUE
  printf '%s' "$1" | sed -e 's/[\\"]/\\&/g' -e 's/[&|\\]/\\&/g'
}

# http(s)://host[:port][/path], no credentials, query or fragment — what the
# app's normalizePassboltUrl accepts, minus what a shell check cannot judge.
passbolt_url_ok() { # passbolt_url_ok URL
  [[ "$1" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$ ]]
}

gather_passbolt() {
  PASSBOLT_MODE="${PASSBOLT_MODE,,}"
  PASSBOLT_ENABLED=false
  PASSBOLT_EXTERNAL_URL=""
  case "$PASSBOLT_MODE" in
    off)
      PASSBOLT_HOST=""
      info "Passbolt: none by default (an organisation administrator can still give one in the app)."
      return 0
      ;;
    external)
      PASSBOLT_HOST=""
      [[ -n "$PASSBOLT_URL" ]] \
        || die "PASSBOLT_MODE=external needs PASSBOLT_URL (the address of your Passbolt, e.g. https://passbolt.acme.fr)."
      passbolt_url_ok "$PASSBOLT_URL" \
        || die "PASSBOLT_URL='$PASSBOLT_URL' is not an http(s) address without credentials, query or fragment."
      PASSBOLT_EXTERNAL_URL="${PASSBOLT_URL%/}"
      info "Passbolt: your own, $PASSBOLT_EXTERNAL_URL (nothing deployed; it must answer drive-app from this box)."
      return 0
      ;;
    bundled) ;;
    *) die "PASSBOLT_MODE='$PASSBOLT_MODE' is invalid (expected: bundled, external or off)." ;;
  esac

  if [[ "$HOST_MODE" == "proxy" ]]; then
    if [[ -z "${LOCAL_APP_HOST:-}" ]]; then
      warn "Passbolt: not deployed. In proxy mode it is served on the LAN name only"
      warn "  (its single address cannot be both public and local), and LOCAL_DOMAIN"
      warn "  is empty. Set LOCAL_DOMAIN, or PASSBOLT_MODE=external with PASSBOLT_URL."
      PASSBOLT_MODE=off
      PASSBOLT_HOST=""
      return 0
    fi
    PASSBOLT_HOST="${PASSBOLT_HOST:-passbolt.$LOCAL_DOMAIN}"
  else
    PASSBOLT_HOST="${PASSBOLT_HOST:-passbolt.$DOMAIN}"
    if [[ "$HOST_MODE" == "dns" ]]; then
      ask PASSBOLT_HOST "  Passbolt host" "$PASSBOLT_HOST"
    fi
  fi
  PASSBOLT_HOST="${PASSBOLT_HOST,,}"
  [[ "$PASSBOLT_HOST" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
    || die "'$PASSBOLT_HOST' is not a valid FQDN (letters, digits, '-', at least one dot)."
  # Same rule as check_host_mode, for the same reason: a name that the chosen
  # resolver never answers installs fine and works nowhere.
  case "$HOST_MODE" in
    mdns|proxy)
      [[ "$PASSBOLT_HOST" == *.local ]] \
        || die "PASSBOLT_HOST='$PASSBOLT_HOST' must end in .local: it is published over mDNS."
      ;;
    dns)
      [[ "$PASSBOLT_HOST" != *.local ]] \
        || die "HOST_MODE=dns with PASSBOLT_HOST='$PASSBOLT_HOST': .local is reserved for mDNS."
      ;;
  esac
  local h
  for h in "$APP_HOST" "$OFFICE_HOST" "$LIVEKIT_HOST" "$TURN_HOST" "$DOMAIN" \
           "${LOCAL_APP_HOST:-}" "${LOCAL_OFFICE_HOST:-}" "${LOCAL_LIVEKIT_HOST:-}" \
           "${LOCAL_TURN_HOST:-}"; do
    [[ "$PASSBOLT_HOST" != "$h" ]] \
      || die "PASSBOLT_HOST='$PASSBOLT_HOST' is already another name of this box: it needs its own."
  done

  # Certificate. local-ca: the Ingress annotation, like OnlyOffice. provided:
  # one more pair, checked like the four others. pushed (proxy): a LAN name, so
  # an explicit local-CA Certificate (issue_local_certs), never the annotation
  # — the issuer annotation is off in that mode for the public Secrets' sake.
  PASSBOLT_CLUSTER_ISSUER="$CLUSTER_ISSUER"
  if [[ "$TLS_MODE" == "provided" ]]; then
    resolve_tls_pair PASSBOLT
  fi

  passbolt_check_smtp

  if [[ "$HOST_MODE" == "dns" ]]; then
    local got
    got="$(getent ahostsv4 "$PASSBOLT_HOST" 2>/dev/null | awk '{print $1; exit}' || true)"
    if [[ -z "$got" ]]; then
      DNS_TODO+=("$PASSBOLT_HOST  A  $HOST_IP   (does not resolve)")
      warn "Passbolt: $PASSBOLT_HOST does not resolve yet."
    elif [[ "$got" != "$HOST_IP" ]]; then
      DNS_TODO+=("$PASSBOLT_HOST  A  $HOST_IP   (currently $got)")
      warn "Passbolt: $PASSBOLT_HOST -> $got (expected $HOST_IP)."
    fi
  fi

  PASSBOLT_ENABLED=true
  info "Passbolt: bundled, https://$PASSBOLT_HOST${ADMIN_EMAIL:+ (first administrator: $ADMIN_EMAIL)}."
  if [[ -z "$PASSBOLT_SMTP_HOST" ]]; then
    info "  No PASSBOLT_SMTP_HOST: invitations stay queued; get the links with"
    info "  sudo $DATA_DIR/update.sh passbolt link <e-mail>"
  fi
}

# Every SMTP value lands in values.yaml: one line each, no control character.
passbolt_check_smtp() {
  local v
  for v in PASSBOLT_SMTP_HOST PASSBOLT_SMTP_PORT PASSBOLT_SMTP_USER PASSBOLT_SMTP_PASSWORD \
           PASSBOLT_SMTP_FROM PASSBOLT_SMTP_TLS; do
    [[ "${!v}" != *[[:cntrl:]]* ]] || die "$v holds a control character (newline?)."
  done
  if [[ -z "$PASSBOLT_SMTP_HOST" ]]; then return 0; fi
  [[ "$PASSBOLT_SMTP_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
    || die "PASSBOLT_SMTP_HOST='$PASSBOLT_SMTP_HOST' is not a host name."
  [[ "$PASSBOLT_SMTP_PORT" =~ ^[0-9]{1,5}$ ]] \
    || die "PASSBOLT_SMTP_PORT='$PASSBOLT_SMTP_PORT' is not a port."
  [[ "$PASSBOLT_SMTP_TLS" == "true" || "$PASSBOLT_SMTP_TLS" == "false" ]] \
    || die "PASSBOLT_SMTP_TLS must be true or false."
  [[ -z "$PASSBOLT_SMTP_FROM" || "$PASSBOLT_SMTP_FROM" =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] \
    || die "PASSBOLT_SMTP_FROM='$PASSBOLT_SMTP_FROM' is not an e-mail address."
  :
}

# The sed expressions deploy_suite adds for the `passbolt:` block of values.yaml.
# Printed one per line; the caller reads them into an array of `-e` arguments.
passbolt_values_sed() {
  printf '%s\n' \
    "s|@PASSBOLT_ENABLED@|$PASSBOLT_ENABLED|g" \
    "s|@PASSBOLT_EXTERNAL_URL@|$(passbolt_yaml_sed_esc "$PASSBOLT_EXTERNAL_URL")|g" \
    "s|@PASSBOLT_HOST@|${PASSBOLT_HOST:-}|g" \
    "s|@PASSBOLT_CLUSTER_ISSUER@|$PASSBOLT_CLUSTER_ISSUER|g" \
    "s|@PASSBOLT_TLS_SECRET@|$PASSBOLT_TLS_SECRET|g" \
    "s|@PASSBOLT_IMAGE@|$PASSBOLT_IMAGE|g" \
    "s|@PASSBOLT_MARIADB_IMAGE@|$PASSBOLT_MARIADB_IMAGE|g" \
    "s|@PASSBOLT_SMTP_HOST@|$(passbolt_yaml_sed_esc "$PASSBOLT_SMTP_HOST")|g" \
    "s|@PASSBOLT_SMTP_PORT@|${PASSBOLT_SMTP_PORT:-587}|g" \
    "s|@PASSBOLT_SMTP_TLS@|${PASSBOLT_SMTP_TLS:-true}|g" \
    "s|@PASSBOLT_SMTP_USER@|$(passbolt_yaml_sed_esc "$PASSBOLT_SMTP_USER")|g" \
    "s|@PASSBOLT_SMTP_PASSWORD@|$(passbolt_yaml_sed_esc "$PASSBOLT_SMTP_PASSWORD")|g" \
    "s|@PASSBOLT_SMTP_FROM@|$(passbolt_yaml_sed_esc "$PASSBOLT_SMTP_FROM")|g"
}

# The name to publish over mDNS and to map in CoreDNS; nothing unless bundled.
passbolt_names() {
  if [[ "$PASSBOLT_ENABLED" == "true" && -n "${PASSBOLT_HOST:-}" ]]; then
    printf '%s\n' "$PASSBOLT_HOST"
  fi
}
