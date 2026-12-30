#!/usr/bin/env bash
# =============================================================================
# Self-test: intranet sites for the agents' browser, set from the app
# (update.sh browser-egress).
#
# What is guarded, and why:
#
#  • THE POD IS NOT TRUSTED. The request is a file the pod writes; root reads
#    it, rewrites values.yaml and opens a NetworkPolicy towards the customer's
#    LAN. Every refusal below is a way a compromised app could otherwise point
#    the agents' browser at something it must never reach: a public address, a
#    network wider than /8, the cluster's own ranges, the node, the box's own
#    LAN address or its docker bridge — or get root to read a file through a
#    symlinked trigger. A refusal changes NOTHING on the box, rolls nothing,
#    and never repeats the offending value in the world-readable state file.
#  • THE BOX STAYS OUT. Opening the LAN the box sits on must not open the box:
#    its addresses inside an open network go to denyCidrs, and follow the box
#    when its address changes (`refresh`), with a roll only when they moved.
#  • NO REGISTRY. The roll uses the chart of the deployed release, rebuilt
#    from Helm's release record: the box this exists for has no Internet.
#  • A FAILED ROLL LEAVES NO TRACE. values.yaml comes back as it was.
#  • THE CUE. browser-egress.json is published only on a box that can honour
#    a request, and withdrawn otherwise — the app shows the page on its presence.
#
# No cluster, no systemd: helm, k3s, ip, systemctl and logger are stubbed, the
# functions under test are EXTRACTED from update.sh, never copied.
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
absent()   { if grep -qF -- "$3" <<<"$2"; then ko "$1 (present: $3)"; else ok "$1"; fi; }

# --- stubs -------------------------------------------------------------------
mkdir -p "$WORK/bin"
printf '#!/usr/bin/env bash\nprintf "systemctl %%s\\n" "$*" >> "$WORK/systemctl.log"\nexit 0\n' > "$WORK/bin/systemctl"
printf '#!/usr/bin/env bash\nprintf "logger %%s\\n" "$*" >> "$WORK/logger.log"\nexit 0\n' > "$WORK/bin/logger"
printf '#!/usr/bin/env bash\ncase "$*" in "-j addr show") cat "$WORK/ip.json" ;; esac\nexit 0\n' > "$WORK/bin/ip"
printf '#!/usr/bin/env bash\necho box\n' > "$WORK/bin/hostname"
# helm: `list` answers with the deployed chart; `upgrade` records its arguments,
# what the chart argument was (a directory rebuilt from the release record, or
# the registry reference) and the values.yaml it was given, then exits helm.rc.
cat > "$WORK/bin/helm" <<'H'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "$WORK/helm.log"
case "$1" in
  list) printf '[{"name":"drive","namespace":"suite366","revision":"7","chart":"drive-%s"}]\n' "$(cat "$WORK/chart.ver")" ;;
  upgrade)
    if [[ -d "$3" ]]; then
      printf 'chart-dir %s\n' "$(cd "$3" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" >> "$WORK/helm.log"
      cp "$3/Chart.yaml" "$WORK/chart-yaml.at-upgrade"
    fi
    prev=""; for a in "$@"; do [[ "$prev" == "-f" ]] && cp "$a" "$WORK/values.at-upgrade"; prev="$a"; done
    exit "$(cat "$WORK/helm.rc" 2>/dev/null || echo 0)" ;;
esac
exit 0
H
# k3s kubectl: the release Secret (when the fixture is there) and the app image.
cat > "$WORK/bin/k3s" <<'H'
#!/usr/bin/env bash
case "$*" in
  *"get secret sh.helm.release.v1.drive.v7"*) [[ -f "$WORK/release.b64" ]] && cat "$WORK/release.b64" || exit 1 ;;
  *"get deploy"*) echo "ghcr.io/scriptor-group/suite-366:1.34.0" ;;
esac
exit 0
H
chmod +x "$WORK/bin/"*

# The box's interfaces: the LAN (192.168.50.17), the stable internal IP, the
# docker bridge the vLLM containers live on, the CNI, a tailnet address.
ip_json() { # ip_json LAN_ADDRESS
  cat > "$WORK/ip.json" <<J
[{"ifname":"lo","addr_info":[{"family":"inet","local":"127.0.0.1","prefixlen":8}]},
 {"ifname":"enp1s0","addr_info":[{"family":"inet","local":"$1","prefixlen":24},{"family":"inet6","local":"fe80::1","prefixlen":64}]},
 {"ifname":"suite0","addr_info":[{"family":"inet","local":"10.9.9.1","prefixlen":32}]},
 {"ifname":"docker0","addr_info":[{"family":"inet","local":"172.17.0.1","prefixlen":16}]},
 {"ifname":"cni0","addr_info":[{"family":"inet","local":"10.42.0.1","prefixlen":24}]},
 {"ifname":"tailscale0","addr_info":[{"family":"inet","local":"100.64.0.16","prefixlen":32}]}]
J
}
# Helm's release record for revision 7, the way the Secret carries it.
python3 - "$WORK/release.b64.fixture" <<'PY'
import base64, gzip, json, sys
b = lambda s: base64.b64encode(s.encode()).decode()
rel = {"name": "drive", "chart": {
    "metadata": {"name": "drive", "version": "0.12.0", "apiVersion": "v2", "appVersion": "1.5.0"},
    "templates": [{"name": "templates/_helpers.tpl", "data": b("{{/* h */}}")},
                  {"name": "templates/drive-configmap.yaml", "data": b("kind: ConfigMap")}],
    "values": {"browser": {"enabled": False}},
    "schema": None,
    "files": [{"name": "README.md", "data": b("# drive")}]}}
open(sys.argv[1], "w").write(base64.b64encode(base64.b64encode(gzip.compress(json.dumps(rel).encode()))).decode())
PY

# --- harness -----------------------------------------------------------------
{
  cat <<'H'
c_g=""; c_b=""; c_y=""; c_r=""; c_0=""
log()  { printf 'LOG %s\n' "$*"; }
info() { printf 'INFO %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
kc()   { k3s kubectl "$@"; }
NAMESPACE=suite366; RELEASE=drive; CHART_REF=oci://ghcr.io/scriptor-group/chart/drive
H
  printf 'DATA_DIR=%s\nSYSTEMD_DIR=%s\nNM_DISPATCHER_DIR=%s\nK3S_CONFIG=%s\nHOST_LAYER_STAMP=%s\n' \
    "$WORK/data" "$WORK/systemd" "$WORK/nm" "$WORK/k3s-config.yaml" "$WORK/data/llm/.host-layer.sha256"
  # The paths and the helpers, as update.sh defines them.
  sed -n '/^UPDATES_DIR=/p; /^STATE_JSON=/p; /^APPLY_JSON=/p; /^POWER_JSON=/p; /^PRIVATE_DIR=/p; /^POWER_PENDING=/p; /^POWER_PENDING_LEGACY=/p; /^HOST_JSON=/p; /^BROWSER_EGRESS_JSON=/p; /^CERTIFICATES_JSON=/p; /^CLIENT_CA_FILE=/p; /^CERTIFICATES_MIN_CHART=/p; /^BROWSER_EGRESS_MIN_CHART=/p; /^BROWSER_EGRESS_LOCK=/p; /^BROWSER_EGRESS_BUSY_RC=/p; /^APP_GID=/p' "$REPO/update.sh"
  sed -n '/^now_utc() {/,/}$/p' "$REPO/update.sh"
  for f in json_esc ensure_updates_dir private_tmp published_ok publish_file trigger_ok write_power_json \
           host_lan_interfaces write_host_json read_current_state ver_gt require_cluster_tools \
           browser_egress_tool write_browser_egress_json browser_egress_release_chart browser_egress_roll \
           browser_egress_busy do_browser_egress certificates_tool write_certificates_json install_units; do
    sed -n "/^$f() {/,/^}/p" "$REPO/update.sh"
  done
  # chown to a gid this user may not have: the self-test runs unprivileged —
  # and the test user plays the pod (the uid a trigger must be owned by).
  cat <<'H'
chown() { :; }
APP_GID="$(id -u)"
H
} > "$WORK/prelude.sh"

run() { # run CODE -> output ; RC = exit status
  local out rc
  # shellcheck disable=SC2097,SC2098
  out="$(PATH="$WORK/bin:$ORIG_PATH" WORK="$WORK" \
           bash -c "set -euo pipefail; . '$WORK/prelude.sh'; $1" 2>&1)"
  rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
VALS="$WORK/data/values.yaml"
STATE="$WORK/data/updates/browser-egress.json"
TRIGGER="$WORK/data/updates/browser-egress-requested"
# A box installed from today's template, on the current chart, release record readable.
reset_box() {
  rm -rf "$WORK/data" "$WORK/systemd" "$WORK/nm" "$WORK"/*.log "$WORK"/*.at-upgrade "$WORK/helm.rc"
  mkdir -p "$WORK/data/llm" "$WORK/systemd"
  sed "s#@DATA_DIR@#$WORK/data#g" "$REPO/tools/testdata/values-plain.rendered.yaml" > "$VALS"
  chmod 0600 "$VALS"
  printf 'node-ip: 10.9.9.1\nflannel-iface: suite0\n' > "$WORK/k3s-config.yaml"
  echo 0.12.0 > "$WORK/chart.ver"
  cp "$WORK/release.b64.fixture" "$WORK/release.b64"
  ip_json 192.168.50.17
  run "write_browser_egress_json" >/dev/null
}
st() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$STATE" "$1" 2>/dev/null; }
val() { python3 -c "import yaml,sys; e=yaml.safe_load(open(sys.argv[1]))['browser']['egress']; print(eval(sys.argv[2]))" "$VALS" "$1" 2>/dev/null; }
helm_upgrades() { local n=0; [[ -f "$WORK/helm.log" ]] && n="$(grep -c '^helm upgrade' "$WORK/helm.log")"; printf '%s\n' "${n:-0}"; }
request() { # request JSON_ENTRIES [WHO] -> output of the consume
  printf '{"schema":1,"requested_by":"%s","at":"2026-11-30T10:00:00Z","entries":%s}' "${2:-ops@acme.example}" "$1" > "$TRIGGER"
  run "do_browser_egress consume-trigger"
}
# refused NAME ENTRIES CODE RANK [SECRET]: a request that must change nothing.
refused() {
  local name="$1" before out
  reset_box
  before="$(sha256sum < "$VALS")"
  out="$(request "$2")"; RC=$?
  if [[ "$RC" == 0 && "$(st 'd["apply"]["status"]')" == error && "$(st 'd["apply"]["code"]')" == "$3" \
        && "$(st 'd["apply"]["entry"]')" == "$4" && "$(sha256sum < "$VALS")" == "$before" \
        && "$(helm_upgrades)" == 0 && ! -e "$TRIGGER" ]]; then
    ok "$name -> $3 (entry $4), values.yaml untouched, nothing rolled"
  else
    ko "$name -> expected $3/$4, got $(st 'd["apply"]["code"]')/$(st 'd["apply"]["entry"]') rc=$RC upgrades=$(helm_upgrades): $out"
  fi
  if [[ -n "${5:-}" ]]; then absent "…and the state file does not repeat the value" "$(cat "$STATE")" "$5"; fi
}

echo "== the state file: the app's cue =="
reset_box
check "published on a box with the browser on and browser.egress converged" "$(st 'd["schema"]')" "1"
check "…idle, no request on record" "$(st 'd["apply"]["status"]')" "idle"
check "…no entry" "$(st 'd["entries"]')" "[]"
check "…readable by the pod (0644)" "$(stat -c %a "$STATE")" "644"
check "the box's own addresses: its LAN address and its docker bridge, nothing else" "$(st 'd["box_addresses"]')" "['172.17.0.0/16', '192.168.50.17/32']"
check "the reserved ranges: pods, Services, the node" "$(st 'd["reserved_cidrs"]')" "['10.9.9.1/32', '10.42.0.0/16', '10.43.0.0/16']"
sed -i 's/^  enabled: true$/  enabled: false/' "$VALS"   # only the browser block has it at two spaces…
python3 - "$VALS" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
head, tail = s.split("\nbrowser:\n", 1)
open(sys.argv[1], "w").write(head.replace("  enabled: false", "  enabled: true") + "\nbrowser:\n" + tail)
PY
run "write_browser_egress_json" >/dev/null
if [[ ! -e "$STATE" ]]; then ok "withdrawn when the admin turned the browser off"; else ko "withdrawn when the admin turned the browser off"; fi
reset_box
sed -i '/^  # Egress proxy, the runners/,$d' "$VALS"
rm -f "$STATE"; run "write_browser_egress_json" >/dev/null
if [[ ! -e "$STATE" ]]; then ok "not published while values.yaml has no browser.egress block (box not converged)"; else ko "not published while values.yaml has no browser.egress block"; fi

echo "== a valid request =="
reset_box
before_rest="$(grep -v -e '^    allowHosts:' -e '^    intranetCidrs:' -e '^    denyCidrs:' "$VALS" | sha256sum)"
out="$(request '[{"host":"Intranet.Test","cidrs":["192.168.50.7/24"]},{"host":"*.corp.test","cidrs":["10.21.0.0/16","10.20.0.0/16"]},{"cidrs":["192.168.60.0/24","192.168.61.0/24"]},{"host":"portal.lab.local","cidrs":["172.20.1.10/32"]}]')"; RC=$?
check "exits 0" "$RC" "0"
check "the trigger is consumed" "$([[ -e "$TRIGGER" ]] && echo there || echo gone)" "gone"
check "allowHosts: pinned entries, host lowercased, networks normalised, one bare network each" "$(val 'e["allowHosts"]')" \
  "intranet.test=192.168.50.0/24,*.corp.test=10.20.0.0/16|10.21.0.0/16,portal.lab.local=172.20.1.10/32,192.168.60.0/24,192.168.61.0/24"
check "intranetCidrs: what the NetworkPolicy opens, each network once" "$(val 'e["intranetCidrs"]')" "['10.20.0.0/16', '10.21.0.0/16', '172.20.1.10/32', '192.168.50.0/24', '192.168.60.0/24', '192.168.61.0/24']"
check "denyCidrs: the box's own address inside the open LAN (not its docker bridge: nothing opens it)" "$(val 'e["denyCidrs"]')" "192.168.50.17/32"
check "neverCidrs is not touched" "$(val 'e["neverCidrs"]')" "10.42.0.0/16,10.43.0.0/16,10.9.9.1/32"
check "nothing else in values.yaml moved" "$(grep -v -e '^    allowHosts:' -e '^    intranetCidrs:' -e '^    denyCidrs:' "$VALS" | sha256sum)" "$before_rest"
check "values.yaml keeps its 0600" "$(stat -c %a "$VALS")" "600"
check "one helm roll" "$(helm_upgrades)" "1"
contains "…atomic: a proxy that does not start is rolled back" "$(cat "$WORK/helm.log")" "--atomic --wait"
contains "…from the DEPLOYED chart, rebuilt from the release record (no registry)" "$(cat "$WORK/helm.log")" "chart-dir ./Chart.yaml ./README.md ./templates/_helpers.tpl ./templates/drive-configmap.yaml ./values.yaml"
contains "…whose Chart.yaml is the release's" "$(cat "$WORK/chart-yaml.at-upgrade")" '"version": "0.12.0"'
absent "…never the registry" "$(grep '^helm upgrade' "$WORK/helm.log")" "oci://"
check "…with the values.yaml already rewritten" "$(grep -c 'allowHosts: "intranet.test=' "$WORK/values.at-upgrade")" "1"
check "nothing rebuilt is left behind" "$(find "$WORK/data/.private" -mindepth 1 ! -name '*.lock' | wc -l)" "0"
check "state: success" "$(st 'd["apply"]["status"]')" "success"
check "…who asked" "$(st 'd["apply"]["requested_by"]')" "ops@acme.example"
check "…the entries in place, in the request's shape" "$(st 'd["entries"][1]')" "{'host': '*.corp.test', 'cidrs': ['10.20.0.0/16', '10.21.0.0/16']}"
check "…a bare network has no host" "$(st 'd["entries"][3]')" "{'cidrs': ['192.168.60.0/24']}"
contains "the journal names who asked" "$(cat "$WORK/logger.log")" "browser-egress: applying 5 entries (by: ops@acme.example)"

echo "== the same request again =="
: > "$WORK/helm.log"
out="$(request '[{"host":"intranet.test","cidrs":["192.168.50.0/24"]},{"host":"*.corp.test","cidrs":["10.20.0.0/16","10.21.0.0/16"]},{"host":"portal.lab.local","cidrs":["172.20.1.10/32"]},{"cidrs":["192.168.60.0/24"]},{"cidrs":["192.168.61.0/24"]}]')"
check "nothing rolled" "$(helm_upgrades)" "0"
check "state: success all the same" "$(st 'd["apply"]["status"]')" "success"
contains "…and says so" "$(st 'd["apply"]["message"]')" "already in place"

echo "== closing everything =="
: > "$WORK/helm.log"
out="$(request '[]')"
check "allowHosts empty" "$(val 'repr(e["allowHosts"])')" "''"
check "intranetCidrs empty" "$(val 'e["intranetCidrs"]')" "[]"
check "denyCidrs empty (nothing open, nothing to deny)" "$(val 'repr(e["denyCidrs"])')" "''"
check "one roll" "$(helm_upgrades)" "1"
check "state: no entry" "$(st 'd["entries"]')" "[]"

echo "== refusals: nothing changes, nothing rolls =="
refused "not JSON"                       'oops'                                                   invalid_request 0
refused "an entry that is not an object" '["192.168.1.0/24"]'                                     invalid_request 1
refused "an unknown key in an entry"     '[{"host":"a.test","cidrs":["192.168.1.0/24"],"ports":[22]}]' invalid_request 1
refused "an IP literal as a host"        '[{"host":"10.20.0.5","cidrs":["10.20.0.0/24"]}]'        invalid_host 1 "10.20.0.5"
refused "a host with a path"             '[{"host":"ok.test","cidrs":["192.168.1.0/24"]},{"host":"evil.test/x","cidrs":["192.168.1.0/24"]}]' invalid_host 2 "evil.test"
refused "a name the proxy would read as an address" '[{"host":"intranet.123","cidrs":["192.168.1.0/24"]}]' invalid_host 1
refused "…in hexadecimal too"            '[{"host":"box.0x1f","cidrs":["192.168.1.0/24"]}]'       invalid_host 1
refused "localhost"                      '[{"host":"localhost","cidrs":["192.168.1.0/24"]}]'      invalid_host 1
refused "a wildcard in the middle"       '[{"host":"a.*.test","cidrs":["192.168.1.0/24"]}]'       invalid_host 1
refused "no network"                     '[{"host":"a.test","cidrs":[]}]'                         invalid_cidr 1
refused "an address without a prefix"    '[{"cidrs":["192.168.1.0"]}]'                            invalid_cidr 1
refused "IPv6"                           '[{"cidrs":["fd00:1234::/48"]}]'                         invalid_cidr 1 "fd00:1234"
refused "nine networks on one entry"     '[{"host":"a.test","cidrs":["192.168.1.0/24","192.168.2.0/24","192.168.3.0/24","192.168.4.0/24","192.168.5.0/24","192.168.6.0/24","192.168.7.0/24","192.168.8.0/24","192.168.9.0/24"]}]' invalid_cidr 1
refused "a public network"               '[{"host":"a.test","cidrs":["8.8.8.0/24"]}]'             cidr_not_private 1 "8.8.8.0"
refused "the tailnet range (not RFC 1918)" '[{"cidrs":["100.64.0.0/10"]}]'                        cidr_not_private 1
refused "the metadata address"           '[{"cidrs":["169.254.169.254/32"]}]'                     cidr_not_private 1
refused "everything"                     '[{"cidrs":["0.0.0.0/0"]}]'                              cidr_too_wide 1
refused "all of 10/8 (it holds the pods)" '[{"cidrs":["10.0.0.0/8"]}]'                            cidr_reserved 1
refused "the pod range"                  '[{"cidrs":["192.168.1.0/24"]},{"cidrs":["10.42.5.0/24"]}]' cidr_reserved 2 "10.42.5.0"
refused "the Service range"              '[{"host":"kubernetes.test","cidrs":["10.43.0.1/32"]}]'  cidr_reserved 1
refused "the node itself"                '[{"cidrs":["10.9.9.1/32"]}]'                            cidr_reserved 1
refused "the box's own LAN address"      '[{"host":"me.test","cidrs":["192.168.50.17/32"]}]'      cidr_reserved 1
refused "the box's docker bridge"        '[{"cidrs":["172.17.5.0/24"]}]'                          cidr_reserved 1
many="$(python3 -c 'import json; print(json.dumps([{"cidrs": ["192.168.%d.0/24" % i]} for i in range(33)]))')"
refused "33 entries"                     "$many"                                                  too_many_entries 0
reset_box; before="$(sha256sum < "$VALS")"
printf '{"schema":2,"entries":[]}' > "$TRIGGER"; run "do_browser_egress consume-trigger" >/dev/null
check "an unknown schema -> invalid_request" "$(st 'd["apply"]["code"]')" "invalid_request"
check "…values.yaml untouched" "$(sha256sum < "$VALS")" "$before"

echo "== a trigger that is not what the app writes =="
reset_box
printf 'root-only\n' > "$WORK/secret"; ln -s "$WORK/secret" "$TRIGGER"
out="$(run "do_browser_egress consume-trigger")"; RC=$?
check "a symlinked trigger: exits 0" "$RC" "0"
check "…removed, not followed" "$([[ -e "$TRIGGER" || -L "$TRIGGER" ]] && echo there || echo gone)" "gone"
check "…its target is intact" "$(cat "$WORK/secret")" "root-only"
check "…reported as an invalid request" "$(st 'd["apply"]["code"]')" "invalid_request"
absent "…and nothing of the target reaches the state file" "$(cat "$STATE")" "root-only"
check "…nothing rolled" "$(helm_upgrades)" "0"
reset_box
head -c 70000 /dev/zero | tr '\0' ' ' > "$TRIGGER"
run "do_browser_egress consume-trigger" >/dev/null
check "an oversized trigger -> invalid_request" "$(st 'd["apply"]["code"]')" "invalid_request"
check "…removed" "$([[ -e "$TRIGGER" ]] && echo there || echo gone)" "gone"
reset_box
out="$(run "do_browser_egress consume-trigger")"; RC=$?
check "no trigger at all: exits 0, nothing done" "$RC/$(helm_upgrades)/$(st 'd["apply"]["status"]')" "0/0/idle"

echo "== a box that cannot serve the request =="
reset_box; echo 0.11.0 > "$WORK/chart.ver"; before="$(sha256sum < "$VALS")"
request '[{"cidrs":["192.168.60.0/24"]}]' >/dev/null
check "chart older than 0.12.0 -> chart_too_old" "$(st 'd["apply"]["code"]')" "chart_too_old"
check "…values.yaml untouched, nothing rolled" "$(sha256sum < "$VALS")/$(helm_upgrades)" "$before/0"
reset_box; mkdir -p "$WORK/data/updates"; before="$(sha256sum < "$VALS")"
printf '{\n  "status": "running",\n  "message": "applying"\n}\n' > "$WORK/data/updates/apply.json"
request '[{"cidrs":["192.168.60.0/24"]}]' >/dev/null
check "an update is being applied -> busy" "$(st 'd["apply"]["code"]')" "busy"
check "…the request is dropped, not queued" "$([[ -e "$TRIGGER" ]] && echo there || echo gone)" "gone"
check "…values.yaml untouched, nothing rolled" "$(sha256sum < "$VALS")/$(helm_upgrades)" "$before/0"
reset_box; mkdir -p "$WORK/data/llm-state"
printf '{\n  "switch": {"status": "running", "target": "rallm"},\n}\n' > "$WORK/data/llm-state/state.json"
request '[{"cidrs":["192.168.60.0/24"]}]' >/dev/null
check "a model switch is running -> busy" "$(st 'd["apply"]["code"]')" "busy"

echo "== the roll fails =="
reset_box; before="$(sha256sum < "$VALS")"; echo 1 > "$WORK/helm.rc"
out="$(request '[{"host":"intranet.test","cidrs":["192.168.50.0/24"]}]')"; RC=$?
check "exits 0 (the app is told through the state file)" "$RC" "0"
check "state: apply_failed" "$(st 'd["apply"]["code"]')" "apply_failed"
check "the roll WAS given the new values.yaml" "$(grep -c 'allowHosts: "intranet.test=' "$WORK/values.at-upgrade")" "1"
check "…and values.yaml is back as it was" "$(sha256sum < "$VALS")" "$before"
check "…still 0600" "$(stat -c %a "$VALS")" "600"
check "the state lists what is really in place: nothing" "$(st 'd["entries"]')" "[]"
check "nothing is left in the private directory" "$(find "$WORK/data/.private" -mindepth 1 ! -name '*.lock' | wc -l)" "0"

echo "== no release record: the registry is the fallback =="
reset_box; rm -f "$WORK/release.b64"
request '[{"cidrs":["192.168.60.0/24"]}]' >/dev/null
contains "helm upgrade from the chart reference, at the deployed version" "$(cat "$WORK/helm.log")" "helm upgrade drive oci://ghcr.io/scriptor-group/chart/drive --version 0.12.0"
check "state: success" "$(st 'd["apply"]["status"]')" "success"
reset_box
python3 - "$WORK/release.b64" <<'PY'
import base64, gzip, json, sys
rel = {"chart": {"metadata": {"name": "drive", "version": "0.12.0"},
                 "templates": [{"name": "../../escape.yaml", "data": base64.b64encode(b"x").decode()}], "values": {}}}
open(sys.argv[1], "w").write(base64.b64encode(base64.b64encode(gzip.compress(json.dumps(rel).encode()))).decode())
PY
request '[{"cidrs":["192.168.60.0/24"]}]' >/dev/null
contains "a release record with a path outside the chart is not unpacked" "$(cat "$WORK/helm.log")" "oci://ghcr.io/scriptor-group/chart/drive --version 0.12.0"
check "…nothing written outside" "$(find "$WORK/data" -name escape.yaml | wc -l)" "0"

echo "== refresh: the box's address moves =="
reset_box
request '[{"host":"intranet.test","cidrs":["192.168.50.0/24"]}]' "ops@acme.example" >/dev/null
check "start: the box's address is denied" "$(val 'e["denyCidrs"]')" "192.168.50.17/32"
: > "$WORK/helm.log"
out="$(run "do_browser_egress refresh")"; RC=$?
check "nothing moved: exits 0, nothing rolled" "$RC/$(helm_upgrades)" "0/0"
ip_json 192.168.50.99
out="$(run "do_browser_egress refresh")"; RC=$?
check "a new DHCP lease: exits 0" "$RC" "0"
check "…the NEW address is denied" "$(val 'e["denyCidrs"]')" "192.168.50.99/32"
check "…the entries are not touched" "$(val 'e["allowHosts"]')" "intranet.test=192.168.50.0/24"
check "…one roll" "$(helm_upgrades)" "1"
check "…the app sees the new address as blocked" "$(st 'd["box_addresses"]')" "['172.17.0.0/16', '192.168.50.99/32']"
check "…and the last request's outcome is kept" "$(st 'd["apply"]["status"]')/$(st 'd["apply"]["requested_by"]')" "success/ops@acme.example"
: > "$WORK/helm.log"; ip_json 192.168.50.5
printf '{\n  "status": "running"\n}\n' > "$WORK/data/updates/apply.json"
out="$(run "do_browser_egress refresh")"; RC=$?
check "busy: exits 75 so the unit retries" "$RC" "75"
check "…nothing rolled, the list waits" "$(helm_upgrades)/$(val 'e["denyCidrs"]')" "0/192.168.50.99/32"
rm -f "$WORK/data/updates/apply.json"
reset_box; ip_json 192.168.50.99
out="$(run "do_browser_egress refresh")"; RC=$?
check "no entry: an address change rolls nothing" "$RC/$(helm_upgrades)/$(val 'repr(e["denyCidrs"])')" "0/0/''"
# An address the box takes INSIDE an entry that names exactly it: denied, not an error.
reset_box
request '[{"host":"printer.test","cidrs":["192.168.50.40/32"]}]' >/dev/null
ip_json 192.168.50.40; : > "$WORK/helm.log"
out="$(run "do_browser_egress refresh")"; RC=$?
check "the box takes the address of an entry: denied on refresh" "$RC/$(val 'e["denyCidrs"]')" "0/192.168.50.40/32"

echo "== show =="
reset_box
request '[{"host":"intranet.test","cidrs":["192.168.50.0/24"]},{"cidrs":["192.168.60.0/24"]}]' >/dev/null
out="$(run "do_browser_egress show")"
contains "lists a pinned host" "$out" "intranet.test"
contains "…and a bare network" "$out" "192.168.60.0/24"

echo "== install-units =="
reset_box; mkdir -p "$WORK/nm"; rm -f "$STATE"
out="$(run "install_units")"; RC=$?
check "install-units exits 0" "$RC" "0"
for u in suite366-browser-egress.service suite366-browser-egress.path suite366-browser-egress-refresh.service; do
  if [[ -f "$WORK/systemd/$u" ]]; then ok "writes $u"; else ko "writes $u"; fi
done
contains "the .path watches the app's trigger" "$(cat "$WORK/systemd/suite366-browser-egress.path")" "PathExists=$WORK/data/updates/browser-egress-requested"
contains "the service consumes it" "$(cat "$WORK/systemd/suite366-browser-egress.service")" "ExecStart=$WORK/data/update.sh browser-egress consume-trigger"
contains "…and drops a trigger a FAILED run left behind (the .path unit must not go deaf)" "$(cat "$WORK/systemd/suite366-browser-egress.service")" "[ \"\$SERVICE_RESULT\" = success ] || rm -f $WORK/data/updates/browser-egress-requested"
contains "the refresh retries when the box was busy" "$(cat "$WORK/systemd/suite366-browser-egress-refresh.service")" "Restart=on-failure"
contains "the .path unit is enabled with the others" "$(cat "$WORK/systemctl.log")" "suite366-browser-egress.path"
contains "the refresh is started without waiting (it may roll the release)" "$(cat "$WORK/systemctl.log")" "start --no-block suite366-browser-egress-refresh.service"
absent "…never enable --now (install-units runs at the end of an apply)" "$(cat "$WORK/systemctl.log")" "enable --now suite366-browser-egress-refresh.service"
contains "NetworkManager: an address change starts the refresh unit" "$(cat "$WORK/nm/90-suite366-host-facts")" "systemctl start --no-block suite366-browser-egress-refresh.service"
contains "…and still refreshes host.json" "$(cat "$WORK/nm/90-suite366-host-facts")" "update.sh host-facts"
check "browser-egress.json is published (the app's cue)" "$(st 'd["apply"]["status"]')" "idle"
contains "…and the operator is told" "$out" "intranet requests for the agents' browser too"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
