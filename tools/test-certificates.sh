#!/usr/bin/env bash
# =============================================================================
# Self-test: the customer's certificate authorities, set from the app
# (update.sh certificates).
#
#  • THE POD IS NOT TRUSTED. What it asks for ends in what the whole box trusts:
#    every refusal changes nothing, rolls nothing and never repeats the content.
#  • THE BOX'S OWN CA STAYS. OnlyOffice is served with it: losing it breaks the
#    saving of documents.
#  • A FAILED ROLL LEAVES NO TRACE, a killed one is rolled again.
#  • install.sh RE-RUN regenerates values.yaml and must keep the certificates.
#
# No cluster, no systemd: helm, k3s and logger are stubbed, the functions under
# test are EXTRACTED from update.sh and lib/suite.sh, never copied.
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ORIG_PATH="$PATH"
c_g="\033[32m"; c_r="\033[31m"; c_0="\033[0m"
pass=0; fail=0
ok() { printf "  ${c_g}PASS${c_0} %s\n" "$1"; pass=$((pass + 1)); }
ko() { printf "  ${c_r}FAIL${c_0} %s\n" "$1"; fail=$((fail + 1)); }
check()    { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected '$3', got '$2')"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else ko "$1 (missing: $3)"; fi; }

mkdir -p "$WORK/bin" "$WORK/pki"
printf '#!/usr/bin/env bash\nprintf "systemctl %%s\\n" "$*" >> "$WORK/systemctl.log"\n' > "$WORK/bin/systemctl"
printf '#!/usr/bin/env bash\nprintf "logger %%s\\n" "$*" >> "$WORK/logger.log"\n' > "$WORK/bin/logger"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/ip"
printf '#!/usr/bin/env bash\necho box\n' > "$WORK/bin/hostname"
cat > "$WORK/bin/helm" <<'H'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "$WORK/helm.log"
case "$1" in
  list) [[ ! -s "$WORK/chart.ver" ]] || printf '[{"name":"drive","revision":"7","chart":"drive-%s"}]\n' "$(cat "$WORK/chart.ver")" ;;
  upgrade)
    cp "$WORK/data/updates/certificates.json" "$WORK/state.at-upgrade"
    prev=""; for a in "$@"; do [[ "$prev" == "-f" ]] && cp "$a" "$WORK/values.at-upgrade"; prev="$a"; done
    exit "$(cat "$WORK/helm.rc" 2>/dev/null || echo 0)" ;;
esac
H
printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/bin/k3s"
chmod +x "$WORK/bin/"*

issue() { # issue NAME CA(TRUE|FALSE) NOT_BEFORE NOT_AFTER
  openssl req -newkey rsa:2048 -nodes -subj "/O=Acme/CN=$1" -keyout "$WORK/pki/$1.key" -out "$WORK/pki/$1.csr" 2>/dev/null
  printf 'basicConstraints=critical,CA:%s\n' "$2" > "$WORK/pki/$1.ext"
  mkdir -p "$WORK/pki/$1.d"; : > "$WORK/pki/$1.d/index.txt"
  printf '[ca]\ndefault_ca=d\n[d]\nnew_certs_dir=%s\ndatabase=%s/index.txt\nrand_serial=yes\ndefault_md=sha256\npolicy=p\n[p]\norganizationName=optional\ncommonName=supplied\n' \
    "$WORK/pki/$1.d" "$WORK/pki/$1.d" > "$WORK/pki/$1.cnf"
  openssl ca -batch -selfsign -notext -config "$WORK/pki/$1.cnf" -keyfile "$WORK/pki/$1.key" -in "$WORK/pki/$1.csr" \
    -extfile "$WORK/pki/$1.ext" -startdate "$3" -enddate "$4" -out "$WORK/pki/$1.pem" 2>/dev/null
}
issue box  TRUE  20200101000000Z 20490101000000Z
issue acme TRUE  20200101000000Z 20490101000000Z
issue labo TRUE  20200101000000Z 20490101000000Z
issue site FALSE 20200101000000Z 20490101000000Z
issue old  TRUE  20200101000000Z 20210101000000Z

{
  cat <<'H'
log()  { printf 'LOG %s\n' "$*"; }
info() { printf 'INFO %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
kc()   { k3s kubectl "$@"; }
NAMESPACE=suite366; RELEASE=drive; CHART_REF=oci://ghcr.io/scriptor-group/chart/drive
H
  printf 'DATA_DIR=%s\nSYSTEMD_DIR=%s\nNM_DISPATCHER_DIR=%s\nHOST_LAYER_STAMP=%s\n' \
    "$WORK/data" "$WORK/systemd" "$WORK/nm" "$WORK/data/none"
  sed -n '/^UPDATES_DIR=/p; /^APPLY_JSON=/p; /^POWER_JSON=/p; /^PRIVATE_DIR=/p; /^HOST_JSON=/p; /^BROWSER_EGRESS_JSON=/p; /^BROWSER_EGRESS_LOCK=/p; /^CERTIFICATES_[A-Z_]*=/p; /^CLIENT_CA_FILE=/p' "$REPO/update.sh"
  sed -n '/^now_utc() {/,/}$/p' "$REPO/update.sh"
  for f in json_esc ensure_updates_dir private_tmp published_ok publish_file trigger_ok write_power_json \
           host_lan_interfaces write_host_json read_current_state ver_gt require_cluster_tools \
           browser_egress_tool write_browser_egress_json browser_egress_release_chart browser_egress_roll \
           browser_egress_busy certificates_tool write_certificates_json do_certificates install_units; do
    sed -n "/^$f() {/,/^}/p" "$REPO/update.sh"
  done
  sed -n '/^write_custom_ca() {/,/^}/p' "$REPO/lib/suite.sh"
  # The self-test runs unprivileged: the test user plays the pod.
  printf 'chown() { :; }\nAPP_GID="$(id -u)"\n'
} > "$WORK/prelude.sh"
run() { # run CODE -> output ; RC = exit status
  local out rc
  # shellcheck disable=SC2097,SC2098
  out="$(PATH="$WORK/bin:$ORIG_PATH" WORK="$WORK" bash -c "set -euo pipefail; . '$WORK/prelude.sh'; $1" 2>&1)"
  rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
VALS="$WORK/data/values.yaml"
CLIENT="$WORK/data/client-ca.pem"
STATE="$WORK/data/updates/certificates.json"
TRIGGER="$WORK/data/updates/certificates-requested"
reset_box() {
  rm -rf "$WORK/data" "$WORK/systemd" "$WORK/nm" "$WORK"/*.log "$WORK"/*.at-upgrade "$WORK/helm.rc"
  mkdir -p "$WORK/data" "$WORK/systemd" "$WORK/nm"
  sed "s#@DATA_DIR@#$WORK/data#g" "$REPO/tools/testdata/values-plain.rendered.yaml" > "$VALS"
  echo 0.15.0 > "$WORK/chart.ver"
  run "TLS_MODE=local-ca; write_custom_ca '$VALS' '$WORK/pki/box.pem'; write_certificates_json" >/dev/null
}
st() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$STATE" "$1" 2>/dev/null; }
applied() { st 'd["apply"]["status"] + " " + d["apply"]["code"]'; }
trusted() { # trusted VALUES -> the names in customCA, in order
  python3 - "$1" <<'PY'
import re, subprocess, sys, yaml
pem = yaml.safe_load(open(sys.argv[1]))["customCA"].get("caCert", "")
for block in re.findall(r"-----BEGIN.*?END CERTIFICATE-----", pem, re.S):
    s = subprocess.run(["openssl", "x509", "-noout", "-subject", "-nameopt", "multiline"], input=block, text=True, capture_output=True).stdout
    print(re.search(r"commonName\s*= (.*)", s)[1], end=" ")
PY
}
upgrades() { grep -c '^helm upgrade' "$WORK/helm.log" 2>/dev/null || true; }
request() { # request FILE… -> output of the consume
  python3 - "$@" > "$TRIGGER" <<'PY'
import json, sys
print(json.dumps(dict(schema=1, requested_by="ops@acme.example", at="2026-12-30T10:00:00Z", certificates=[open(f).read() for f in sys.argv[1:]])))
PY
  run "do_certificates consume-trigger"
}

echo "== the state file: the app's cue =="
reset_box
check "published, idle, the box's own CA is not shown as the customer's" "$(st 'd["schema"], d["certificates"], d["apply"]["status"]')" "(1, [], 'idle')"
check "…readable by the pod" "$(stat -c %a "$STATE")" "644"
: > "$WORK/chart.ver"; run "write_certificates_json" >/dev/null
check "a cluster that does not answer changes nothing" "$(st 'd["schema"]')" "1"
echo 0.14.0 > "$WORK/chart.ver"; run "write_certificates_json" >/dev/null
if [[ ! -e "$STATE" ]]; then ok "withdrawn on a chart that forgets the agents' browser"; else ko "withdrawn on an old chart"; fi

echo "== add, then remove =="
reset_box; before="$(python3 -c 'import yaml,sys; d=yaml.safe_load(open(sys.argv[1])); d.pop("customCA"); print(d)' "$VALS")"
out="$(request "$WORK/pki/acme.pem" "$WORK/pki/labo.pem" "$WORK/pki/acme.pem")"; RC=$?
check "exits 0" "$RC" "0"
check "the box's CA first, then the customer's, no duplicate" "$(trusted "$VALS")" "box acme labo "
check "helm rolled with that list" "$(trusted "$WORK/values.at-upgrade")" "box acme labo "
check "the rest of values.yaml is untouched" "$(python3 -c 'import yaml,sys; d=yaml.safe_load(open(sys.argv[1])); d.pop("customCA"); print(d)' "$VALS")" "$before"
check "values.yaml stays private (0600)" "$(stat -c %a "$VALS")" "600"
check "the app saw it running" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["apply"]["status"])' "$WORK/state.at-upgrade")" "running"
check "success, two certificates, and who asked" "$(applied)$(st 'len(d["certificates"]), d["apply"]["requested_by"]')" "success (2, 'ops@acme.example')"
if [[ ! -e "$TRIGGER" ]]; then ok "the trigger is gone"; else ko "the trigger is gone"; fi
contains "show lists them" "$(run "do_certificates show")" "acme"
request "$WORK/pki/acme.pem" "$WORK/pki/labo.pem" >/dev/null
check "the same list again rolls nothing" "$(upgrades)" "1"
request "$WORK/pki/labo.pem" >/dev/null
check "one removed" "$(trusted "$VALS")" "box labo "
request >/dev/null
check "all removed, the box's CA is still there" "$(trusted "$VALS")$(st 'd["certificates"]')" "box []"

echo "== a box without a CA of its own (public certificates) =="
reset_box
sed "s#@DATA_DIR@#$WORK/data#g" "$REPO/tools/testdata/values-plain.rendered.yaml" > "$VALS"
request "$WORK/pki/acme.pem" >/dev/null
check "added" "$(trusted "$VALS")" "acme "
request >/dev/null
check "removed: customCA is off again" "$(python3 -c 'import yaml,sys; print(yaml.safe_load(open(sys.argv[1]))["customCA"])' "$VALS")" "{'enabled': False}"

echo "== refusals: nothing changes, nothing rolls =="
refused() { # refused NAME CODE FILE…
  local name="$1" code="$2" before; shift 2
  reset_box; before="$(sha256sum < "$VALS")"
  request "$@" >/dev/null
  check "$name" "$(applied) $(upgrades) $([[ "$(sha256sum < "$VALS")" == "$before" ]] && echo same)" "error $code 0 same"
}
: > "$WORK/helm.log"
cat "$WORK/pki/acme.pem" "$WORK/pki/acme.key" > "$WORK/pki/with-key.pem"
cat "$WORK/pki/acme.pem" "$WORK/pki/site.pem" > "$WORK/pki/bundle.pem"
echo bonjour > "$WORK/pki/text.pem"
refused "a private key" private_key "$WORK/pki/with-key.pem"
refused "the certificate of a site" not_ca "$WORK/pki/acme.pem" "$WORK/pki/site.pem"
refused "a site hidden behind an authority" unreadable "$WORK/pki/bundle.pem"
refused "an expired authority" expired "$WORK/pki/old.pem"
refused "not a certificate" unreadable "$WORK/pki/text.pem"
args=(); for _ in $(seq 21); do args+=("$WORK/pki/acme.pem"); done
refused "more than 20" too_many "${args[@]}"
reset_box; echo '{"schema":2}' > "$TRIGGER"; run "do_certificates consume-trigger" >/dev/null
check "an unknown schema" "$(applied)" "error invalid_request"
reset_box; ln -s /etc/hostname "$TRIGGER"; run "do_certificates consume-trigger" >/dev/null
check "a symlinked trigger is refused and removed" "$(applied) $([[ -L "$TRIGGER" ]] || echo gone)" "error invalid_request gone"
reset_box; printf '{"status": "running"}' > "$WORK/data/updates/apply.json"
request "$WORK/pki/acme.pem" >/dev/null
check "an update is running" "$(applied) $(upgrades)" "error busy 0"

reset_box; sed -i '0,/^    MII/s//    !!!/' "$VALS"; before="$(sha256sum < "$VALS")"
request "$WORK/pki/acme.pem" >/dev/null
check "the box's CA cannot be read: refused rather than dropped" "$(applied) $(upgrades) $([[ "$(sha256sum < "$VALS")" == "$before" ]] && echo same)" "error apply_failed 0 same"

echo "== an authority that expired since =="
reset_box
cp "$WORK/pki/old.pem" "$CLIENT"
cat "$WORK/pki/box.pem" "$CLIENT" > "$WORK/pki/both.pem"
run "TLS_MODE=local-ca; write_custom_ca '$VALS' '$WORK/pki/both.pem'" >/dev/null
request "$WORK/pki/old.pem" "$WORK/pki/acme.pem" >/dev/null
check "it does not block the others" "$(applied)$(trusted "$VALS")" "success box old acme "

echo "== a roll that fails, a roll that is killed =="
reset_box; request "$WORK/pki/acme.pem" >/dev/null; sum="$(cat "$VALS" "$CLIENT" | sha256sum)"
echo 1 > "$WORK/helm.rc"; request "$WORK/pki/labo.pem" >/dev/null
check "the previous list is back, and said so" "$(applied) $([[ "$(cat "$VALS" "$CLIENT" | sha256sum)" == "$sum" ]] && echo same) $(st 'len(d["certificates"])')" "error apply_failed same 1"
rm -f "$WORK/helm.rc" "$WORK/helm.log"; request "$WORK/pki/acme.pem" >/dev/null
check "after it, the list in values.yaml is rolled again" "$(applied) $(upgrades)" "success  1"
: > "$WORK/data/.private/certificates-pending"; rm -f "$WORK/helm.log"
request "$WORK/pki/acme.pem" >/dev/null
check "after a killed roll too" "$(upgrades) $([[ -e "$WORK/data/.private/certificates-pending" ]] || echo cleared)" "1 cleared"
check "nothing left in the private directory" "$(find "$WORK/data/.private" -type f ! -name '*.lock' | wc -l | tr -d ' ')" "0"

echo "== install.sh re-run =="
reset_box; request "$WORK/pki/acme.pem" >/dev/null
sed "s#@DATA_DIR@#$WORK/data#g" "$REPO/tools/testdata/values-plain.rendered.yaml" > "$VALS"
{ printf 'TLS_MODE=local-ca\nreinstall() {\n  local vals=%q ca_file=%q\n' "$VALS" "$WORK/pki/box.pem"
  sed -n '/^  local client_ca=/,/rm -f "\$ca_bundle"$/p' "$REPO/lib/suite.sh"
  printf '}\n'; } > "$WORK/reinstall.sh"
run ". '$WORK/reinstall.sh'; reinstall" >/dev/null
check "the regenerated values.yaml has both" "$(trusted "$VALS")" "box acme "
request >/dev/null
check "…and the customer's can still be removed" "$(trusted "$VALS")" "box "

echo "== install-units =="
reset_box; rm -f "$STATE"
out="$(run "install_units")"; RC=$?
check "exits 0" "$RC" "0"
contains "the .path watches the trigger" "$(cat "$WORK/systemd/suite366-certificates.path")" "PathExists=$WORK/data/updates/certificates-requested"
contains "the service consumes it" "$(cat "$WORK/systemd/suite366-certificates.service")" "ExecStart=$WORK/data/update.sh certificates consume-trigger"
contains "…and drops what a failed run left" "$(cat "$WORK/systemd/suite366-certificates.service")" "[ \"\$SERVICE_RESULT\" = success ] || rm -f $WORK/data/updates/certificates-requested"
contains "the .path is enabled" "$(cat "$WORK/systemctl.log")" "suite366-certificates.path"
check "certificates.json is published" "$(applied)" "idle "

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
