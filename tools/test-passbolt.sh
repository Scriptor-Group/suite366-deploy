#!/usr/bin/env bash
# =============================================================================
# tools/test-passbolt.sh — the Passbolt every organisation gets by default
# (lib/passbolt.sh, update.sh `passbolt`).
#
# What a wrong answer here costs: a bundled Passbolt published on a name no
# client resolves (installs fine, works nowhere), two names of the box on one
# Ingress, a customer's SMTP password breaking values.yaml — or, on the update
# side, `update.sh passbolt link` treating a box with no bundled Passbolt as
# one.
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok() { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
ko() { printf '  \033[31mFAIL\033[0m %s%s\n' "$1" "${2:+ — $2}"; fail=$((fail+1)); }

# gather_passbolt in a clean shell, with the four names of an mdns box unless
# the caller overrides them. Prints the variables it settles on, one per line.
gather() { # gather 'VAR=val' ...
  env DOMAIN=suite366.local HOST_MODE=mdns TLS_MODE=local-ca \
      APP_HOST=drive.suite366.local OFFICE_HOST=office.suite366.local \
      LIVEKIT_HOST=livekit.suite366.local TURN_HOST=turn.suite366.local \
      CLUSTER_ISSUER=suite366-local-ca HOST_IP=10.0.0.1 DATA_DIR=/opt/suite366 \
      ADMIN_EMAIL=ops@acme.example PASSBOLT_MODE=bundled PASSBOLT_URL="" PASSBOLT_HOST="" \
      PASSBOLT_SMTP_HOST="" PASSBOLT_SMTP_PORT=587 PASSBOLT_SMTP_TLS=true \
      PASSBOLT_SMTP_USER="" PASSBOLT_SMTP_PASSWORD="" PASSBOLT_SMTP_FROM="" \
      "$@" bash -c '
    set -euo pipefail
    log()  { printf "==> %s\n" "$*"; }
    info() { printf "    %s\n" "$*"; }
    warn() { printf "!!  %s\n" "$*"; }
    die()  { printf "xx  %s\n" "$*" >&2; exit 1; }
    have() { command -v "$1" >/dev/null 2>&1; }
    ask()  { :; }   # non-interactive: the environment holds every answer
    DNS_TODO=()
    for f in resolve_tls_pair cert_sans cert_covers_host; do
      eval "$(sed -n "/^$f() {/,/^}/p" "$1/lib/preflight.sh")"
    done
    # shellcheck disable=SC1091
    source "$1/lib/passbolt.sh"
    gather_passbolt
    printf "RESULT %s=%s\n" MODE "$PASSBOLT_MODE" ENABLED "$PASSBOLT_ENABLED" \
      HOST "${PASSBOLT_HOST:-}" EXTERNAL "$PASSBOLT_EXTERNAL_URL" ISSUER "$PASSBOLT_CLUSTER_ISSUER" \
      NAMES "$(passbolt_names)"
  ' _ "$REPO" 2>&1
}
field() { sed -n "s/^RESULT $1=//p" <<<"$2"; }

echo "== bundled is the default, on its own name =="
out="$(gather)"
[[ "$(field ENABLED "$out")" == true && "$(field HOST "$out")" == passbolt.suite366.local ]] \
  && ok "mdns: passbolt.<DOMAIN>, deployed" || ko "mdns: passbolt.<DOMAIN>, deployed" "$out"
[[ "$(field ISSUER "$out")" == suite366-local-ca ]] \
  && ok "  its Ingress asks the local CA" || ko "  its Ingress asks the local CA" "$out"
[[ "$(field NAMES "$out")" == passbolt.suite366.local ]] \
  && ok "  published over mDNS and mapped in CoreDNS" || ko "  published over mDNS and mapped in CoreDNS" "$out"
out="$(gather PASSBOLT_HOST=Vault.Suite366.local)"
[[ "$(field HOST "$out")" == vault.suite366.local ]] \
  && ok "PASSBOLT_HOST pins the name (lowercased)" || ko "PASSBOLT_HOST pins the name (lowercased)" "$out"

echo "== a name nobody resolves, or one already taken, is refused =="
out="$(gather PASSBOLT_HOST=passbolt.acme.internal)"
grep -q "must end in .local" <<<"$out" \
  && ok "mdns + a routable name" || ko "mdns + a routable name" "$out"
out="$(gather HOST_MODE=dns DOMAIN=acme.internal APP_HOST=drive.acme.internal \
  OFFICE_HOST=office.acme.internal LIVEKIT_HOST=livekit.acme.internal TURN_HOST=turn.acme.internal \
  PASSBOLT_HOST=passbolt.suite366.local)"
grep -q "reserved for mDNS" <<<"$out" && ok "dns + .local" || ko "dns + .local" "$out"
out="$(gather HOST_MODE=dns DOMAIN=acme.internal APP_HOST=drive.acme.internal \
  OFFICE_HOST=office.acme.internal LIVEKIT_HOST=livekit.acme.internal TURN_HOST=turn.acme.internal)"
[[ "$(field HOST "$out")" == passbolt.acme.internal ]] && grep -q "passbolt.acme.internal does not resolve yet" <<<"$out" \
  && ok "dns: passbolt.<DOMAIN>, checked against DNS like the four" || ko "dns: passbolt.<DOMAIN>" "$out"
out="$(gather PASSBOLT_HOST=office.suite366.local)"
grep -q "already another name of this box" <<<"$out" \
  && ok "a name the box already serves" || ko "a name the box already serves" "$out"
out="$(gather PASSBOLT_MODE=sometimes)"
grep -q "PASSBOLT_MODE='sometimes' is invalid" <<<"$out" \
  && ok "an unknown mode" || ko "an unknown mode" "$out"

echo "== proxy mode: the LAN name, or nothing =="
P="HOST_MODE=proxy DOMAIN=box.diwy.ai APP_HOST=acme.box.diwy.ai OFFICE_HOST=acme-office.box.diwy.ai
   LIVEKIT_HOST=acme-livekit.box.diwy.ai TURN_HOST=acme-turn.box.diwy.ai CLUSTER_ISSUER= TLS_MODE=pushed"
# shellcheck disable=SC2086
out="$(gather $P LOCAL_DOMAIN=suite366.local LOCAL_APP_HOST=drive.suite366.local)"
[[ "$(field HOST "$out")" == passbolt.suite366.local && "$(field ENABLED "$out")" == true ]] \
  && ok "with LAN names: passbolt.<LOCAL_DOMAIN>" || ko "with LAN names: passbolt.<LOCAL_DOMAIN>" "$out"
[[ -z "$(field ISSUER "$out")" ]] \
  && ok "  no issuer annotation (an explicit local-CA Certificate instead)" \
  || ko "  no issuer annotation (an explicit local-CA Certificate instead)" "$out"
# shellcheck disable=SC2086
out="$(gather $P LOCAL_DOMAIN= LOCAL_APP_HOST=)"
[[ "$(field MODE "$out")" == off && "$(field ENABLED "$out")" == false && -z "$(field NAMES "$out")" ]] \
  && grep -q "not deployed" <<<"$out" \
  && ok "without LAN names: not deployed, and said so" || ko "without LAN names: not deployed, and said so" "$out"

echo "== the customer's own Passbolt, or none =="
out="$(gather PASSBOLT_MODE=External PASSBOLT_URL=https://passbolt.acme.fr/)"
[[ "$(field EXTERNAL "$out")" == https://passbolt.acme.fr && "$(field ENABLED "$out")" == false \
   && -z "$(field NAMES "$out")" ]] \
  && ok "external: its address, nothing deployed, no name published" || ko "external" "$out"
out="$(gather PASSBOLT_MODE=external)"
grep -q "needs PASSBOLT_URL" <<<"$out" && ok "external without an address" || ko "external without an address" "$out"
for bad in 'ftp://passbolt.acme.fr' 'https://u:p@passbolt.acme.fr' 'https://passbolt.acme.fr/?x=1' 'passbolt.acme.fr'; do
  out="$(gather PASSBOLT_MODE=external PASSBOLT_URL="$bad")"
  grep -q "is not an http(s) address" <<<"$out" && ok "refused: $bad" || ko "refused: $bad" "$out"
done
out="$(gather PASSBOLT_MODE=off)"
[[ "$(field ENABLED "$out")" == false && -z "$(field EXTERNAL "$out")" ]] \
  && ok "off: neither" || ko "off: neither" "$out"

echo "== TLS_MODE=provided: one more pair, checked like the others =="
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=t" \
  -addext "subjectAltName=DNS:*.suite366.local" -keyout "$WORK/w.key" -out "$WORK/w.crt" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=t" \
  -addext "subjectAltName=DNS:drive.suite366.local" -keyout "$WORK/d.key" -out "$WORK/d.crt" >/dev/null 2>&1
out="$(gather TLS_MODE=provided CLUSTER_ISSUER= TLS_CERT_FILE="$WORK/w.crt" TLS_KEY_FILE="$WORK/w.key")"
[[ "$(field ENABLED "$out")" == true && -z "$(field ISSUER "$out")" ]] \
  && ok "a wildcard covers it" || ko "a wildcard covers it" "$out"
out="$(gather TLS_MODE=provided CLUSTER_ISSUER= TLS_CERT_FILE="$WORK/d.crt" TLS_KEY_FILE="$WORK/d.key")"
grep -q "does not cover 'passbolt.suite366.local'" <<<"$out" \
  && ok "a certificate without its name is refused before anything is deployed" \
  || ko "a certificate without its name is refused before anything is deployed" "$out"

echo "== SMTP values land in values.yaml intact =="
out="$(gather PASSBOLT_SMTP_HOST='smtp acme')"
grep -q "is not a host name" <<<"$out" && ok "a host with a space" || ko "a host with a space" "$out"
out="$(gather PASSBOLT_SMTP_HOST=smtp.acme.fr PASSBOLT_SMTP_PASSWORD=$'a\nb')"
grep -q "control character" <<<"$out" && ok "a password with a newline" || ko "a password with a newline" "$out"
pw='p"a\ss&w|rd'
rendered="$(
  # shellcheck disable=SC1091
  source "$REPO/lib/passbolt.sh"
  PASSBOLT_ENABLED=true PASSBOLT_HOST=passbolt.suite366.local PASSBOLT_TLS_SECRET=t
  PASSBOLT_CLUSTER_ISSUER=x PASSBOLT_SMTP_HOST=smtp.acme.fr PASSBOLT_SMTP_PORT=465
  PASSBOLT_SMTP_TLS=false PASSBOLT_SMTP_USER=u PASSBOLT_SMTP_PASSWORD="$pw" PASSBOLT_SMTP_FROM=""
  args=()
  while IFS= read -r e; do args+=(-e "$e"); done <<<"$(passbolt_values_sed)"
  sed -n '/^passbolt:/,$p' "$REPO/values.yaml" | sed "${args[@]}"
)"
got="$(python3 -c 'import sys,yaml; print(yaml.safe_load(sys.stdin)["passbolt"]["email"]["password"])' <<<"$rendered" 2>&1)"
[[ "$got" == "$pw" ]] && ok "quotes, backslashes, & and | survive YAML and sed" \
  || ko "quotes, backslashes, & and | survive YAML and sed" "$got"
python3 -c 'import sys,yaml; p=yaml.safe_load(sys.stdin)["passbolt"]; assert p["enabled"] is True and p["email"]["port"]==465 and p["email"]["tls"] is False' <<<"$rendered" 2>/dev/null \
  && ok "  enabled, port and tls stay typed" || ko "  enabled, port and tls stay typed" "$rendered"

echo "== update.sh passbolt: which Passbolt values.yaml describes =="
eval "$(sed -n '/^passbolt_mode_of() {/,/^}/p' "$REPO/update.sh")"
printf 'passbolt:\n  enabled: true\n  externalUrl: ""\nnext:\n  enabled: false\n' > "$WORK/v1.yaml"
printf 'passbolt:\n  enabled: false\n  externalUrl: "https://p.acme.fr"\n' > "$WORK/v2.yaml"
printf 'passbolt:\n  enabled: false\n  externalUrl: ""\nother:\n  externalUrl: "https://x"\n' > "$WORK/v3.yaml"
printf 'browser:\n  enabled: true\n' > "$WORK/v4.yaml"
[[ "$(passbolt_mode_of "$WORK/v1.yaml")" == bundled ]] && ok "bundled" || ko "bundled" "$(passbolt_mode_of "$WORK/v1.yaml")"
[[ "$(passbolt_mode_of "$WORK/v2.yaml")" == "external https://p.acme.fr" ]] && ok "external" || ko "external"
[[ "$(passbolt_mode_of "$WORK/v3.yaml")" == off ]] && ok "off (another block's keys are not read)" \
  || ko "off (another block's keys are not read)" "$(passbolt_mode_of "$WORK/v3.yaml")"
[[ "$(passbolt_mode_of "$WORK/v4.yaml")" == off ]] && ok "a box installed before Passbolt: off" \
  || ko "a box installed before Passbolt: off"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
