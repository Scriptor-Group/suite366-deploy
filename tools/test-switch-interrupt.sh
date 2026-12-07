#!/usr/bin/env bash
# =============================================================================
# tools/test-switch-interrupt.sh — a model switch that is cut short.
#
# On promaxgb10-6452 (2026-11-25) the admin rebooted the box from the app 14
# minutes into a switch. The script died with .env on the new profile,
# values.yaml on the old one and state.json on "running", which the app then
# showed as a spinner for six days: nothing read the state again, and nothing
# knew a switch had been in flight.
#
# What this proves, on a real run of switch-model.sh with docker, helm, k3s,
# systemctl and sysctl stubbed:
#   • a switch that ends leaves no record behind;
#   • a switch stopped by SIGTERM (what systemd sends at shutdown) says so in
#     state.json and keeps its record, with the .env to roll back to;
#   • `recover` — what the box runs at every start — finishes it: the chart
#     values follow, the record goes, the state ends on "success";
#   • the same after a kill nothing could trap (a power cut);
#   • a resumed switch whose engine does not come up rolls back to the profile
#     the box was on BEFORE the interrupted run, not to the half-moved .env;
#   • a "running" with no switch in flight (a box from before the record) is
#     marked as interrupted instead of spinning for ever;
#   • one switch at a time: a second one is refused while the first holds the
#     lock, and `recover` leaves a live switch alone;
#   • a profile that downloads its own checkpoint (qwen4) fetches it BEFORE
#     any engine is stopped, and a failed download changes nothing.
#
#   tools/test-switch-interrupt.sh
# =============================================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0
ok() { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
ko() { printf '  \033[31mFAIL\033[0m %s%s\n' "$1" "${2:+ — $2}"; fail=$((fail+1)); }
check()    { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1" "expected '$3', got '$2'"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else ko "$1" "missing: $3"; fi; }
absent()   { if grep -qF -- "$3" <<<"$2"; then ko "$1" "present: $3"; else ok "$1"; fi; }

QWEN="nvidia/Qwen3.8-27B-NVFP4"; RALLM="Devanaai/RaLLM-v2.4-NVFP4"

# --- the stubs -----------------------------------------------------------------
# docker: every image is there and every container is healthy, except that
#   $BOX/hang  keeps the generative engine on "starting" (the switch waits);
#   $BOX/dead  makes it "exited" (the switch rolls back).
STUB="$WORK/stub"; mkdir -p "$STUB"
cat > "$STUB/docker" <<'STUBEOF'
#!/bin/bash
echo "docker $*" >> "$DATA_DIR/docker.log"
case "$1 $2" in
  "inspect -f")
    if [[ "$4" == suite366-vllm-llm ]]; then
      if [[ -e "$DATA_DIR/dead" ]]; then
        case "$3" in *Health*) echo none ;; *Status*) echo exited ;; *) echo img ;; esac; exit 0
      fi
      if [[ -e "$DATA_DIR/hang" ]]; then
        case "$3" in *Health*) echo starting ;; *Status*) echo running ;; *) echo img ;; esac; exit 0
      fi
    fi
    case "$3" in *Health*) echo healthy ;; *Status*) echo running ;; *) echo img ;; esac ;;
  "run --rm")
    # The checkpoint download (prefetch_checkpoint). What the engine runs
    # meanwhile is in the log: the order is what matters.
    echo "docker-run token-env=${HUGGING_FACE_HUB_TOKEN:-unset}" >> "$DATA_DIR/docker.log"
    [[ -e "$DATA_DIR/prefetch-fail" ]] && exit 1
    exit 0 ;;
  "image inspect")
    if [[ "$3" == "-f" && "$4" == *suite366.unified* ]]; then
      case "$5" in *suite-366-vllm*|*vllm-unified*) echo 1 ;; esac
    fi
    exit 0 ;;
  *) exit 0 ;;
esac
STUBEOF
cat > "$STUB/helm" <<'STUBEOF'
#!/bin/bash
echo "helm $*" >> "$DATA_DIR/docker.log"
case "$1" in
  list) echo '[{"name":"drive","chart":"drive-0.12.0"}]' ;;
esac
exit 0
STUBEOF
for c in systemctl sysctl k3s curl; do
  printf '#!/bin/bash\necho "%s $*" >> "$DATA_DIR/docker.log"; exit 0\n' "$c" > "$STUB/$c"
done
# The waits tick every 10 s on a box; here they tick fast.
printf '#!/bin/bash\nexec /usr/bin/env -i /bin/sleep 0.1\n' > "$STUB/sleep"
chmod +x "$STUB"/*

mkbox() { # mkbox DIR -> a box on qwen27b, app 1.35.1, both checkpoints on disk
  local box="$1"
  mkdir -p "$box/llm" "$box/systemd" "$box/models/hub/models--${QWEN//\//--}" "$box/models/hub/models--${RALLM//\//--}"
  cp "$REPO_ROOT/switch-model.sh" "$box/"
  cp -r "$REPO_ROOT/llm/." "$box/llm/"
  cat > "$box/llm/.env" <<ENV
VLLM_IMAGE=vllm/vllm-openai:v0.30.0
PROXY_IMAGE=nginx:1.31-alpine
VLLM_API_KEY=sk-test
MODELS_DIR=$box/models
BIND_IP=10.99.0.1
LLM_PROFILE=qwen27b
LLM_MODEL=$QWEN
EMBED_MODEL=Qwen/Qwen3-VL-Embedding-8B
LLM_PORT=8001
EMBED_PORT=8002
PROXY_PORT=8000
ENV
  cat > "$box/values.yaml" <<VAL
image:
  tag: "1.35.1"
config:
  VLLM_MODEL_HIGH: "$QWEN"
  VLLM_MODEL_LIGHT: "$QWEN"
  VLLM_MODEL_VISION: "$QWEN"
  VLLM_MAX_CONTEXT_WINDOW: "200000"
  VLLM_MODEL_EMBEDDING: "Qwen/Qwen3-VL-Embedding-8B"
  VLLM_MODEL_TRANSCRIPTION: "Qwen/Qwen3-ASR-1.7B"
VAL
}
swenv() { # swenv BOX -> the environment switch-model.sh runs in, exported
  export PATH="$STUB:$PATH" DATA_DIR="$1" SYSTEMD_DIR="$1/systemd" KUBECONFIG_PATH="$1/k3s.yaml" \
         VLLM_SYSCTL_FILE="$1/sysctl.conf" LLM_STATE_DIR="$1/llm-state" SWITCH_MODEL_SELFTEST=1
}
sw() { # sw BOX ARGS… -> output of switch-model.sh on that box
  local box="$1"; shift
  ( swenv "$box"; exec bash "$box/switch-model.sh" "$@" 2>&1 )
}
st()   { python3 -c "import json;d=json.load(open('$1/llm-state/state.json'))['switch'];print(d['$2'])" 2>/dev/null; }
envv() { sed -n "s/^$2=//p" "$1/llm/.env" | head -1; }
chartv() { sed -n 's/^  VLLM_MODEL_HIGH: "\(.*\)"/\1/p' "$1/values.yaml"; }
wait_for() { # wait_for SECONDS COMMAND… -> 0 once the command succeeds
  local n=$(( $1 * 10 )); shift
  while (( n-- > 0 )); do "$@" >/dev/null 2>&1 && return 0; /bin/sleep 0.1; done
  return 1
}
# How many of the two files a switch in flight keeps beside .env are there.
leftovers() { local n=0 f; for f in "$1/llm/.switch-pending" "$1/llm/.env.before-switch"; do [[ -e "$f" ]] && n=$((n + 1)); done; echo "$n"; }
waiting() { [[ "$(st "$1" message)" == "waiting for the rallm engine (starting)" ]]; }
# After a SIGKILL the lock outlives the script by the command it was running
# (a `sleep`, here 0.1 s, holds the inherited descriptor): wait for it.
lock_free() { ( exec 9>>"$1/llm/.switch.lock" && flock -n 9 ); }
killed() { kill -KILL "$HUNG"; wait "$HUNG" 2>/dev/null; wait_for 10 lock_free "$1" || ko "the lock is released after the kill"; }
# Start a switch to rallm whose engine never reports healthy, and hand back its
# pid once it is in the wait loop — where the box of 2026-11-25 was cut.
start_hung() { # start_hung BOX -> PID in $HUNG
  : > "$1/hang"
  # exec in the background subshell itself: the pid the test signals must be
  # the script's own, not a shell waiting on it.
  ( swenv "$1"; exec bash "$1/switch-model.sh" rallm > "$1/switch.out" 2>&1 ) &
  HUNG=$!
  wait_for 20 waiting "$1" || ko "the switch reaches its wait loop" "$(tail -3 "$1/switch.out")"
}

# --- 1. a switch that ends -------------------------------------------------------
echo "== a switch that runs to its end =="
B="$WORK/done"; mkbox "$B"
out="$(sw "$B" rallm)"; rc=$?
check "exits 0" "$rc" "0"
check "state: success" "$(st "$B" status)/$(st "$B" target)" "success/rallm"
check ".env is on rallm" "$(envv "$B" LLM_PROFILE)" "rallm"
check "the chart values follow" "$(chartv "$B")" "$RALLM"
check "no record of a switch in flight is left" "$(leftovers "$B")" "0"

# --- 2. SIGTERM, as at shutdown ----------------------------------------------------
echo "== a switch stopped by SIGTERM (the reboot button) =="
B="$WORK/term"; mkbox "$B"; start_hung "$B"
check "while it runs: state running" "$(st "$B" status)" "running"
check "…and a record of the switch in flight" "$(sed -n 1p "$B/llm/.switch-pending" 2>/dev/null)" "rallm"
check "…root-only" "$(stat -c %a "$B/llm/.switch-pending" 2>/dev/null)" "600"
# A second switch, and a recover, while the first one is alive.
out="$(sw "$B" gemma)"; rc=$?
check "a second switch is refused" "$rc" "1"
contains "…with the reason" "$out" "another model switch"
check "…and the state still belongs to the first" "$(st "$B" status)/$(st "$B" target)" "running/rallm"
out="$(sw "$B" recover)"; rc=$?
check "recover leaves a live switch alone" "$rc/$(grep -c 'nothing to recover' <<<"$out")" "0/1"
kill -TERM "$HUNG"; wait "$HUNG"; rc=$?
check "the switch exits on the signal" "$rc" "143"
check "state: error, not a spinner" "$(st "$B" status)/$(st "$B" target)" "error/rallm"
contains "…that says the box finishes it at its next start" "$(st "$B" message)" "finished when the box starts again"
check "the record is kept" "$(sed -n 1p "$B/llm/.switch-pending" 2>/dev/null)" "rallm"
check ".env has moved (the engine was starting)" "$(envv "$B" LLM_PROFILE)" "rallm"
check "the .env to roll back to is kept, and is the one from before" "$(sed -n 's/^LLM_PROFILE=//p' "$B/llm/.env.before-switch" 2>/dev/null)" "qwen27b"
check "the chart values have not moved" "$(chartv "$B")" "$QWEN"

echo "== …and the next start finishes it =="
rm -f "$B/hang"; : > "$B/docker.log"
out="$(sw "$B" recover)"; rc=$?
check "recover exits 0" "$rc" "0"
contains "it says what it is finishing" "$out" "A switch to rallm was interrupted"
check "state: success" "$(st "$B" status)/$(st "$B" target)" "success/rallm"
check "the chart values follow" "$(chartv "$B")" "$RALLM"
contains "the engine was recreated on the profile" "$(cat "$B/docker.log")" "docker compose up -d --force-recreate vllm-llm"
contains "the release was rolled" "$(cat "$B/docker.log")" "helm upgrade --install drive"
check "nothing is left to finish" "$(leftovers "$B")" "0"
out="$(sw "$B" recover)"
contains "a second recover has nothing to do" "$out" "nothing to recover"
check "…and does not touch the state" "$(st "$B" status)" "success"

# --- 3. a kill nothing traps (a power cut) -------------------------------------------
echo "== a switch killed outright (a power cut) =="
B="$WORK/kill"; mkbox "$B"; start_hung "$B"
killed "$B"
check "state is still 'running' — the lie the app showed for six days" "$(st "$B" status)" "running"
rm -f "$B/hang"
out="$(sw "$B" recover)"; rc=$?
check "recover finishes it" "$rc/$(st "$B" status)/$(st "$B" target)/$(chartv "$B")" "0/success/rallm/$RALLM"

# --- 4. the resumed engine does not come up ------------------------------------------
echo "== a resumed switch whose engine does not come up =="
B="$WORK/dead"; mkbox "$B"; start_hung "$B"
killed "$B"
rm -f "$B/hang"; : > "$B/dead"
out="$(sw "$B" recover)"; rc=$?
check "recover exits 1" "$rc" "1"
check "…rolled back to the profile from BEFORE the interrupted run" "$(envv "$B" LLM_PROFILE)/$(envv "$B" LLM_MODEL)" "qwen27b/$QWEN"
check "state: error" "$(st "$B" status)" "error"
contains "…naming the profile it came back to" "$(st "$B" message)" "rolled back to qwen27b"
check "the chart values never moved" "$(chartv "$B")" "$QWEN"
check "the switch is over: nothing for the next start" "$(leftovers "$B")" "0"

# --- 5. "running" with no switch in flight -------------------------------------------
echo "== a 'running' nobody is running (a box from before the record) =="
B="$WORK/legacy"; mkbox "$B"
sw "$B" publish-state >/dev/null
sed -i 's/"switch": {"status": "idle", "target": ""/"switch": {"status": "running", "target": "rallm"/' "$B/llm-state/state.json"
check "(the fixture says running)" "$(st "$B" status)/$(st "$B" target)" "running/rallm"
out="$(sw "$B" recover)"; rc=$?
check "recover exits 0" "$rc" "0"
check "state: error" "$(st "$B" status)/$(st "$B" target)" "error/rallm"
contains "…that says what happened" "$(st "$B" message)" "interrupted by a restart of the box"
check ".env is left alone" "$(envv "$B" LLM_PROFILE)" "qwen27b"
absent "nothing was recreated" "$(cat "$B/docker.log")" "force-recreate"

# --- 6. the record names a profile this box no longer has -----------------------------
echo "== a record for a profile that no longer exists =="
B="$WORK/gone"; mkbox "$B"
printf 'no-such-profile\nadmin@example.test\n2026-11-25T17:20:00+01:00\n0\n' > "$B/llm/.switch-pending"
out="$(sw "$B" recover)"; rc=$?
check "recover exits 1" "$rc" "1"
check "the record is dropped" "$([[ -e "$B/llm/.switch-pending" ]] && echo there || echo gone)" "gone"
check "state: error" "$(st "$B" status)" "error"

# --- 7. the unit that runs it -----------------------------------------------------------
echo "== the boot-time unit =="
B="$WORK/units"; mkbox "$B"
out="$(sw "$B" converge)"; rc=$?
check "converge exits 0" "$rc" "0"
U="$(cat "$B/systemd/suite366-llm-switch-recover.service" 2>/dev/null)"
contains "the unit runs recover" "$U" "ExecStart=$B/switch-model.sh recover"
contains "…after the stack and the cluster are back" "$U" "After=docker.service suite366-vllm.service k3s.service"
contains "…at every start" "$U" "WantedBy=multi-user.target"
contains "…without a start timeout (a first download is an hour)" "$U" "TimeoutStartSec=0"
contains "it is enabled" "$(cat "$B/docker.log")" "systemctl enable suite366-llm-switch-recover.service"
contains "the app's trigger unit is still written" "$(cat "$B/systemd/suite366-llm-switch.path" 2>/dev/null)" "PathExists=$B/llm-state/switch-requested"

# --- 8. a first switch to a profile that downloads its own checkpoint ------------------
# A client box, 2026-12-07: a switch to qwen4 stopped qwen27b, then waited an hour
# for an engine that was downloading 60 GB (and getting 0 bytes), then rolled
# back. The checkpoint is now fetched first, while the current model serves.
echo "== a first switch to qwen4: the checkpoint first, the engine after =="
Q4="Qwen/Qwen4-35B-A3B-FP8"
B="$WORK/prefetch"; mkbox "$B"
# The models--… directory keeps the disk check off the test machine's own disk.
mkdir -p "$B/models/hub/models--${Q4//\//--}"; echo "HF_TOKEN=hf_TESTSECRET" >> "$B/llm/.env"
out="$(sw "$B" qwen4 --dry-run)"
contains "the plan says when the checkpoint is fetched" "$out" "checkpoint: fetched first, in suite366-llm-prefetch"
out="$(sw "$B" qwen4)"; rc=$?
L="$(cat "$B/docker.log")"
check "exits 0" "$rc/$(st "$B" status)/$(envv "$B" LLM_PROFILE)" "0/success/qwen4"
contains "the download runs serve-llm.sh in download-only mode" "$L" "-e LLM_DOWNLOAD_ONLY=1 -e LLM_PROFILE=qwen4 -e LLM_MODEL=$Q4"
contains "…from the profile's own image" "$L" "--entrypoint /bin/bash vllm/vllm-openai@sha256:"
contains "…on the box's checkpoints" "$L" "-v $B/models:/root/.cache/huggingface"
contains "the token reaches it through the environment" "$L" "docker-run token-env=hf_TESTSECRET"
absent "…never on docker's argv" "$(grep -v '^docker-run token-env' <<<"$L")" "hf_TESTSECRET"
first_run="$(grep -n 'docker run --rm' <<<"$L" | head -1 | cut -d: -f1)"
first_stop="$(grep -n -E 'rm -sf vllm-stt|force-recreate vllm-llm' <<<"$L" | head -1 | cut -d: -f1)"
if [[ -n "$first_run" && -n "$first_stop" && "$first_run" -lt "$first_stop" ]]; then
  ok "the checkpoint is fetched BEFORE any engine is stopped"
else
  ko "the checkpoint is fetched BEFORE any engine is stopped" "download at line ${first_run:-none}, first stop at line ${first_stop:-none}"
fi

echo "== …and a download that fails changes nothing =="
B="$WORK/prefetch-fail"; mkbox "$B"
mkdir -p "$B/models/hub/models--${Q4//\//--}"; : > "$B/prefetch-fail"
out="$(sw "$B" qwen4)"; rc=$?
L="$(cat "$B/docker.log")"
check "exits 1" "$rc" "1"
check ".env is still on qwen27b" "$(envv "$B" LLM_PROFILE)" "qwen27b"
absent "no engine was stopped or recreated" "$L" "force-recreate"
absent "…not even the transcription engine" "$L" "rm -sf vllm-stt"
check "state: error" "$(st "$B" status)/$(st "$B" target)" "error/qwen4"
contains "…that says the current model is unchanged" "$(st "$B" message)" "could not be downloaded; the current model is unchanged"
check "no record of a switch in flight" "$(leftovers "$B")" "0"
check "the chart values never moved" "$(chartv "$B")" "$QWEN"

echo "== a profile that leaves the download to vllm serve fetches nothing ahead =="
B="$WORK/noprefetch"; mkbox "$B"
sw "$B" rallm >/dev/null
absent "no download container for rallm" "$(cat "$B/docker.log")" "docker run --rm"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
