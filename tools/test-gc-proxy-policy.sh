#!/usr/bin/env bash
# =============================================================================
# tools/test-gc-proxy-policy.sh — the admission policy against CVE-2026-126533.
#
# kube-controller-manager up to v1.36.7 (every k3s this product installs) can
# be steered into a proxy subresource by a crafted ownerReference, and hands the
# garbage collector's token to whatever answers there. The upstream advisory's
# mitigation is a ValidatingAdmissionPolicy that denies the proxy CONNECT to the
# garbage collector's identities (kubernetes/kubernetes#144790).
#
# What this proves, on the functions of update.sh with k3s stubbed:
#   • the manifest is the advisory's policy: CONNECT on pods/services/nodes
#     proxy, both identities of the garbage collector, Deny, failurePolicy Fail,
#     and nothing wider;
#   • it is applied when the API answers and serves the kind, said once when it
#     changes and quiet when unchanged;
#   • an API that is down, a k3s without the kind or a refused apply never fails
#     the run, and the last two say so;
#   • the install, the daily check and both paths of an apply converge it.
#
#   tools/test-gc-proxy-policy.sh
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
#   up            exists -> the API answers
#   no-vap        exists -> the API does not serve ValidatingAdmissionPolicy
#   refuse        exists -> `apply` fails
#   applied.yaml  what the last `apply -f -` received
mkdir -p "$WORK/bin"
cat > "$WORK/bin/k3s" <<'H'
#!/usr/bin/env bash
C="$WORK/cluster"
printf 'k3s %s\n' "$*" >> "$WORK/k3s.log"
shift   # kubectl
args=" $* "
[[ -e "$C/up" ]] || { echo "connection refused" >&2; exit 1; }
case "$args" in
  *" get --raw /readyz "*) echo ok ;;
  *" api-resources "*)
    printf 'mutatingwebhookconfigurations.admissionregistration.k8s.io\n'
    [[ -e "$C/no-vap" ]] || printf 'validatingadmissionpolicies.admissionregistration.k8s.io\nvalidatingadmissionpolicybindings.admissionregistration.k8s.io\n'
    printf 'validatingwebhookconfigurations.admissionregistration.k8s.io\n'
    ;;
  *" apply -f - "*)
    new="$(cat)"
    [[ -e "$C/refuse" ]] && { echo 'error: admission webhook said no' >&2; exit 1; }
    if [[ -f "$C/applied.yaml" && "$(cat "$C/applied.yaml")" == "$new" ]]; then verb=unchanged; else verb=created; fi
    printf '%s\n' "$new" > "$C/applied.yaml"
    printf 'validatingadmissionpolicy.admissionregistration.k8s.io/deny-garbage-collector-proxy %s\n' "$verb"
    printf 'validatingadmissionpolicybinding.admissionregistration.k8s.io/deny-garbage-collector-proxy %s\n' "$verb"
    ;;
esac
exit 0
H
chmod +x "$WORK/bin/"*

# --- harness -----------------------------------------------------------------
{
  cat <<'H'
log()  { printf 'LOG %s\n' "$*"; }
info() { printf 'INFO %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
kc()   { k3s kubectl "$@"; }
H
  sed -n '/^cluster_answers() {/p' "$REPO/update.sh"
  for f in gc_proxy_policy converge_gc_proxy_policy; do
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
C="$WORK/cluster"
reset_box() { rm -rf "$C" "$WORK/k3s.log"; mkdir -p "$C"; : > "$C/up"; }
applies() { local n=0; [[ -f "$WORK/k3s.log" ]] && n="$(grep -c -- ' apply -f -' "$WORK/k3s.log")"; printf '%s\n' "${n:-0}"; }

echo "== the manifest =="
M="$(run gc_proxy_policy)"
printf '%s\n' "$M" > "$WORK/policy.yaml"
if python3 -c "import yaml" 2>/dev/null; then
  if out="$(python3 - "$WORK/policy.yaml" <<'PY' 2>&1
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
assert [d["kind"] for d in docs] == ["ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"], "a policy and its binding"
pol, bnd = docs
assert all(d["apiVersion"] == "admissionregistration.k8s.io/v1" for d in docs), "admissionregistration.k8s.io/v1"
assert all(d["metadata"]["labels"] == {"app.kubernetes.io/managed-by": "suite366-deploy"} for d in docs), "labelled ours"
s = pol["spec"]
assert s["failurePolicy"] == "Fail", "fails closed"
assert s["matchConstraints"]["resourceRules"] == [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["CONNECT"], "resources": ["pods/proxy", "services/proxy", "nodes/proxy"]}], "CONNECT on the three proxies, nothing wider"
e = s["matchConditions"][0]["expression"]
assert "'system:serviceaccount:kube-system:generic-garbage-collector'" in e and "'system:kube-controller-manager'" in e, "both identities of the garbage collector"
assert len(s["matchConditions"]) == 1 and e.count("request.userInfo.username ==") == 2, "and no one else"
assert [v["expression"] for v in s["validations"]] == ["false"], "always denied once matched"
assert bnd["metadata"]["name"] == pol["metadata"]["name"] == bnd["spec"]["policyName"] == "deny-garbage-collector-proxy", "the binding names the policy"
assert bnd["spec"]["validationActions"] == ["Deny"], "Deny, not Audit/Warn"
assert "matchResources" not in bnd["spec"], "the binding covers the whole cluster"
PY
)"; then ok "the advisory's policy, parsed"; else ko "the advisory's policy, parsed: $out"; fi
else
  echo "  (python3 yaml missing: text checks only)"
fi
contains "CONNECT only" "$M" 'operations:  ["CONNECT"]'
contains "the three proxies" "$M" 'resources:   ["pods/proxy", "services/proxy", "nodes/proxy"]'
contains "the garbage collector's service account" "$M" "system:serviceaccount:kube-system:generic-garbage-collector"
contains "kube-controller-manager's own identity" "$M" "system:kube-controller-manager"
contains "Deny" "$M" 'validationActions: ["Deny"]'

echo "== converging it =="
reset_box
out="$(run converge_gc_proxy_policy)"; RC=$?
check "applied: rc 0, one apply" "$RC/$(applies)" "0/1"
check "the cluster holds the manifest" "$(cat "$C/applied.yaml")" "$M"
contains "said once" "$out" "INFO admission: proxy requests by the garbage collector are denied (CVE-2026-126533)."
out="$(run converge_gc_proxy_policy)"; RC=$?
check "again: rc 0, applied again (it is how a deleted one comes back)" "$RC/$(applies)" "0/2"
check "unchanged: nothing said" "$out" ""

echo "== never fails the run =="
reset_box; rm -f "$C/up"
out="$(run converge_gc_proxy_policy)"; RC=$?
check "API down: rc 0, no apply, nothing said" "$RC/$(applies)/$out" "0/0/"
reset_box; : > "$C/no-vap"
out="$(run converge_gc_proxy_policy)"; RC=$?
check "no ValidatingAdmissionPolicy served: rc 0, no apply" "$RC/$(applies)" "0/0"
contains "…and said" "$out" "WARN admission: this k3s does not serve ValidatingAdmissionPolicy"
reset_box; : > "$C/refuse"
out="$(run converge_gc_proxy_policy)"; RC=$?
check "apply refused: rc 0" "$RC" "0"
contains "…and said, with kubectl's reason" "$out" "was not applied: error: admission webhook said no"
absent "…and not claimed" "$out" "are denied"
# shellcheck disable=SC2097,SC2098
out="$(PATH="/usr/bin:/bin" WORK="$WORK" bash -c "set -euo pipefail; . '$WORK/prelude.sh'; converge_gc_proxy_policy" 2>&1)"; RC=$?
check "no k3s on the host: rc 0, nothing said" "$RC/$out" "0/"

echo "== who converges it =="
U="$REPO/update.sh"
check "the daily check" "$(sed -n '/^  check)$/,/^    ;;$/p' "$U" | grep -c '^    converge_gc_proxy_policy$')" "1"
check "the end of an install (install-units)" "$(sed -n '/^  install-units)$/,/^    ;;$/p' "$U" | grep -c '^    converge_gc_proxy_policy$')" "1"
check "both paths of an apply" "$(sed -n '/^do_apply() {/,/^}/p' "$U" | grep -c '^ *converge_gc_proxy_policy$')" "2"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
