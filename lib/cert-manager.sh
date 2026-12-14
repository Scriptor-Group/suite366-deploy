# shellcheck shell=bash
# =============================================================================
# lib/cert-manager.sh — cert-manager + the self-signed local CA ClusterIssuer,
# and export of the CA cert for client-side trust.
# =============================================================================

# --- 3. TLS: local CA (cert-manager) or customer-provided certificates ------
install_cert_manager() {
  if [[ "$TLS_MODE" == "provided" ]]; then
    install_provided_certs
    return 0
  fi
  if [[ "$TLS_MODE" == "pushed" ]]; then
    install_bootstrap_certs
    return 0
  fi
  log "cert-manager + local CA"
  install_local_ca
}


# cert-manager + the self-signed CA ClusterIssuer + the exported CA cert.
# Split out of install_cert_manager() because `pushed` mode needs exactly this
# and nothing else from it: the LAN names are served with a local-CA
# certificate there too, while the four public Secrets are left to remote.sh.
install_local_ca() {
  if ! kc -n cert-manager get deploy cert-manager >/dev/null 2>&1; then
    helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
    helm repo update >/dev/null
    info "Deploying cert-manager $CERT_MANAGER_VERSION…"
    NAMESPACE=cert-manager run_progress "cert-manager" \
      helm upgrade --install cert-manager jetstack/cert-manager \
        --namespace cert-manager --create-namespace \
        --version "$CERT_MANAGER_VERSION" --set crds.enabled=true --wait \
      || die "cert-manager deployment failed."
  fi
  fetch "tls/local-ca-issuer.yaml" | kc apply -f -
  log "Waiting for CA ClusterIssuer"
  kc wait --for=condition=Ready clusterissuer/suite366-local-ca --timeout=120s || \
    warn "ClusterIssuer suite366-local-ca not ready yet."
  # Export the CA to distribute to client machines. The CA is a *public*
  # certificate by design, so it's safe to also publish a world-readable
  # copy under /usr/local/share/ — useful because $DATA_DIR is locked 0700
  # and the cert otherwise needs `sudo cat` to extract.
  if kc -n cert-manager get secret suite366-local-ca -o jsonpath='{.data.ca\.crt}' \
       | base64 -d > "$DATA_DIR/suite366-local-ca.crt" 2>/dev/null
  then
    chmod 0644 "$DATA_DIR/suite366-local-ca.crt"
    install -m 0644 "$DATA_DIR/suite366-local-ca.crt" /usr/local/share/suite366-local-ca.crt
  fi
}


# The LAN certificates in `proxy` mode.
#
# The Ingress annotation cannot do this job: it is per-Ingress, not per-host,
# so cert-manager would try to cover the PUBLIC names with the local CA too and
# write the result over the Secret remote.sh owns. Asking for the three
# Certificates explicitly keeps each name with the issuer that should sign it.
#
# TURN is deliberately absent. LiveKit's TURN server reads ONE cert_file for
# ONE domain (charts/drive livekit-configmap.yaml), so it cannot answer to two
# names; the public one wins because it is the one a restrictive network needs
# a relay for. LAN clients reach LiveKit media directly over UDP (hostNetwork),
# which is exactly what TURN exists to avoid — so nothing is lost on the LAN.
issue_local_certs() {
  [[ -n "${LOCAL_APP_HOST:-}" ]] || return 0
  log "TLS: local CA certificates for the LAN names"
  # Not CLUSTER_ISSUER: preflight empties that one in this very mode. An empty
  # issuerRef is rejected by the API server, which is how this was found.
  [[ -n "${LOCAL_CLUSTER_ISSUER:-}" ]] \
    || die "internal: LOCAL_CLUSTER_ISSUER is empty — the LAN certificates have no issuer."
  install_local_ca

  local svc host secret
  local -a svcs=(app office livekit) secrets=("$LOCAL_APP_TLS_SECRET" "$LOCAL_OFFICE_TLS_SECRET" "$LOCAL_LIVEKIT_TLS_SECRET")
  # The bundled Passbolt is on the LAN name in proxy mode (lib/passbolt.sh). An
  # explicit Certificate only when its Ingress carries no issuer annotation:
  # otherwise cert-manager already issues it, and two owners fight over one Secret.
  if [[ "${PASSBOLT_ENABLED:-false}" == "true" && -z "${PASSBOLT_CLUSTER_ISSUER:-}" ]]; then
    svcs+=(passbolt); secrets+=("$PASSBOLT_TLS_SECRET")
  fi
  for svc in "${svcs[@]}"; do
    case "$svc" in
      app)      host="$LOCAL_APP_HOST";      secret="$LOCAL_APP_TLS_SECRET" ;;
      office)   host="$LOCAL_OFFICE_HOST";   secret="$LOCAL_OFFICE_TLS_SECRET" ;;
      livekit)  host="$LOCAL_LIVEKIT_HOST";  secret="$LOCAL_LIVEKIT_TLS_SECRET" ;;
      passbolt) host="$PASSBOLT_HOST";       secret="$PASSBOLT_TLS_SECRET" ;;
    esac
    kc apply -f - >/dev/null <<EOF || die "could not request the certificate for $host."
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${secret}
  namespace: ${NAMESPACE}
spec:
  secretName: ${secret}
  dnsNames:
    - ${host}
  issuerRef:
    name: ${LOCAL_CLUSTER_ISSUER}
    kind: ClusterIssuer
EOF
    info "  certificate/$secret <- $host"
  done

  # Non-fatal: issuance from a local CA takes seconds, but a box whose LAN
  # certificate is one minute late is still a working box on the public name.
  local secret_wait
  for secret_wait in "${secrets[@]}"; do
    kc -n "$NAMESPACE" wait --for=condition=Ready "certificate/$secret_wait" --timeout=120s >/dev/null 2>&1 \
      || warn "certificate/$secret_wait not issued yet — the LAN name will show a TLS error until it is."
  done
  warn "LAN clients must trust the Suite 366 Local CA for $LOCAL_APP_HOST:"
  warn "  /usr/local/share/suite366-local-ca.crt (the public names need nothing)."
}


# TLS_MODE=provided — no cert-manager, no ClusterIssuer, no ACME. The four
# `kubernetes.io/tls` Secrets are created directly from the PEM files that
# preflight already validated (files readable, key matching the certificate,
# hostname present in the SAN), so the chart only has to reference them by
# name. Deploying cert-manager anyway would install CRDs and a controller that
# have nothing left to do on this box.
install_provided_certs() {
  log "TLS: customer-provided certificates (cert-manager not deployed)"
  # deploy_suite creates this namespace too, but it runs AFTER us and the
  # Secrets have to exist before the chart references them.
  kc create namespace "$NAMESPACE" --dry-run=client -o yaml | kc apply -f - >/dev/null

  local svc secret cert key
  local -a svcs=(APP OFFICE LIVEKIT TURN)
  # The bundled Passbolt's own name (lib/passbolt.sh), resolved by preflight.
  if [[ "${PASSBOLT_ENABLED:-false}" == "true" ]]; then svcs+=(PASSBOLT); fi
  for svc in "${svcs[@]}"; do
    case "$svc" in
      APP)      secret="$APP_TLS_SECRET";      cert="$APP_TLS_CERT_FILE";      key="$APP_TLS_KEY_FILE" ;;
      OFFICE)   secret="$OFFICE_TLS_SECRET";   cert="$OFFICE_TLS_CERT_FILE";   key="$OFFICE_TLS_KEY_FILE" ;;
      LIVEKIT)  secret="$LIVEKIT_TLS_SECRET";  cert="$LIVEKIT_TLS_CERT_FILE";  key="$LIVEKIT_TLS_KEY_FILE" ;;
      TURN)     secret="$TURN_TLS_SECRET";     cert="$TURN_TLS_CERT_FILE";     key="$TURN_TLS_KEY_FILE" ;;
      PASSBOLT) secret="$PASSBOLT_TLS_SECRET"; cert="$PASSBOLT_TLS_CERT_FILE"; key="$PASSBOLT_TLS_KEY_FILE" ;;
    esac
    # resolve_tls_pair() filled these in during preflight; an empty one here
    # means the install order changed and we would create a broken Secret.
    [[ -n "$cert" && -n "$key" ]] || die "internal: TLS pair for $svc unresolved (preflight did not run?)."
    kc -n "$NAMESPACE" create secret tls "$secret" \
      --cert="$cert" --key="$key" \
      --dry-run=client -o yaml | kc apply -f - >/dev/null \
      || die "could not create TLS secret $secret in $NAMESPACE."
    info "  secret/$secret <- $(basename "$cert")"
  done

  # Publish the issuing CA the same way the local-CA path publishes its own, so
  # the summary, uninstall and any operator looking for "the CA on this box"
  # find one file in one place regardless of TLS mode. It is a public
  # certificate: 0644 is intentional.
  if [[ -n "${TLS_CA_FILE:-}" && -f "$TLS_CA_FILE" ]]; then
    install -m 0644 "$TLS_CA_FILE" "$DATA_DIR/suite366-issuing-ca.crt"
    install -m 0644 "$TLS_CA_FILE" /usr/local/share/suite366-issuing-ca.crt
    info "  issuing CA copied to /usr/local/share/suite366-issuing-ca.crt"
  fi
}


# True when the Secret already carries a certificate that parses.
#
# The bootstrap exists ONLY to give the chart something to reference when there
# is nothing at all. Re-running install.sh on a box that is already published
# used to overwrite all four Secrets with the self-signed placeholder, taking
# every public name down until someone re-pulled from the proxy — and remote.sh
# does not notice, because it compares the certificate it fetched against its
# own cached copy rather than against what is in the cluster. Measured on the
# GB10: `curl` went to verify error 18 (self-signed in chain) on all four names
# and stayed there.
#
# So: anything already there wins. A certificate that is present and parseable
# came from an owner that knows more than this function does — remote.sh, the
# customer's PKI, or an earlier bootstrap that is still doing its job.
secret_holds_a_certificate() { # secret_holds_a_certificate NAME
  local pem
  pem="$(kc -n "$NAMESPACE" get secret "$1" -o jsonpath='{.data.tls\.crt}' 2>/dev/null)" || return 1
  [[ -n "$pem" ]] || return 1
  base64 -d <<<"$pem" 2>/dev/null | openssl x509 -noout >/dev/null 2>&1
}


# TLS_MODE=pushed — the real certificate is issued by the Scriptor proxy over
# DNS-01 and pulled by suite366-fleet's remote.sh, which owns the four Secrets
# from then on. That pull cannot happen during this install: the box is not on
# the tailnet yet.
#
# So the Secrets are bootstrapped with a self-signed certificate covering the
# same four names. Not decoration — without it the chart renders an Ingress
# referencing Secrets that do not exist, Traefik serves its own default
# certificate, and an appliance that is perfectly healthy on the LAN looks
# broken until the first pull succeeds.
#
# cert-manager is deliberately NOT deployed here either. Two owners for one
# Secret means one of them silently overwrites a working certificate, and the
# one that would win is the automated one.
install_bootstrap_certs() {
  log "TLS: bootstrap certificate (the real one is pulled from the proxy)"
  have openssl || die "openssl is required to generate the bootstrap certificate."
  kc create namespace "$NAMESPACE" --dry-run=client -o yaml | kc apply -f - >/dev/null

  local dir="$DATA_DIR/bootstrap-tls"
  mkdir -p "$dir"; chmod 0700 "$dir"
  if [[ ! -s "$dir/tls.crt" ]]; then
    # One certificate over all four names, 30 days: long enough that a proxy
    # outage at install time is not an emergency, short enough that a box still
    # serving it a month later is visibly wrong rather than quietly wrong.
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
      -keyout "$dir/tls.key" -out "$dir/tls.crt" \
      -subj "/CN=$APP_HOST" \
      -addext "subjectAltName=DNS:$APP_HOST,DNS:$OFFICE_HOST,DNS:$LIVEKIT_HOST,DNS:$TURN_HOST" \
      >/dev/null 2>&1 \
      || die "could not generate the bootstrap certificate."
    chmod 0600 "$dir/tls.key"; chmod 0644 "$dir/tls.crt"
  fi

  local s kept=0 wrote=0
  for s in "$APP_TLS_SECRET" "$OFFICE_TLS_SECRET" "$LIVEKIT_TLS_SECRET" "$TURN_TLS_SECRET"; do
    if secret_holds_a_certificate "$s"; then
      info "secret/$s already holds a certificate — left alone."
      kept=$((kept+1))
      continue
    fi
    kc -n "$NAMESPACE" create secret tls "$s" \
      --cert="$dir/tls.crt" --key="$dir/tls.key" \
      --dry-run=client -o yaml | kc apply -f - >/dev/null \
      || die "could not create secret/$s"
    info "secret/$s (bootstrap)"
    wrote=$((wrote+1))
  done
  if (( kept )); then
    info "$kept of 4 TLS secrets were already populated; $wrote bootstrapped."
  fi
  if (( wrote )); then
    warn "The bootstrap certificates are SELF-SIGNED and every browser will refuse them."
    warn "  They exist only so the chart has something to reference. Publish the"
    warn "  box to replace them:  sudo $DATA_DIR/remote.sh enable"
  fi

  # The LAN names are served from this box whether or not the proxy ever
  # answers, so their certificates are issued here and now.
  issue_local_certs
}
