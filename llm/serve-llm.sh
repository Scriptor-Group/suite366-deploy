#!/usr/bin/env bash
# Entrypoint of the vllm-llm container. ONE script for the seven profiles,
# because the compose must not change when the operator switches model:
# everything profile-specific lives here and in llm/profiles.sh. Five profiles
# run the unified image (llm/unified/), Flash-Next and Qwen4 each their own.
#
# Split of responsibilities:
#   llm/profiles.sh  (host)      model id, image, memory budgets, context window
#   this file        (container) the vLLM flags and env each model needs
#
# Every flag below was measured on the test Spark; the reasoning is in
# docker-compose.yml and the README. Do not "harmonise" the five lists: they
# are five validated recipes, not one recipe with variables.
set -euo pipefail
: "${LLM_PROFILE:?}" "${LLM_MODEL:?}" "${LLM_MAX_MODEL_LEN:?}" "${LLM_MAX_NUM_SEQS:?}" "${LLM_GPU_MEM_UTIL:?}"

# Downloads go over plain HTTPS, not Xet. hf_xet is the Hub's chunked transfer
# client (in both images: 1.6.0 in the unified one, 1.8.0 in Qwen4's), and some
# networks reset its TLS connections to cas-server.xethub.hf.co while letting
# every other client through. Seen on a client box (2026-12-07): the exact
# ClientHello hf_xet sends, replayed from the box, was reset 3 times out of 3;
# the same bytes from two other networks got an answer; curl, Python's own
# HTTPS, uv and openssl all went through from the box. The engine's download
# sat through the switch's whole hour with 0 bytes on disk. With Xet off the
# same 60 GB came from the Hub's bridge in ~25 min. An environment that sets
# the variable keeps its value.
export HF_HUB_DISABLE_XET="${HF_HUB_DISABLE_XET:-1}"

# LLM_DOWNLOAD_ONLY=1: fetch the checkpoint, then exit 0 without serving.
# switch-model.sh runs this script that way, in a throwaway container, BEFORE
# it stops the running engine (prefetch_checkpoint there): a first switch to
# Qwen4 used to download its 60 GB inside the new engine, with the previous one
# already gone and the switch's 60-minute deadline running — an hour without a
# model and a rollback on that client box. Only the recipes that download
# their own checkpoint (`hf download` below: qwen4, flash-next; LLM_P_PREFETCH
# in profiles.sh) fetch anything here; the others leave it to `vllm serve`.
# Every recipe calls this right before its `exec vllm serve`: a container
# started to download never starts an engine.
download_only_exit() { # download_only_exit WHAT -> exits 0 on a download-only run
  [[ "${LLM_DOWNLOAD_ONLY:-}" == 1 ]] || return 0
  echo ">> download only, not serving: $1"
  exit 0
}

# A checkpoint that is on disk must not wait for the Hugging Face Hub: when the
# Hub does not answer, serve what the disk holds (hf-offline.sh says why, and
# what a boot without it cost). Guarded: a container created before the compose
# mounted that file has this script and not the other — it starts as it used to.
# Not for qwen4: it serves a pinned snapshot by its path and asks the Hub
# nothing once that snapshot is on disk (its recipe below).
hf_offline_lib="$(dirname "${BASH_SOURCE[0]}")/hf-offline.sh"
if [[ -f "$hf_offline_lib" && "$LLM_PROFILE" != qwen4 ]]; then
  # shellcheck source=llm/hf-offline.sh
  source "$hf_offline_lib"
  hf_offline_unless_hub "$LLM_MODEL"
fi

# Shared by the five: bind, budgets, and the fact that the app never sends
# video (not reserving encoder budget for it). The video limit is a no-op on a
# text-only model (orcasaq), vLLM ignores it there.
#
# --enable-prompt-tokens-details: usage.prompt_tokens_details.cached_tokens in
# every response, i.e. how much of the prompt the prefix cache served. A flag
# of the OpenAI front end, not of the engine: it changes what the usage block
# reports and nothing about how a model is loaded or run, which is why it is
# here and not in a recipe. It used to be on qwen27b alone, so a box on
# orcasaq-batch — the profile whose long shared prefixes make that number
# worth reading — answered without it.
common=(
  --host 0.0.0.0 --port 8000
  --served-model-name "$LLM_MODEL"
  --max-model-len "$LLM_MAX_MODEL_LEN"
  --max-num-seqs "$LLM_MAX_NUM_SEQS"
  --gpu-memory-utilization "$LLM_GPU_MEM_UTIL"
  --enable-chunked-prefill
  --enable-prefix-caching
  --enable-prompt-tokens-details
  --limit-mm-per-prompt.video=0
)

case "$LLM_PROFILE" in

  # --- Qwen3.8-27B-NVFP4 — dense hybrid, the vLLM recipe's GB10 profile ------
  # rallm is the same recipe: RaLLM is that model fine-tuned, merged and
  # quantised with the same ModelOpt recipe — same tensors, same mixed
  # NVFP4/FP8 layout, the base model's MTP head, and a chat template that
  # renders the same prompts (the tool calls stay in qwen3_xml's format).
  qwen27b|rallm)
    # No --quantization: the ModelOpt mixed NVFP4/FP8 recipe is read from
    # hf_quant_config.json. No --trust-remote-code: config.json carries no
    # auto_map, vLLM's own handler loads this architecture.
    download_only_exit "vllm serve downloads $LLM_MODEL itself — nothing to fetch ahead"
    exec vllm serve "$LLM_MODEL" "${common[@]}" \
      --kv-cache-dtype fp8 \
      --max-num-batched-tokens 8192 \
      --async-scheduling \
      --load-format fastsafetensors \
      --reasoning-parser qwen3 \
      --enable-auto-tool-choice --tool-call-parser qwen3_xml \
      --default-chat-template-kwargs '{"enable_thinking": false}' \
      --speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":${LLM_MTP_TOKENS:-3}}"
    ;;

  # --- Qwen4-35B-A3B-FP8 — MoE 35B, 3B active, on vLLM's Qwen4 build ----------
  qwen4)
    # ONE revision of the checkpoint, served from the disk by its path. The
    # checkpoint brings Python that vLLM runs (--trust-remote-code: the
    # tokenizer and the processor): pinning the commit means the box runs the
    # files that were read on 2026-12-04, and never whatever the repository
    # holds the day the container restarts. A path, not the repo id: served that way vLLM asks
    # the Hub nothing at start (HF_HUB_OFFLINE below), so a box that boots
    # before its network serves — what hf-offline.sh does for the others.
    # Moving to a newer revision is a change to this line, measured first.
    QWEN4_REVISION="4d35041fcd017a5608bd83bb65388757919d029c"
    HF_HOME="${HF_HOME:-/root/.cache/huggingface}"
    snap="$HF_HOME/hub/models--${LLM_MODEL//\//--}/snapshots/$QWEN4_REVISION"

    complete() { # every shard the index names is present (a download that was cut leaves a hole)
      [[ -f "$snap/config.json" && -f "$snap/model.safetensors.index.json" ]] || return 1
      python3 - "$snap" <<'PY'
import json, os, sys
snap = sys.argv[1]
files = set(json.load(open(os.path.join(snap, "model.safetensors.index.json")))["weight_map"].values())
sys.exit(0 if all(os.path.exists(os.path.join(snap, f)) for f in files) else 1)
PY
    }

    if ! complete; then
      echo ">> $LLM_MODEL@${QWEN4_REVISION:0:12} is not (fully) on disk — downloading (one-time, ~57 GB; resumes where a previous try stopped)"
      HF_HUB_OFFLINE=0 hf download "$LLM_MODEL" --revision "$QWEN4_REVISION"
      complete || { echo ">> the download ended without every shard — see above" >&2; exit 1; }
    fi
    echo ">> checkpoint: $snap"
    download_only_exit "$LLM_MODEL@${QWEN4_REVISION:0:12} is complete on disk"
    export HF_HUB_OFFLINE=1

    # The HTTP front end vLLM wrote in Rust for this build: the one the model's
    # recipe runs and the one measured. The Python front end was measured too
    # (2026-12-04): the agents score the same, no reason to leave the recipe.
    export VLLM_USE_RUST_FRONTEND=1

    # `--model` is the snapshot PATH, so `common` is expanded after it and
    # --served-model-name (in common) restores the id the app knows.
    #
    # No --quantization: the FP8 scheme is read from the checkpoint.
    # --quantization-config moe=mxfp4 requantises the routed experts when they
    # load (24.0 GiB instead of 37.4, loaded in 91 s): what makes a 1M-token KV
    # cache fit next to the embed and the transcription engine, and the faster
    # of the two — as shipped, the FP8 experts ran ~3x slower on this GPU.
    #
    # --kv-cache-memory-bytes: 14 GiB of fp8 KV = 1,066,531 tokens, 4.07 full
    # 262k requests for the six seats. Explicit, so vLLM skips the profiling
    # that sizes the cache from whatever is free when it starts. The sparse
    # attention's indexer keeps its own cache: fp8 as well. An NVFP4 KV cache
    # does not start on this GPU with this build (its kernel sources are not
    # in the image).
    #
    # Thinking is OFF by default, as for the other profiles: the app asks for
    # it per request (`reasoning_effort`: low, high or xhigh — this template
    # refuses `medium`), on agent turns. Qwen ships the model thinking by
    # default; served that way, a short request sent without an effort
    # (measured: a 20-token warm-up, 60-token follow-ups) comes back empty,
    # its budget spent on the reasoning.
    #
    # The MTP head drafts 3 tokens and shares the indexer's selection across
    # its iterations, as in Qwen's recipe. No --max-num-batched-tokens, no
    # --async-scheduling, no fastsafetensors: the other recipes' values were
    # not measured on this engine.
    exec vllm serve "$snap" "${common[@]}" \
      --trust-remote-code \
      --quantization-config '{"moe": "mxfp4"}' \
      --kv-cache-memory-bytes 15032385536 \
      --kv-cache-dtype fp8 \
      --attention-config.indexer_kv_dtype fp8 \
      --reasoning-parser qwen4 \
      --enable-auto-tool-choice --tool-call-parser qwen4 \
      --default-chat-template-kwargs '{"enable_thinking": false}' \
      --speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":${LLM_MTP_TOKENS:-3},\"index_share_for_mtp_iteration\":true}"
    ;;

  # --- OrcaSAQ-2-27B — Qwen3.8-27B in a 3.2-bit EXL3 trellis ------------------
  # orcasaq-batch is the same recipe: what differs (the share, the slots, the
  # side engines) comes in through the budgets above and llm/profiles.sh.
  orcasaq|orcasaq-batch)
    # The same recipe as qwen27b, minus what the format changes. No
    # --quantization: config.json says `exl3` and the orcasaq2 plugin baked into
    # the image (llm/exl3/) registers that method when vLLM loads its plugins.
    # No --load-format fastsafetensors: the plugin captures each shard through
    # vLLM's default loader, and 12 GB load in 56 s that way — not worth
    # validating a second loader. Text-only checkpoint: no vision tower to
    # budget for.
    download_only_exit "vllm serve downloads $LLM_MODEL itself — nothing to fetch ahead"
    exec vllm serve "$LLM_MODEL" "${common[@]}" \
      --kv-cache-dtype fp8 \
      --max-num-batched-tokens 8192 \
      --async-scheduling \
      --reasoning-parser qwen3 \
      --enable-auto-tool-choice --tool-call-parser qwen3_xml \
      --default-chat-template-kwargs '{"enable_thinking": false}' \
      --speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":${LLM_MTP_TOKENS:-3}}"
    ;;

  # --- Qwen3.8-Flash-Next-NVFP4 — n-gram table mmap-ed from the NVMe ---------
  flash-next)
    # The patch set's knobs (blazux scripts/serve.sh defaults, v0.29 base).
    # Set HERE and not in the compose: VLLM_NVFP4_GEMM_BACKEND and friends are
    # read by every profile's engine, and forcing them on the other two would
    # cost them their native kernels.
    export VLLM_PLE_MMAP=1                  # table served from the NVMe, never loaded
    export VLLM_PLE_MMAP_WORKERS=32
    export VLLM_PLE_MMAP_PREWARM=0
    export VLLM_PLE_MMAP_MADVISE=random     # no readahead on 16-row gathers
    export VLLM_PLE_MMAP_FAST_ROWS=0
    export VLLM_QSA_EXACT_TOPK=0
    export VLLM_QSA_DET_TOPK=1              # stock persistent_topk is non-deterministic on GB10
    export VLLM_QSA_DET_LIB=/opt/llm/kernel-det/_C_det.so
    export VLLM_MTP_DRAFT_VOCAB=/opt/llm/draft_vocab_65536.npy
    export VLLM_FP8_PAD_M4=0
    export VLLM_USE_FLASHINFER_SAMPLER=1
    export VLLM_ALLOW_LONG_MAX_MODEL_LEN=0

    # The mmap patch opens the checkpoint's own shards and refuses an HF id
    # ("point --model at the downloaded snapshot"), so resolve the snapshot
    # directory here. First boot downloads ~133 GB (25 min at 85 MB/s).
    HF_HOME="${HF_HOME:-/root/.cache/huggingface}"
    repo="$HF_HOME/hub/models--${LLM_MODEL//\//--}"

    snapshot() { # -> the snapshot directory refs/main points at, or nothing
      local rev; rev="$(cat "$repo/refs/main" 2>/dev/null || true)"
      [[ -n "$rev" && -d "$repo/snapshots/$rev" ]] && printf '%s' "$repo/snapshots/$rev"
    }
    complete() { # every file the index names is present (a resumed download can leave a hole)
      local snap="$1"
      [[ -f "$snap/model.safetensors.index.json" && -f "$snap/tokenizer.json" ]] || return 1
      python3 - "$snap" <<'PY'
import json, os, sys
snap = sys.argv[1]
files = set(json.load(open(os.path.join(snap, "model.safetensors.index.json")))["weight_map"].values())
sys.exit(0 if all(os.path.exists(os.path.join(snap, f)) for f in files) else 1)
PY
    }

    snap="$(snapshot || true)"
    if [[ -z "$snap" ]] || ! complete "$snap"; then
      echo ">> $LLM_MODEL is not (fully) on disk — downloading (one-time, ~133 GB)"
      HF_HUB_OFFLINE=0 hf download "$LLM_MODEL"
      snap="$(snapshot)"
    fi
    echo ">> checkpoint: $snap"
    download_only_exit "$LLM_MODEL is on disk"
    export VLLM_PLE_MMAP_DIR="$snap"

    # torch.compile splitting ops for the v0.29 base: the recipe's list plus the
    # mmap lookup op the patch registers, so the n-gram gather stays outside the
    # compiled/captured graph (it reads from the page cache).
    SPLIT='["vllm::unified_attention_with_output","vllm::unified_mla_attention_with_output","vllm::mamba_mixer2","vllm::mamba_mixer","vllm::short_conv","vllm::qwen4_exp_compute_ple_ngram_ids","vllm::qwen4_exp_ple_short_conv","vllm::qwen4_exp_qsa_with_output","vllm::linear_attention","vllm::qwen_gdn_attention_core","vllm::qwen_gdn_attention_core_fused_norm_packed","vllm::sparse_attn_indexer","vllm::ple_mmap_lookup_ids"]'

    # `--model` is the snapshot PATH here, so `common` is expanded after it and
    # --served-model-name (in common) restores the id the app and the database
    # know. fastsafetensors is NOT used: the mmap patch hooks the default loader.
    exec vllm serve "$snap" "${common[@]}" \
      --load-format safetensors \
      --max-num-batched-tokens 8192 \
      -cc.cudagraph_mode=PIECEWISE -cc.splitting_ops="$SPLIT" \
      --no-enable-flashinfer-autotune --kv-cache-dtype auto \
      --reasoning-parser qwen3 \
      --enable-auto-tool-choice --tool-call-parser qwen3_coder \
      --default-chat-template-kwargs '{"enable_thinking": false}' \
      --speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":${LLM_MTP_TOKENS:-2}}"
    ;;

  # --- Gemma-4-26B-A4B-NVFP4 — what the appliance shipped with ---------------
  gemma)
    # On the unified image (vLLM 0.30) the native FlashInfer MoE FP4 kernels
    # load and run: the Marlin pin the 0.19 nightly needed (two env knobs and
    # --moe-backend marlin) is gone, measured at the same 30 t/s either way.
    # --quantization=modelopt is required: auto-detection loads the checkpoint
    # but skips the MoE optimisations. The chat template is mandatory for
    # --tool-call-parser=gemma4 (without it vLLM crashes at boot).
    #
    # --disable-hybrid-kv-cache-manager: vLLM 0.30 puts Gemma 4's
    # sliding-window layers in a KV group of their own, and with that manager
    # a prefix-cache lookup never converges for this model — the second turn
    # of a 36k-token conversation re-prefilled everything (15 s) instead of
    # hitting the cache (0.4 s), text-only or not. Off, the layout is the one
    # the 0.19 nightly used (every layer full-attention in the cache, ~313k
    # tokens of KV at 0.45 instead of ~3M) and the hit is back. Measured
    # 2026-10-06; re-test before removing on a newer base.
    download_only_exit "vllm serve downloads $LLM_MODEL itself — nothing to fetch ahead"
    exec vllm serve "$LLM_MODEL" "${common[@]}" \
      --trust-remote-code \
      --dtype auto \
      --quantization modelopt \
      --disable-hybrid-kv-cache-manager \
      --kv-cache-dtype fp8 \
      --async-scheduling \
      --chat-template /app/tool_chat_template_gemma4.jinja \
      --enable-auto-tool-choice --tool-call-parser gemma4 --reasoning-parser gemma4
    ;;

  *)
    echo "unknown LLM_PROFILE: $LLM_PROFILE" >&2
    exit 64
    ;;
esac
