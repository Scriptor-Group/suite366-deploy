#!/usr/bin/env bash
# =============================================================================
# Self-test: the steps of an apply, published in apply.json for the app's
# progress bar (update.sh apply).
#
# What is guarded, and why:
#
#  • THE PLAN. The steps are decided once from the diffs — `images` only from a
#    USB package, `app` only when the release rolls, `llm` only when the vLLM
#    host side moves — so the bar never shows a step this run will not take.
#  • WHERE IT STANDS. At each phase of the run the step in progress is the one
#    the app would name (the helm upgrade under `app`, switch-model.sh converge
#    under `llm`), the steps before it are closed and the ones after it pending.
#  • WHAT THE PLAN GOT WRONG. A planned step the run passes over ends `skipped`
#    (a host layer that could not be fetched), a step the plan did not have is
#    inserted where the run stands, never after the steps still to come.
#  • THE ENDINGS. Success closes everything; a failure marks the step it
#    happened in as `error` and leaves the rest pending; a step that only
#    warned (a deployment not Available, a convergence with errors) ends
#    `warning` and the update goes on.
#  • THE FILE. Every write is valid JSON, whatever the summary line carries,
#    and the fields the previous schema had are still there.
#
# No cluster: everything do_apply calls is stubbed, and each stub records the
# apply.json it sees. The functions under test are EXTRACTED from update.sh,
# never copied.
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
c_g="\033[32m"; c_r="\033[31m"; c_0="\033[0m"
pass=0; fail=0
ok() { printf "  ${c_g}PASS${c_0} %s\n" "$1"; pass=$((pass + 1)); }
ko() { printf "  ${c_r}FAIL${c_0} %s\n" "$1"; fail=$((fail + 1)); }
check()    { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected '$3', got '$2')"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else ko "$1 (missing: $3)"; fi; }

# --- harness -----------------------------------------------------------------
{
  cat <<'H'
c_g=""; c_b=""; c_y=""; c_r=""; c_0=""
log()  { printf 'LOG %s\n' "$*"; }
info() { printf 'INFO %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
H
  printf 'DATA_DIR=%s\n' "$WORK/data"
  sed -n '/^UPDATES_DIR=/p; /^STATE_JSON=/p; /^APPLY_JSON=/p; /^PRIVATE_DIR=/p; /^APP_GID=/p; /^MARKER=/p' "$REPO/update.sh"
  sed -n '/^now_utc() {/,/}$/p' "$REPO/update.sh"
  for f in json_esc ensure_updates_dir private_tmp publish_file apply_exit_trap apply_host_layer do_apply; do
    sed -n "/^$f() {/,/^}/p" "$REPO/update.sh"
  done
  # The step helpers and write_apply_json, as one block: its heredoc closes a
  # JSON object in column 0, which a per-function extraction would stop at.
  sed -n '/^APPLY_STARTED_AT=""/,/^# --- power.json/p' "$REPO/update.sh"
  cat <<'H'
chown() { :; }
RELEASE=drive; NAMESPACE=suite366; HOST_LAYER_STAMP="$DATA_DIR/llm/.host-layer.sha256"
channel=stable; cur_chart=0.11.0; want_chart=0.12.0; cur_app=1.34.0; want_app=1.35.1
cur_vllm=vllm:a; want_vllm=vllm:b; cur_host=aaaa; host_layer_new_sha=""
chart_diff=0; app_diff=0; vllm_diff=0; host_diff=0; values_diff=0; ingress_diff=0
UPDATE_SOURCE=online; summary_line="app 1.34.0 -> 1.35.1"
# What the run found, as opposed to what the diffs announced.
VALUES_CHANGE=0; STAGE_RC=0; HELM_RC=0; WAIT_RC=0; CONVERGE_RC=0

# seen NAME — what the app would read while NAME runs: the step in progress and every state.
seen() {
  python3 - "$APPLY_JSON" "$1" >> "$DATA_DIR/seen.log" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(sys.argv[2], "status=" + d["status"], "step=" + d["step"],
      " ".join(s["id"] + ":" + s["status"] for s in d["steps"]))
PY
}
consume_trigger() { :; }
up_to_date() { [[ "$chart_diff$app_diff$vllm_diff$host_diff$values_diff$ingress_diff" == 000000 ]]; }
import_package_images() { seen import_package_images; }
stage_host_layer_online() { seen stage_host_layer; host_layer_new_sha=bbbb; return "$STAGE_RC"; }
stage_host_layer_from_package() { stage_host_layer_online; }
ensure_appliance_values() { [[ "$VALUES_CHANGE" == 1 ]]; }
ensure_k3s_pid_limit() { :; }
roll_release() { seen roll_release; [[ "$HELM_RC" == 0 ]] || die "helm upgrade failed"; }
kc() { seen kc_wait; return "$WAIT_RC"; }
k3s() { :; }
restart_sandbox_api() { :; }
reconcile_and_check_vllm_db() { seen reconcile_vllm; }
install_units() { :; }
converge_cluster_dns() { :; }
converge_gc_proxy_policy() { :; }
run_update_hooks() { seen hooks; }
self_update() { :; }
self_update_from_package() { :; }
converge_backup() { :; }
converge_backup_from_package() { :; }
retire_staged_package() { :; }
load_offline_source() { :; }
converge_public_ingress_env() { :; }
write_state_json() { :; }
H
} > "$WORK/prelude.sh"

reset_box() {
  rm -rf "$WORK/data"; mkdir -p "$WORK/data/llm"
  printf 'image:\n  tag: "1.34.0"\n' > "$WORK/data/values.yaml"
  printf 'VLLM_IMAGE=vllm:a\n' > "$WORK/data/llm/.env"
  # The operator script apply_host_layer drives: records what the app would see.
  cat > "$WORK/data/switch-model.sh" <<EOF
#!/usr/bin/env bash
python3 - "$WORK/data/updates/apply.json" >> "$WORK/data/seen.log" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("converge", "status=" + d["status"], "step=" + d["step"],
      " ".join(s["id"] + ":" + s["status"] for s in d["steps"]))
PY
exit "\${CONVERGE_RC:-0}"
EOF
  chmod +x "$WORK/data/switch-model.sh"; : > "$WORK/data/llm/profiles.sh"
}
run() { # run CODE -> output ; RC = exit status
  local out rc
  out="$(bash -c "set -euo pipefail; . '$WORK/prelude.sh'; $1" 2>&1)"
  rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
jq_() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$WORK/data/updates/apply.json" "$1" 2>&1; }
steps_() { jq_ '" ".join(s["id"] + ":" + s["status"] for s in d["steps"])'; }
seen_() { grep "^$1 " "$WORK/data/seen.log" 2>/dev/null | head -1; }

echo "== an app + chart update from the channel =="
reset_box
out="$(run "chart_diff=1; app_diff=1; do_apply")"; RC=$?
check "exits 0" "$RC" "0"
check "the plan has no step this run does not take" "$(steps_)" "prepare:done app:done health:done finish:done"
check "the helm upgrade runs under 'app'" "$(seen_ roll_release)" "roll_release status=running step=app prepare:done app:running health:pending finish:pending"
check "the wait for the deployments runs under 'health'" "$(seen_ kc_wait)" "kc_wait status=running step=health prepare:done app:done health:running finish:pending"
check "the hooks run under 'finish'" "$(seen_ hooks)" "hooks status=running step=finish prepare:done app:done health:done finish:running"
check "ends in success" "$(jq_ 'd["status"]')" "success"
check "…with no step in progress" "$(jq_ 'd["step"] + "|" + d["step_started_at"]')" "|"
check "schema 2" "$(jq_ 'd["schema"]')" "2"
check "every step carries an English label" "$(jq_ '"; ".join(s["label"] for s in d["steps"])')" "Preparing; Updating the application; Starting the services; Finishing"
check "the fields of schema 1 are still there" "$(jq_ 'all(k in d for k in ("status", "message", "started_at", "finished_at", "updated_at"))')" "True"
check "started_at and finished_at are set" "$(jq_ 'bool(d["started_at"]) and bool(d["finished_at"])')" "True"

echo "== a step in progress says since when =="
reset_box
run "ensure_updates_dir; apply_plan prepare app; write_apply_json running 'applying: x'; apply_step app" >/dev/null
check "step is the one in progress" "$(jq_ 'd["step"]')" "app"
check "step_started_at is a UTC timestamp" "$(jq_ 'len(d["step_started_at"]) == 20 and d["step_started_at"].endswith("Z")')" "True"
check "the message of the run is kept across steps" "$(jq_ 'd["message"]')" "applying: x"

echo "== a USB package moving everything =="
reset_box
out="$(run "UPDATE_SOURCE=usb; chart_diff=1; app_diff=1; vllm_diff=1; host_diff=1; do_apply")"; RC=$?
check "exits 0" "$RC" "0"
check "images first, llm after the services" "$(steps_)" "images:done prepare:done app:done health:done llm:done finish:done"
check "the image archives are loaded under 'images'" "$(seen_ import_package_images)" "import_package_images status=running step=images images:running prepare:pending app:pending health:pending llm:pending finish:pending"
check "the host layer is laid down under 'prepare'" "$(seen_ stage_host_layer)" "stage_host_layer status=running step=prepare images:done prepare:running app:pending health:pending llm:pending finish:pending"
check "switch-model.sh converge runs under 'llm'" "$(seen_ converge)" "converge status=running step=llm images:done prepare:done app:done health:done llm:running finish:pending"

echo "== a host layer that could not be fetched =="
reset_box
out="$(run "host_diff=1; STAGE_RC=1; do_apply")"; RC=$?
check "exits 0" "$RC" "0"
check "the planned 'llm' step ends skipped" "$(steps_)" "prepare:done health:done llm:skipped finish:done"
check "nothing was converged" "$(seen_ converge)" ""

echo "== values.yaml converged although the diffs did not announce it =="
reset_box
out="$(run "vllm_diff=1; VALUES_CHANGE=1; do_apply")"; RC=$?
check "exits 0" "$RC" "0"
check "'app' is inserted where the run stands, before the steps to come" "$(seen_ roll_release)" "roll_release status=running step=app prepare:done app:running health:pending llm:pending finish:pending"
check "…and closes like the others" "$(steps_)" "prepare:done app:done health:done llm:done finish:done"

echo "== the helm upgrade fails =="
reset_box
out="$(run "chart_diff=1; app_diff=1; HELM_RC=1; do_apply")"; RC=$?
check "exits non-zero" "$RC" "1"
check "ends in error" "$(jq_ 'd["status"]')" "error"
check "the step it happened in is the one in error, the rest stays pending" "$(steps_)" "prepare:done app:error health:pending finish:pending"
check "no step in progress any more" "$(jq_ 'd["step"]')" ""
contains "the message points at the journal" "$(jq_ 'd["message"]')" "journalctl"

echo "== steps that only warned =="
reset_box
out="$(run "chart_diff=1; WAIT_RC=1; do_apply")"; RC=$?
check "a deployment not Available does not fail the update" "$RC|$(jq_ 'd["status"]')" "0|success"
check "…and 'health' ends as a warning" "$(steps_)" "prepare:done app:done health:warning finish:done"
reset_box
out="$(run "export CONVERGE_RC=1; vllm_diff=1; do_apply")"; RC=$?
check "a convergence that reported errors does not fail the update" "$RC|$(jq_ 'd["status"]')" "0|success"
check "…and 'llm' ends as a warning" "$(steps_)" "prepare:done health:done llm:warning finish:done"
check "the warning does not leak into the next step" "$(seen_ hooks)" "hooks status=running step=finish prepare:done health:done llm:warning finish:running"

echo "== nothing to apply =="
reset_box
out="$(run "do_apply")"; RC=$?
check "exits 0" "$RC" "0"
check "idle, with no steps" "$(jq_ 'd["status"] + "|" + str(d["steps"]) + "|" + d["step"]')" "idle|[]|"

echo "== the file stays valid JSON whatever the summary carries =="
reset_box
out="$(run "chart_diff=1; summary_line='chart \"0.11\" -> 0.12; a\\\\b'\$'\\t''c'; do_apply")"; RC=$?
check "exits 0" "$RC" "0"
check "parses, steps intact" "$(steps_)" "prepare:done app:done health:done finish:done"
check "a step the updater has no label for falls back to its id" "$(run "apply_step_label kernel")" "kernel"
check "published 0644 for the pod" "$(stat -c %a "$WORK/data/updates/apply.json")" "644"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
