#!/usr/bin/env bash
# =============================================================================
# tools/test-dns-fallback.sh — public resolvers while the LAN's DNS is dead, and
# only then.
#
# gb10-f95fb1, 2026-12-02: the customer's router refused port 53 for seven hours.
# The network worked (1.1.1.1 and the proxy answered by address), but every
# lookup failed: heartbeat silent, then the tunnel dropped and could not come
# back. `update.sh dns-fallback` (every minute) now adds public resolvers to
# systemd-resolved while the LAN's servers do not answer.
#
# What this proves, on the functions of update.sh:
#   • the probe asks ONE server directly and tells an answer (an address or
#     NXDOMAIN) from a server that does not work (SERVFAIL, REFUSED, silence, a
#     closed port, a reply with someone else's ID), against a real UDP server;
#   • the LAN's servers are the ones resolved holds per link: never its global
#     ones (where the fallback goes), never the stub, without resolvectl too;
#   • the fallback goes on after DNS_FALLBACK_DOWN_AFTER silent checks, and only
#     if a fallback server answers; it goes off after DNS_FALLBACK_UP_AFTER
#     checks where the LAN answers, in a row; `off` removes it;
#   • resolved is reloaded when, and only when, the drop-in changes;
#   • the timer is installed, and uninstall removes it with the drop-in.
#
#   tools/test-dns-fallback.sh
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
FAKE_PID=""
trap '[[ -n "$FAKE_PID" ]] && kill "$FAKE_PID" 2>/dev/null; rm -rf "$WORK"' EXIT
ORIG_PATH="$PATH"
pass=0; fail=0
ok() { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass + 1)); }
ko() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail + 1)); }
check()    { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected '$3', got '$2')"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else ko "$1 (missing: $3)"; fi; }
absent()   { if grep -qF -- "$3" <<<"$2"; then ko "$1 (present: $3)"; else ok "$1"; fi; }

# --- a DNS server on 127.0.0.1 that answers by the first label of the name -----
#   ok.* NOERROR · nx.* NXDOMAIN · fail.* SERVFAIL · refused.* REFUSED
#   silent.* no reply · badid.* a reply carrying another ID
cat > "$WORK/fake-dns.py" <<'PY'
import socket, struct, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
codes = {b"ok": 0, b"nx": 3, b"fail": 2, b"refused": 5}
while True:
    q, peer = s.recvfrom(4096)
    first = q[13:13 + q[12]]
    if first == b"silent":
        continue
    qid = q[:2] if first != b"badid" else bytes([q[0] ^ 0xFF, q[1]])
    flags = 0x8180 | codes.get(first, 0)
    s.sendto(qid + struct.pack(">HHHHH", flags, 1, 0, 0, 0) + q[12:], peer)
PY
python3 -I "$WORK/fake-dns.py" "$WORK/fake.port" </dev/null &
FAKE_PID=$!
for _ in $(seq 1 50); do [[ -s "$WORK/fake.port" ]] && break; sleep 0.1; done
PORT="$(cat "$WORK/fake.port" 2>/dev/null)"
# A port where nothing listens: bound, read, closed.
CLOSED="$(python3 -I -c 'import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"

# --- stubs ---------------------------------------------------------------------
mkdir -p "$WORK/bin" "$WORK/nopy"
cat > "$WORK/bin/systemctl" <<'H'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$WORK/systemctl.log"
exit 0
H
# resolvectl dns: what $WORK/resolvectl.out says (absent file = no resolvectl
# on this host is simulated by taking it off PATH instead).
cat > "$WORK/bin/resolvectl" <<'H'
#!/usr/bin/env bash
[[ "$1" == dns ]] && cat "$WORK/resolvectl.out"
exit 0
H
printf '#!/usr/bin/env bash\nprintf "logger %%s\\n" "$*" >> "$WORK/logger.log"\nexit 0\n' > "$WORK/bin/logger"
chmod +x "$WORK/bin/"*

# --- harness -------------------------------------------------------------------
{
  cat <<'H'
log()  { printf 'LOG %s\n' "$*"; }
info() { printf 'INFO %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
H
  printf 'DNS_SOURCES="%s %s"\nDNS_FALLBACK_DROPIN=%s\nDNS_FALLBACK_STATE=%s\nMANIFEST_URL=%s\n' \
    "$WORK/host/resolved.conf" "$WORK/host/etc-resolv.conf" "$WORK/run/resolved.conf.d/90-suite366-dns-fallback.conf" \
    "$WORK/run/suite366/dns-fallback.state" "https://raw.githubusercontent.com/Scriptor-Group/suite366-deploy/main/channel.json"
  sed -n '/^DNS_FALLBACK_SERVERS=/p; /^DNS_FALLBACK_DOWN_AFTER=/p; /^DNS_FALLBACK_UP_AFTER=/p; /^DNS_PROBE_TIMEOUT=/p; /^DNS_PROBE_PORT=/p' "$REPO/update.sh"
  for f in dns_probe_name dns_lan_servers dns_server_answers dns_any_answers dns_fallback_set do_dns_fallback; do
    sed -n "/^$f() {/,/^}/p" "$REPO/update.sh"
  done
} > "$WORK/prelude.sh"

run() { # run CODE -> output ; RC = exit status
  local out rc
  # shellcheck disable=SC2097,SC2098
  out="$(PATH="${RUN_PATH:-$WORK/bin:$ORIG_PATH}" WORK="$WORK" bash -c "set -euo pipefail; . '$WORK/prelude.sh'; $1" 2>&1 </dev/null)"
  rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
DROPIN="$WORK/run/resolved.conf.d/90-suite366-dns-fallback.conf"
STATE="$WORK/run/suite366/dns-fallback.state"
reloads() { local n=0; [[ -f "$WORK/systemctl.log" ]] && n="$(grep -c 'try-reload-or-restart systemd-resolved' "$WORK/systemctl.log")"; printf '%s\n' "${n:-0}"; }
# The decisions, with the probe replaced by a list of the servers that answer.
# Every server asked is written to probes.log.
STUB='dns_server_answers() { printf "%s %s\n" "$1" "$2" >> "$WORK/probes.log"; grep -qxF -- "$1" "$WORK/alive"; }'
tick() { run "$STUB; do_dns_fallback"; }
reset_box() {
  rm -rf "$WORK/run" "$WORK/host" "$WORK/systemctl.log" "$WORK/logger.log" "$WORK/probes.log"
  mkdir -p "$WORK/host"
  # The box of 2026-12-02: the router on the cable (v4, v6), the wifi relay,
  # tailscale with no DNS; no global server.
  printf '%s\n' 'Global:' 'Link 2 (enP7s7): 192.168.1.1 2a01:cb19:9557:ca00:c23c:4ff:febc:a490' \
    'Link 7 (suite0):' 'Link 8 (wlP9s9): 192.168.1.1 192.168.68.1' 'Link 9 (tailscale0):' > "$WORK/resolvectl.out"
  printf 'nameserver 127.0.0.53\noptions edns0 trust-ad\n' > "$WORK/host/etc-resolv.conf"
  printf 'nameserver 192.168.1.1\nnameserver 192.168.68.1\nsearch home\n' > "$WORK/host/resolved.conf"
  : > "$WORK/alive"
}

echo "== the probe, against a real DNS server =="
[[ -n "$PORT" ]] || ko "the fake DNS server did not start"
probe() { run "DNS_PROBE_PORT=$2; DNS_PROBE_TIMEOUT=0.5; dns_server_answers 127.0.0.1 $1" >/dev/null; echo $?; }
check "an address: the server works" "$(probe ok.example.org "$PORT")" "0"
check "NXDOMAIN: the server works (it answered)" "$(probe nx.example.org "$PORT")" "0"
check "SERVFAIL: does not work" "$(probe fail.example.org "$PORT")" "1"
check "REFUSED: does not work" "$(probe refused.example.org "$PORT")" "1"
check "silence: does not work" "$(probe silent.example.org "$PORT")" "1"
check "a reply with another ID is not an answer" "$(probe badid.example.org "$PORT")" "1"
check "a closed port (the router of 02/12): does not work" "$(probe ok.example.org "$CLOSED")" "1"
check "a name that is not one: does not work, no crash" "$(probe 'a..b' "$PORT")" "1"
t0=$(date +%s%N)
run "DNS_PROBE_PORT=$CLOSED; DNS_PROBE_TIMEOUT=5; dns_server_answers 127.0.0.1 ok.example.org" >/dev/null
check "…and the closed port fails at once, not after the timeout" "$(( ($(date +%s%N) - t0) / 1000000 < 2500 ))" "1"

echo "== the name asked =="
check "the host of the update channel" "$(run 'dns_probe_name')" "raw.githubusercontent.com"
check "DNS_PROBE_NAME wins" "$(run 'DNS_PROBE_NAME=box-certs.devana.ai; dns_probe_name')" "box-certs.devana.ai"
check "a channel on an address with a port: its host" "$(run 'MANIFEST_URL=https://updates.example.fr:8443/c.json; dns_probe_name')" "updates.example.fr"
check "anything that is not a host name: the default" "$(run 'DNS_PROBE_NAME="x; rm -rf /"; dns_probe_name')" "raw.githubusercontent.com"

echo "== the LAN's servers =="
reset_box
check "per link, deduplicated, links without a server skipped" "$(run 'dns_lan_servers' | tr '\n' ' ')" \
  "192.168.1.1 2a01:cb19:9557:ca00:c23c:4ff:febc:a490 192.168.68.1 "
printf '%s\n' 'Global: 86.54.11.100 86.54.11.200' 'Link 2 (enP7s7): 192.168.1.1#dns.home 86.54.11.100' > "$WORK/resolvectl.out"
check "never the global servers nor a fallback address; a DoT name is stripped" "$(run 'dns_lan_servers' | tr '\n' ' ')" "192.168.1.1 "
RUN_PATH="$WORK/nopy:/usr/bin:/bin"
printf 'nameserver 86.54.11.100\nnameserver 192.168.1.1\nnameserver 192.168.68.1\n' > "$WORK/host/resolved.conf"
if [[ -x /usr/bin/resolvectl || -x /bin/resolvectl ]]; then
  ok "without resolvectl: skipped, this runner has one in /usr/bin"
else
  check "without resolvectl: resolved's file, minus the stub and the fallback" "$(run 'dns_lan_servers' | tr '\n' ' ')" "192.168.1.1 192.168.68.1 "
fi
unset RUN_PATH

echo "== the LAN answers: nothing changes =="
reset_box; echo 192.168.68.1 > "$WORK/alive"
out="$(tick)"
check "no drop-in, resolved left alone" "$([[ -e "$DROPIN" ]] && echo there || echo none)/$(reloads)" "none/0"
check "the fallback servers are not even asked" "$(grep -c '^86\.' "$WORK/probes.log")" "0"
contains "…the LAN's servers are, directly, for the channel's host" "$(cat "$WORK/probes.log")" "192.168.1.1 raw.githubusercontent.com"
contains "the counters are kept" "$(cat "$STATE")" "up=1"

echo "== the LAN's DNS goes silent (2026-12-02) =="
reset_box; printf '86.54.11.100\n86.54.11.200\n' > "$WORK/alive"
out="$(tick)"
check "one silent check: not yet" "$([[ -e "$DROPIN" ]] && echo there || echo none)/$(reloads)" "none/0"
out="$(tick)"
check "the second: the drop-in, and resolved reloaded once" "$([[ -e "$DROPIN" ]] && echo there || echo none)/$(reloads)" "there/1"
contains "…the fallback servers as resolved's global servers" "$(cat "$DROPIN")" \
  "DNS=86.54.11.100 86.54.11.200 2a13:1001::86:54:11:100 2a13:1001::86:54:11:200"
contains "…in a [Resolve] section" "$(cat "$DROPIN")" "[Resolve]"
contains "…saying why" "$(cat "$DROPIN")" "has not answered for 2 checks"
contains "…in the journal too" "$(cat "$WORK/logger.log")" "dns: fallback resolvers on"
out="$(tick)"
check "still silent: nothing more (no reload at every check)" "$(reloads)" "1"

echo "== the LAN answers again =="
echo 192.168.1.1 > "$WORK/alive"
tick >/dev/null; tick >/dev/null
check "two good checks: the fallback stays" "$([[ -e "$DROPIN" ]] && echo there || echo none)" "there"
: > "$WORK/alive"; tick >/dev/null; echo 192.168.1.1 > "$WORK/alive"
tick >/dev/null; tick >/dev/null
check "a relapse starts the count again" "$([[ -e "$DROPIN" ]] && echo there || echo none)" "there"
out="$(tick)"
check "three in a row: the drop-in goes, resolved reloaded" "$([[ -e "$DROPIN" ]] && echo there || echo none)/$(reloads)" "none/2"
contains "…saying why" "$out" "answers again"

echo "== no Internet at all =="
reset_box
tick >/dev/null; out="$(tick)"
check "neither the LAN nor the fallback answers: nothing changed" "$([[ -e "$DROPIN" ]] && echo there || echo none)/$(reloads)" "none/0"
contains "…and it says so" "$out" "no Internet?"

echo "== a host with no DNS server at all =="
reset_box; printf 'Global:\nLink 2 (enP7s7):\n' > "$WORK/resolvectl.out"; echo 86.54.11.100 > "$WORK/alive"
tick >/dev/null; tick >/dev/null
check "counted as silent: the fallback after two checks" "$([[ -e "$DROPIN" ]] && echo there || echo none)" "there"

echo "== switched off, and other edges =="
out="$(run "$STUB; DNS_FALLBACK_SERVERS=off; do_dns_fallback")"
check "off: an active drop-in is removed" "$([[ -e "$DROPIN" ]] && echo there || echo none)" "none"
reset_box
out="$(run "$STUB; DNS_FALLBACK_SERVERS=off; do_dns_fallback; do_dns_fallback; do_dns_fallback")"
check "off: nothing asked, nothing written, resolved left alone" "$([[ -e "$WORK/probes.log" ]] && echo asked || echo none)/$([[ -e "$STATE" ]] && echo state || echo none)/$(reloads)" "none/none/0"
reset_box; mkdir -p "$(dirname "$STATE")"; printf 'down=$(reboot)\nup=999999\n' > "$STATE"; echo 86.54.11.100 > "$WORK/alive"
out="$(tick)"
check "a mangled state file counts from zero" "$(cat "$STATE" | tr '\n' ' ')" "down=1 up=0 "
reset_box; echo 86.54.11.100 > "$WORK/alive"
out="$(run "$STUB; DNS_FALLBACK_DOWN_AFTER=1; do_dns_fallback")"
check "DNS_FALLBACK_DOWN_AFTER=1: the first silent check" "$([[ -e "$DROPIN" ]] && echo there || echo none)" "there"
reset_box
out="$(run "have() { [[ \$1 != python3 ]] && command -v \"\$1\" >/dev/null; }; do_dns_fallback")"
contains "no python3: says so, changes nothing" "$out" "python3 missing"

echo "== the units =="
U="$(sed -n '/^install_units() {/,/^}/p' "$REPO/update.sh")"
contains "a service that runs dns-fallback" "$U" 'ExecStart=$DATA_DIR/update.sh dns-fallback'
contains "…after resolved" "$U" "After=systemd-resolved.service"
contains "a timer, every minute" "$U" "OnUnitActiveSec=1min"
contains "…from boot on" "$U" "OnBootSec=1min"
contains "…enabled and started" "$U" "systemctl enable --now suite366-dns-fallback.timer"
contains "the mode is dispatched" "$(cat "$REPO/update.sh")" "do_dns_fallback"
UN="$(cat "$REPO/uninstall.sh")"
contains "uninstall removes the timer" "$UN" "suite366-dns-fallback.timer"
contains "…and the drop-in" "$UN" "/run/systemd/resolved.conf.d/90-suite366-dns-fallback.conf"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
