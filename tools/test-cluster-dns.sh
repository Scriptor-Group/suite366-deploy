#!/usr/bin/env bash
# =============================================================================
# tools/test-cluster-dns.sh — what the cluster's resolver forwards, and to whom.
#
# Two things were leaving the box through CoreDNS (2026-12-01):
#   • every name, to 8.8.8.8: k3s falls back to Google's resolver when it starts
#     before the host has a DNS server, and CoreDNS keeps that for the life of
#     its pod (gb10-812nqm4, promaxgb10-6452);
#   • the names of the cluster's own services, with the LAN's search domain
#     appended (…svc.cluster.local.home), forwarded to the upstream resolver.
#
# What this proves, on the functions of update.sh with k3s and systemctl
# stubbed:
#   • the file handed to the kubelet names the DNS servers of the connected
#     interface — never loopback, link-local or multicast, IPv4 alone when
#     there is one, three at most — and a placeholder on the box itself when
#     the host knows none, so that CoreDNS still starts;
#   • a boot without network does not replace yesterday's servers;
#   • `dns-upstream` restarts CoreDNS only when its copy differs, and not at all
#     before the kubelet reads our file;
#   • an apply sets `resolv-conf` in the k3s config with ONE k3s restart, leaves
#     an operator's own setting alone, installs the filter for cluster names
#     in the coredns-custom ConfigMap without touching its other keys;
#   • the units that keep it current are written.
#
# And the two stale "running" states this PR also clears:
#   • apply.json left on "running" by a restart of the box is marked as
#     interrupted at the next boot — and only then;
#   • a model switch nobody holds the lock of no longer makes the box "busy".
#
#   tools/test-cluster-dns.sh
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ORIG_PATH="$PATH"
pass=0; fail=0
ok() { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass + 1)); }
ko() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail + 1)); }
check()    { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected '$3', got '$2')"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else ko "$1 (missing: $3)"; fi; }
absent()   { if grep -qF -- "$3" <<<"$2"; then ko "$1 (present: $3)"; else ok "$1"; fi; }

# --- stubs -------------------------------------------------------------------
# k3s: a cluster made of a few files under $WORK/cluster.
#   up              exists -> the API answers
#   kubelet.resolv  the path the running kubelet reads (configz)
#   corefile        CoreDNS's Corefile
#   custom/         the coredns-custom ConfigMap, one file per key (absent = no ConfigMap)
#   sandbox/…       CoreDNS's own resolv.conf
mkdir -p "$WORK/bin"
cat > "$WORK/bin/k3s" <<'H'
#!/usr/bin/env bash
C="$WORK/cluster"
printf 'k3s %s\n' "$*" >> "$WORK/k3s.log"
if [[ "$1" == crictl ]]; then echo abc123; exit 0; fi
shift   # kubectl
args=" $* "
[[ -e "$C/up" ]] || { echo "connection refused" >&2; exit 1; }
case "$args" in
  *" get --raw /readyz "*) echo ok ;;
  *"/proxy/configz "*) printf '{"kubeletconfig":{"clusterDNS":["10.43.0.10"],"resolvConf":"%s","podPidsLimit":4096}}\n' "$(cat "$C/kubelet.resolv")" ;;
  *" get nodes -o jsonpath="*) printf box ;;
  *" get cm coredns -o jsonpath="*) cat "$C/corefile" ;;
  *" get cm coredns-custom -o jsonpath="*) [[ -d "$C/custom" ]] || exit 1; cat "$C/custom/suite366.override" 2>/dev/null ;;
  *" get cm coredns-custom "*) [[ -d "$C/custom" ]] || exit 1 ;;
  *" create cm coredns-custom "*) mkdir -p "$C/custom" ;;
  *" patch cm coredns-custom "*)
    python3 - "$C/custom" "${@: -1}" <<'PY'
import json, os, sys
for k, v in json.loads(sys.argv[2])["data"].items():
    open(os.path.join(sys.argv[1], k), "w").write(v)
PY
    ;;
esac
exit 0
H
# systemctl: a k3s restart is the moment the kubelet takes the config.
cat > "$WORK/bin/systemctl" <<'H'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$WORK/systemctl.log"
if [[ "$*" == "restart k3s" ]]; then
  sed -n 's/^resolv-conf: //p' "$WORK/k3s-config.yaml" > "$WORK/cluster/kubelet.resolv"
fi
exit 0
H
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/logger"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/"*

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
chown() { :; }
H
  printf 'DATA_DIR=%s\nSYSTEMD_DIR=%s\nNM_DISPATCHER_DIR=%s\nK3S_CONFIG=%s\nCOREDNS_SANDBOXES=%s\nDNS_SOURCES="%s %s"\nPROC_STAT=%s\n' \
    "$WORK/data" "$WORK/systemd" "$WORK/nm" "$WORK/k3s-config.yaml" "$WORK/cluster/sandbox" \
    "$WORK/host/resolved.conf" "$WORK/host/etc-resolv.conf" "$WORK/proc-stat"
  sed -n '/^UPDATES_DIR=/p; /^STATE_JSON=/p; /^APPLY_JSON=/p; /^POWER_JSON=/p; /^PRIVATE_DIR=/p; /^HOST_JSON=/p; /^BROWSER_EGRESS_JSON=/p; /^APP_GID=/p; /^K3S_CONFIG_FILE=/p; /^DNS_UPSTREAM_FILE=/p; /^COREDNS_OVERRIDE_KEY=/p; /^APPLY_STARTED_AT=/p' "$REPO/update.sh"
  sed -n '/^now_utc() {/,/}$/p' "$REPO/update.sh"
  # write_apply_json holds a JSON heredoc whose `}` sits at column 0: taken up to
  # its last statement, and closed here.
  sed -n '/^write_apply_json() {/,/^  publish_file "\$tmp" "\$APPLY_JSON"$/p' "$REPO/update.sh"; printf '}\n'
  for f in json_esc json_get ensure_updates_dir private_tmp published_ok publish_file \
           apply_interrupted_by_restart browser_egress_busy \
           dns_usable_ns render_dns_upstream dns_nameservers_of k3s_node_ip write_dns_upstream \
           cluster_answers kubelet_resolv_conf coredns_nameservers restart_coredns do_dns_upstream \
           coredns_override ensure_coredns_override converge_cluster_dns; do
    sed -n "/^$f() {/,/^}/p" "$REPO/update.sh"
  done
} > "$WORK/prelude.sh"

run() { # run CODE -> output ; RC = exit status
  local out rc
  # shellcheck disable=SC2097,SC2098
  out="$(PATH="$WORK/bin:$ORIG_PATH" WORK="$WORK" bash -c "set -euo pipefail; . '$WORK/prelude.sh'; $1" 2>&1)"
  rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
FILE="$WORK/data/dns/resolv.conf"
C="$WORK/cluster"
ns() { awk '$1 == "nameserver" { printf "%s ", $2 }' "$1" 2>/dev/null; }
restarts() { local n=0; [[ -f "$WORK/$1.log" ]] && n="$(grep -c -- "$2" "$WORK/$1.log")"; printf '%s\n' "${n:-0}"; }
# A box on a LAN: systemd-resolved lists the router (v4 and v6) and the LAN's
# domain; /etc/resolv.conf is the stub. The cluster is up on k3s's own choice
# (its 8.8.8.8 fallback), and CoreDNS's copy says so.
reset_box() {
  rm -rf "$WORK/data" "$WORK/systemd" "$WORK/host" "$C" "$WORK"/*.log
  mkdir -p "$WORK/data/llm" "$WORK/systemd" "$WORK/host" "$C/sandbox/abc123"
  printf 'node-ip: 10.99.0.1\nflannel-iface: suite0\nkubelet-arg:\n  - pod-max-pids=4096\n' > "$WORK/k3s-config.yaml"
  printf '# managed by systemd-resolved\nnameserver 192.168.1.1\nnameserver 2a01:cb19:9557:ca00::1\nsearch home\n' > "$WORK/host/resolved.conf"
  printf 'nameserver 127.0.0.53\noptions edns0 trust-ad\nsearch home\n' > "$WORK/host/etc-resolv.conf"
  : > "$C/up"
  printf '/var/lib/rancher/k3s/agent/etc/resolv.conf' > "$C/kubelet.resolv"
  printf 'nameserver 8.8.8.8\nnameserver 2001:4860:4860::8888\n' > "$C/sandbox/abc123/resolv.conf"
  printf '.:53 {\n    kubernetes cluster.local in-addr.arpa ip6.arpa\n    import /etc/coredns/custom/*.override\n    forward . /etc/resolv.conf\n}\nimport /etc/coredns/custom/*.server\n' > "$C/corefile"
}

echo "== which addresses CoreDNS can forward to =="
for a in 192.168.1.1 10.0.0.53 9.9.9.9; do check "$a is a server" "$(run "dns_usable_ns $a")" "4"; done
for a in 2a01:cb19:9557:ca00::1 2001:4860:4860::8888 fd00::53; do check "$a is a server" "$(run "dns_usable_ns $a")" "6"; done
for a in 127.0.0.53 127.0.0.1 0.0.0.0 169.254.169.254 224.0.0.251 ::1 fe80::1 fe80::1%eth0 ff02::fb not-an-ip 1.2.3; do
  check "$a is not" "$(run "dns_usable_ns '$a'")" ""
done

echo "== the file handed to the kubelet =="
reset_box
out="$(run "render_dns_upstream 10.99.0.1")"; RC=$?
check "exit 0 (real servers)" "$RC" "0"
check "the router, IPv4 alone" "$(grep '^nameserver' <<<"$out" | tr '\n' '|')" "nameserver 192.168.1.1|"
contains "the LAN's search domain is kept" "$out" "search home"
absent "no 8.8.8.8 anywhere" "$out" "8.8.8.8"
printf 'nameserver 127.0.0.53\nnameserver fe80::1%%wlan0\nnameserver 2a01:cb19:9557:ca00::1\n' > "$WORK/host/resolved.conf"
out="$(run "render_dns_upstream 10.99.0.1")"
check "IPv6 only: the global one is used" "$(grep '^nameserver' <<<"$out" | tr '\n' '|')" "nameserver 2a01:cb19:9557:ca00::1|"
printf 'nameserver 10.0.0.1\nnameserver 10.0.0.2\nnameserver 10.0.0.1\nnameserver 10.0.0.3\nnameserver 10.0.0.4\nsearch corp.example lan\n' > "$WORK/host/resolved.conf"
out="$(run "render_dns_upstream 10.99.0.1")"
check "three at most, no duplicate, in order" "$(grep '^nameserver' <<<"$out" | awk '{print $2}' | tr '\n' ' ')" "10.0.0.1 10.0.0.2 10.0.0.3 "
contains "several search domains" "$out" "search corp.example lan"
printf 'nameserver 127.0.0.53\n' > "$WORK/host/resolved.conf"
printf 'nameserver 172.16.0.2\nsearch \$(reboot)\n' > "$WORK/host/etc-resolv.conf"
out="$(run "render_dns_upstream 10.99.0.1")"
check "nothing usable in the first source: the next one" "$(grep '^nameserver' <<<"$out" | tr '\n' '|')" "nameserver 172.16.0.2|"
absent "a search line that is not a list of domains is dropped" "$out" "search"
printf 'nameserver 127.0.0.53\n' > "$WORK/host/etc-resolv.conf"
out="$(run "render_dns_upstream 10.99.0.1")"; RC=$?
check "no server at all: exit 1" "$RC" "1"
check "…and a placeholder on the box itself" "$(grep '^nameserver' <<<"$out" | tr '\n' '|')" "nameserver 10.99.0.1|"
contains "…that says what it is" "$out" "No DNS server is known on this host"
printf 'nameserver 10.99.0.1\n' > "$WORK/host/resolved.conf"
run "render_dns_upstream 10.99.0.1" >/dev/null; RC=$?
check "the placeholder read back from the host is not a server" "$RC" "1"

echo "== writing it =="
reset_box
run "write_dns_upstream" >/dev/null; RC=$?
check "first write: changed" "$RC/$(ns "$FILE")" "0/192.168.1.1 "
check "readable by the kubelet only through root's directory (0644 file)" "$(stat -c %a "$FILE")" "644"
run "write_dns_upstream" >/dev/null; RC=$?
check "same servers: unchanged" "$RC" "1"
# The boot where the wifi is not up yet: systemd-resolved lists nothing.
printf '# no servers yet\n' > "$WORK/host/resolved.conf"
run "write_dns_upstream" >/dev/null; RC=$?
check "no server known: yesterday's are kept" "$RC/$(ns "$FILE")" "1/192.168.1.1 "
printf 'nameserver 10.20.30.1\nsearch site.example\n' > "$WORK/host/resolved.conf"
run "write_dns_upstream" >/dev/null; RC=$?
check "another network: the new server" "$RC/$(ns "$FILE")" "0/10.20.30.1 "
rm -f "$FILE"; printf '# none\n' > "$WORK/host/resolved.conf"
run "write_dns_upstream" >/dev/null; RC=$?
check "no server and no file yet: the placeholder is written" "$RC/$(ns "$FILE")" "0/10.99.0.1 "
printf 'nameserver 192.168.1.1\n' > "$WORK/host/resolved.conf"
run "write_dns_upstream" >/dev/null; RC=$?
check "…and replaced as soon as a server is known" "$RC/$(ns "$FILE")" "0/192.168.1.1 "
printf 'flannel-iface: suite0\n' > "$WORK/k3s-config.yaml"; rm -f "$FILE"
run "write_dns_upstream" >/dev/null; RC=$?
check "no node-ip in the k3s config: nothing is written" "$RC/$([[ -e "$FILE" ]] && echo there || echo none)" "2/none"

echo "== an apply on a box that forwards to 8.8.8.8 =="
reset_box
out="$(run "converge_cluster_dns")"; RC=$?
check "exits 0" "$RC" "0"
check "the k3s config names our file" "$(grep -c "^resolv-conf: $FILE\$" "$WORK/k3s-config.yaml")" "1"
check "…and keeps what it had" "$(grep -c -e '^node-ip: 10.99.0.1$' -e 'pod-max-pids=4096' "$WORK/k3s-config.yaml")" "2"
check "k3s restarted once" "$(restarts systemctl 'restart k3s')" "1"
check "the file exists before k3s reads it" "$(ns "$FILE")" "192.168.1.1 "
contains "the filter for cluster names is in coredns-custom" "$(cat "$C/custom/suite366.override" 2>/dev/null)" 'match "(^|\.)cluster\.local\..+$"'
contains "…with fallthrough (without it every other name is SERVFAIL)" "$(cat "$C/custom/suite366.override" 2>/dev/null)" "fallthrough"
contains "…answering NXDOMAIN" "$(cat "$C/custom/suite366.override" 2>/dev/null)" "rcode NXDOMAIN"
check "CoreDNS restarted once, for both" "$(restarts k3s 'rollout restart deploy/coredns')" "1"
contains "…and the log says from what to what" "$out" "upstream DNS 2001:4860:4860::8888 8.8.8.8 -> 192.168.1.1"
# The new pod has our file.
cp "$FILE" "$C/sandbox/abc123/resolv.conf"; rm -f "$WORK"/*.log
out="$(run "converge_cluster_dns")"; RC=$?
check "a second apply: no k3s restart" "$RC/$(restarts systemctl 'restart k3s')" "0/0"
check "…no CoreDNS restart" "$(restarts k3s 'rollout restart deploy/coredns')" "0"
check "…one resolv-conf line, still" "$(grep -c '^resolv-conf:' "$WORK/k3s-config.yaml")" "1"

echo "== what an apply leaves alone =="
reset_box; printf 'resolv-conf: /etc/my-own-resolv.conf\n' >> "$WORK/k3s-config.yaml"
out="$(run "converge_cluster_dns")"
check "an operator's own resolv-conf is kept" "$(sed -n 's/^resolv-conf: //p' "$WORK/k3s-config.yaml")" "/etc/my-own-resolv.conf"
check "…no k3s restart" "$(restarts systemctl 'restart k3s')" "0"
contains "…and said" "$out" "names its own resolv-conf"
check "…the filter is installed all the same" "$(grep -c fallthrough "$C/custom/suite366.override" 2>/dev/null)" "1"
reset_box; mkdir -p "$C/custom"; printf 'log\n' > "$C/custom/operator.override"
run "converge_cluster_dns" >/dev/null
check "another key of coredns-custom is untouched" "$(cat "$C/custom/operator.override")" "log"
check "…ours is added beside it" "$(grep -c fallthrough "$C/custom/suite366.override" 2>/dev/null)" "1"
reset_box; printf '.:53 {\n    forward . /etc/resolv.conf\n}\n' > "$C/corefile"
run "converge_cluster_dns" >/dev/null
check "a Corefile that does not import the custom directory: no ConfigMap" "$([[ -d "$C/custom" ]] && echo there || echo none)" "none"
reset_box; rm -f "$C/up"
out="$(run "converge_cluster_dns")"; RC=$?
check "the cluster does not answer: exits 0, the file is written" "$RC/$(ns "$FILE")" "0/192.168.1.1 "

echo "== dns-upstream: the host's servers change =="
reset_box; run "converge_cluster_dns" >/dev/null; cp "$FILE" "$C/sandbox/abc123/resolv.conf"; rm -f "$WORK"/*.log
out="$(run "do_dns_upstream")"; RC=$?
check "nothing changed: no restart" "$RC/$(restarts k3s 'rollout restart deploy/coredns')" "0/0"
printf 'nameserver 10.20.30.1\nsearch site.example\n' > "$WORK/host/resolved.conf"
out="$(run "do_dns_upstream")"; RC=$?
check "another network: the file follows" "$RC/$(ns "$FILE")" "0/10.20.30.1 "
check "…and CoreDNS is restarted to take it" "$(restarts k3s 'rollout restart deploy/coredns')" "1"
contains "…with the reason" "$out" "upstream DNS 192.168.1.1 -> 10.20.30.1"
# Before k3s at boot: the file, and nothing else.
reset_box; rm -f "$C/up"
out="$(run "do_dns_upstream")"; RC=$?
check "the cluster is not up (boot): exits 0, the file is written" "$RC/$(ns "$FILE")" "0/192.168.1.1 "
check "…no restart attempted" "$(restarts k3s 'rollout restart')" "0"
# A box the apply has not converged yet: restarting CoreDNS would change nothing.
reset_box
out="$(run "do_dns_upstream")"
check "the kubelet does not read our file yet: CoreDNS is left alone" "$(restarts k3s 'rollout restart deploy/coredns')" "0"

echo "== an apply cut by a restart of the box =="
reset_box; mkdir -p "$WORK/data/updates"
AJ="$WORK/data/updates/apply.json"
printf '{\n  "schema": 1,\n  "status": "running",\n  "message": "applying: app 1.34.0 -> 1.35.1",\n  "started_at": "2026-11-25T16:20:00Z",\n  "finished_at": "",\n  "updated_at": "2026-11-25T16:21:00Z"\n}\n' > "$AJ"
touch -d '2026-11-25 16:21:00 UTC' "$AJ"
printf 'cpu 1 2 3\nbtime %s\nprocesses 5\n' "$(date -d '2026-11-25 16:40:00 UTC' +%s)" > "$WORK/proc-stat"
run "apply_interrupted_by_restart" >/dev/null; RC=$?
st() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$AJ" "$1" 2>/dev/null; }
check "'running' from before this boot: error" "$RC/$(st status)" "0/error"
contains "…that says what happened and what to do" "$(st message)" "interrupted by a restart of the box"
check "…the start of that apply is kept" "$(st started_at)" "2026-11-25T16:20:00Z"
printf '{\n  "schema": 1,\n  "status": "running",\n  "message": "applying"\n}\n' > "$AJ"
printf 'btime %s\n' "$(( $(date +%s) - 3600 ))" > "$WORK/proc-stat"
run "apply_interrupted_by_restart" >/dev/null
check "'running' written since this boot (install-units in an apply): untouched" "$(st status)" "running"
printf '{\n  "schema": 1,\n  "status": "success",\n  "message": "done"\n}\n' > "$AJ"; touch -d '2026-11-25 16:21:00 UTC' "$AJ"
run "apply_interrupted_by_restart" >/dev/null
check "a finished apply: untouched" "$(st status)" "success"

echo "== a model switch nobody is running does not make the box busy =="
reset_box; mkdir -p "$WORK/data/llm-state"
printf '{\n  "switch": {"status": "running", "target": "rallm"},\n}\n' > "$WORK/data/llm-state/state.json"
run "browser_egress_busy" >/dev/null; RC=$?
check "a host layer from before the lock: the state is believed (busy)" "$RC" "0"
: > "$WORK/data/llm/.switch.lock"
run "browser_egress_busy" >/dev/null; RC=$?
check "the lock exists and nobody holds it: not busy" "$RC" "1"
( exec 9>>"$WORK/data/llm/.switch.lock"; flock -n 9; run "browser_egress_busy" >/dev/null; echo $? > "$WORK/busy.rc" )
check "the lock is held (a switch is alive): busy" "$(cat "$WORK/busy.rc")" "0"

echo "== the units =="
U="$(sed -n '/^install_units() {/,/^}/p' "$REPO/update.sh")"
contains "a one-shot before k3s at boot" "$U" "Before=k3s.service"
contains "…that runs dns-upstream" "$U" 'ExecStart=$DATA_DIR/update.sh dns-upstream'
contains "…and can never hold the cluster back" "$U" "TimeoutStartSec=60"
contains "a watch on systemd-resolved's list" "$U" "PathChanged=/run/systemd/resolve/resolv.conf"
contains "both enabled" "$U" "systemctl enable --now suite366-dns-upstream.path"
contains "the installer keeps the setting across a re-run" "$(cat "$REPO/lib/k3s.sh")" "grep -m1 '^resolv-conf: '"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
