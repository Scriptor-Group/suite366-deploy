# shellcheck shell=bash
# =============================================================================
# llm/profiles.sh — the seven profiles the appliance can serve (six generative
# models, one of them twice), and the two side engines — embeddings and
# transcription — that ride along with the profiles that leave room for them.
#
# SINGLE source of truth, sourced by two callers that cannot share code
# otherwise: lib/config.sh at install time, and switch-model.sh on a running
# box (a standalone script, no lib/). Keep it dependency-free: no logging
# helpers, no `set -e` assumptions, pure parameter assignment.
#
# A profile is the whole recipe, not just a model id. They differ in the
# share of the unified pool they can take, the context they can actually seat
# and which side engines run next to them — every number here was measured on
# the test Spark and the reasoning lives next to it. The vLLM FLAGS live in llm/serve-llm.sh, which runs inside
# the container; this file is the host-side table.
#
# Images: every profile but Flash-Next and Qwen4, the transcription engine and
# the embed run ONE image, the unified one (llm/unified/Dockerfile), published
# by CI and pulled by the box, or built on the box from the same Dockerfile
# when the box only has a plain upstream image. Flash-Next keeps an image of
# its own (llm/flash-next/, a patch set pinned to vLLM v0.29.0), and Qwen4 runs
# the upstream image vLLM published for it, pinned by digest (LLM_QWEN4_IMAGE).
# =============================================================================

# Order matters: it is the order the operator sees in `switch-model.sh --list`.
LLM_PROFILES="qwen27b rallm qwen4 orcasaq orcasaq-batch flash-next gemma"

llm_profile_known() { # llm_profile_known KEY
  case " $LLM_PROFILES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# What a FRESH box serves when nobody names a profile (qwen27b until
# 2026-12-24). A box that already runs one keeps it, including when install.sh
# is run again on it: lib/config.sh reads llm/.env before it reads this.
# shellcheck disable=SC2034  # read by lib/config.sh and switch-model.sh
LLM_PROFILE_DEFAULT="qwen4"

# Deprecated: still served, still one switch away, supported on the boxes that
# run them — but not what a box should be moved to. The app shows a badge on
# them (state.json `deprecated`, switch-model.sh) and `list` says so.
LLM_PROFILES_DEPRECATED="qwen27b rallm orcasaq flash-next gemma"
llm_profile_deprecated() { # llm_profile_deprecated KEY
  case " $LLM_PROFILES_DEPRECATED " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# --- Embeddings ----------------------------------------------------------------
# The second vLLM, Qwen3-VL-Embedding-8B in pooling mode on /v1/embeddings: what
# the app's document search and knowledge indexing call. ~20 GiB resident
# (0.20 of the pool to clear vLLM's start-up check, a 4 GiB KV budget in the
# compose). Every profile serves it except the one that exists to take its
# memory (orcasaq-batch): LLM_P_EMBED says which. Behind a compose profile like
# the transcription engine, so that a switch can take it down and bring it back
# (llm_compose_profiles writes COMPOSE_PROFILES). The model id itself stays
# EMBED_MODEL in llm/.env — the same for every profile that serves one.
LLM_EMBED_MODEL_DEFAULT="Qwen/Qwen3-VL-Embedding-8B"
llm_compose_profiles() { # llm_compose_profiles EMBED_FLAG STT_MODEL -> COMPOSE_PROFILES for .env
  local out=""
  [[ "${1:-1}" == "1" ]] && out="embed"
  [[ -n "${2:-}" ]] && out="${out:+$out,}stt"
  printf '%s' "$out"
}

# --- Transcription (speech-to-text) -------------------------------------------
# A THIRD vLLM next to the generative one and the embed, on the OpenAI
# `/v1/audio/transcriptions` route the app already speaks (dictation, voice
# reports, meeting notes — serveur/src/lib/agents/transcription-client.ts).
# Qwen3-ASR-1.7B: 2.35B parameters, 4.4 GiB of BF16 weights, 30 languages with
# automatic detection, 4.75 % WER on FLEURS French (Whisper-large-v3: 6.31), and
# vLLM passes the app's vocabulary `prompt` to it as context — Voxtral's route
# drops it, which is why Voxtral lost despite a better French score.
#
# Only the profiles that leave the room get it. qwen27b runs at 86/121 GiB with
# the two other vLLMs up and at 97/121 with this one added (measured 2026-09-22:
# 4.5 GiB of weights loaded in 43 s, ~10 GiB resident in all, 35 s of French
# transcribed in 2.9 s through the proxy, 5 s in 0.5 s); flash-next sits at
# 116/121 with swap in use (no); gemma and orcasaq were measured next to it on
# 2026-09-25 (the numbers sit in their blocks below). One transcription model
# for now: a profile names it, or leaves LLM_P_STT_MODEL empty and the switch
# takes the container down.
LLM_STT_MODEL_DEFAULT="Qwen/Qwen3-ASR-1.7B"
# Budgets, the same for every profile that serves it. With the KV budget
# explicit, the fraction only has to clear vLLM's start-up check (free memory
# >= fraction x total): 0.10 = 12 GiB. KV: ~112 KiB per token on this 28-layer,
# 8-KV-head decoder, so 2 GiB seats ~18k tokens; a 30 s window is ~400 audio
# tokens plus its transcript, and the route splits longer audio into 30 s
# windows itself (llm/stt/Dockerfile explains the chunking). max_model_len has
# to stay UNDER what the KV budget seats, or vLLM refuses to start.
LLM_STT_GPU_MEM_UTIL="0.10"
LLM_STT_KV_CACHE_BYTES="2147483648"
LLM_STT_MAX_MODEL_LEN="8192"
LLM_STT_MAX_NUM_SEQS="8"


# --- The unified image ---------------------------------------------------------
# llm/unified/Dockerfile = the official image + exllamav3 and the EXL3 plugin
# (OrcaSAQ), + the audio extras (transcription), + Gemma 4's chat template. CI
# publishes it as ghcr.io/scriptor-group/suite-366-vllm:<base tag>-u<rev> and
# the channel names it in vllm_image; a box whose VLLM_IMAGE is a plain upstream
# image (offline package, older channel) builds the same Dockerfile itself under
# the tag llm_unified_image gives. The label is how the host side tells the two
# apart (lib/vllm.sh, switch-model.sh). Bump the revision whenever anything under
# llm/unified/ changes: it is in both tags, and the tag is what makes a box
# rebuild and the workflow publish.
LLM_UNIFIED_IMAGE_REV="1"
LLM_UNIFIED_LABEL="suite366.unified"
LLM_UNIFIED_REGISTRY_IMAGE="ghcr.io/scriptor-group/suite-366-vllm"
llm_unified_image() { # llm_unified_image BASE_IMAGE -> the tag of the locally built image
  printf 'suite366/vllm-unified:%s-u%s' "${1##*:}" "$LLM_UNIFIED_IMAGE_REV"
}
llm_unified_registry_image() { # llm_unified_registry_image BASE_IMAGE -> what CI publishes for that base
  printf '%s:%s-u%s' "$LLM_UNIFIED_REGISTRY_IMAGE" "${1##*:}" "$LLM_UNIFIED_IMAGE_REV"
}

# --- Flash-Next's own image ------------------------------------------------------
# A vLLM patch set vendored from blazux/qwen3.8-Flash-DGX (llm/flash-next/),
# laid over the v0.29.0 image it was written for — NOT over the unified image's
# base: measured on v0.30.0 (2026-10-06), the model's resident footprint grew by
# ~3 GiB and the fast loader removed the swap the September boot was counting
# as free, so at 0.71 next to the embed it no longer starts. It stays on the
# recipe that was measured; the tag names both inputs so that refreshing either
# rebuilds.
LLM_FLASH_NEXT_BASE_IMAGE="vllm/vllm-openai:v0.29.0"
LLM_FLASH_NEXT_PATCHES_COMMIT="b002c8a"
llm_flash_next_image() { # llm_flash_next_image [PATCHES_COMMIT] -> the tag of the locally built image
  printf 'suite366/vllm-flash-next:%s-%s' "${LLM_FLASH_NEXT_BASE_IMAGE##*:}" "${1:-$LLM_FLASH_NEXT_PATCHES_COMMIT}"
}

# --- Qwen4's own image -----------------------------------------------------------
# The architecture (`qwen4_moe`: sparse attention with an indexer, an n-gram
# embedding table kept in host memory, its own tool and reasoning parsers) is
# in no vLLM release yet: the model came out on 2026-12-04 with an image of its
# own, `vllm/vllm-openai:qwen4`, a development build (0.1.dev26393+gf247de72b)
# that the unified image's base (v0.30.0) does not know. Pinned by DIGEST — the
# multi-arch index the tag named that day — because a tag that follows a branch
# moves: the box runs the build that was measured, and a later one only after
# it has been measured too. Pulled, never built: nothing of ours is laid over
# it (38 GB once unpacked). The transcription engine and the embed stay on the
# unified image next to it. Goes away the day a tagged vLLM release serves the
# model and the unified image moves to that base.
LLM_QWEN4_IMAGE="vllm/vllm-openai@sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286"

# llm_profile_apply KEY ENGINE_IMAGE FLASH_NEXT_TAG
#
# Sets, for the caller, a LLM_P_* variable per knob: MODEL, IMAGE,
# GPU_MEM_UTIL, MAX_MODEL_LEN, MAX_NUM_SEQS, CONTEXT_WINDOW, MTP_TOKENS,
# NEEDS_BUILD (0|1) with BUILD_DIR (the llm/ subdirectory holding the
# Dockerfile the image is built from, when NEEDS_BUILD is 1), SWAPPINESS
# (empty = leave the host default), STT_MODEL (the transcription model served
# next to it; empty = none), EMBED (1 = the embedding engine runs next to it,
# 0 = it is taken down: the profile needs its memory), PREFETCH (1 = the
# recipe downloads its checkpoint itself — `hf download` in serve-llm.sh — so
# switch-model.sh fetches it before it stops the running engine; 0 = `vllm
# serve` downloads it at the engine's first start), DISK_GB (what the
# checkpoint takes under MODELS_DIR once downloaded — the "On disk" row of
# the README's table, rounded up to cover the hub's blobs/ + snapshots/
# layout; switch-model.sh refuses to start a first download that cannot
# land, with a 10 GB margin on top of this).
#
# The LLM_P_ prefix is not decoration: it keeps the profile's values distinct
# from the operator's, so install-time code can write `${LLM_MODEL:-$LLM_P_MODEL}`
# and let an explicit override win, while switch-model.sh takes LLM_P_* as
# authoritative — that is the whole point of switching.
#
# ENGINE_IMAGE is the unified image this box runs (the channel's, or the one
# it built — the caller resolves that, this table does not touch docker);
# FLASH_NEXT_TAG is the tag of Flash-Next's own image. A profile whose
# LLM_P_IMAGE is neither (qwen4) names a registry image the box pulls as is.
llm_profile_apply() {
  local key="$1" engine_image="$2" flash_next_tag="${3:-}"
  case "$key" in
    qwen27b)
      # NVIDIA's ModelOpt build of Qwen3.8-27B: MLP and lm_head in NVFP4,
      # attention and Gated-DeltaNet projections in FP8, vision tower and MTP
      # head in BF16. 21.9 GB on disk, within a point of BF16 on the card's six
      # benchmarks, and the checkpoint the vLLM recipe marks verified on
      # dgx_spark_gb10.
      LLM_P_MODEL="nvidia/Qwen3.8-27B-NVFP4"
      LLM_P_IMAGE="$engine_image"
      # 0.45 -> weights 20.8 GiB + KV 818,650 fp8 tokens = 3.1x a full 262k
      # request. A dense hybrid needs a SMALLER share than the Gemma MoE: only
      # 16 of its 64 layers carry a KV cache, the other 48 are linear attention
      # with a fixed-size state. Measured: 0 swap in use at idle.
      LLM_P_GPU_MEM_UTIL="0.45"
      LLM_P_MAX_MODEL_LEN="262144"
      # 6 slots, not 2: a box serves a team, and the app fires side requests
      # (title, memory extraction) next to every answer. Measured 2026-10-21 on
      # the test Spark, 5 users replaying Suite 366 conversations (shared
      # system prompt, 6 turns each, pre-RAG documents on 2 of them): time to
      # first token median 39 s / p90 47 s at 2 slots — every message waited for
      # whole answers to finish — against 3.4 s / 8.6 s at 6, writing 17.5 t/s
      # per user instead of 23. 0 preemptions: the KV cache is shared and a
      # conversation only takes what it holds, so 6 x 262k is never reserved.
      LLM_P_MAX_NUM_SEQS="6"
      LLM_P_CONTEXT_WINDOW="200000"
      # 3 and 5 measured identical on prose; 3 leaves more KV. Kept at 6 slots:
      # off, the median first token drops to 2.2 s in the replay but writing
      # halves (9.9 t/s), and 5 cold 8k prompts at once wait 16.6 s against 6.9.
      LLM_P_MTP_TOKENS="3"
      LLM_P_NEEDS_BUILD="0"
      LLM_P_BUILD_DIR=""
      LLM_P_SWAPPINESS=""
      # 34 GiB free measured next to it.
      LLM_P_STT_MODEL="$LLM_STT_MODEL_DEFAULT"
      LLM_P_EMBED="1"
      LLM_P_PREFETCH="0"
      # 21.9 GB on disk.
      LLM_P_DISK_GB="25"
      ;;
    rallm)
      # RaLLM v2.4: Devana's fine-tune of Qwen3.8-27B for the Suite 366
      # assistant — a LoRA trained on synthetic conversations in the product's
      # format, merged into the BF16 base and quantised with the ModelOpt recipe
      # NVIDIA used for the checkpoint above (MLP and lm_head in NVFP4, attention
      # and Gated-DeltaNet projections in FP8; vision tower and MTP head are the
      # base model's, not quantised). What it changes is the decision
      # between calling a tool and answering: on the card's 592 held-out turns
      # it is right on 97.8 % against 90.5 % for qwen27b, with 8 unneeded tool
      # calls against 47, and it writes to the CRM or the calendar despite a
      # restricting system prompt in 6 cases out of 279 against 85. The public
      # benchmarks are level with the base. Trained and evaluated with thinking
      # off, on text: the vision tower is the base model's, outside its
      # evaluation.
      LLM_P_MODEL="Devanaai/RaLLM-v2.4-NVFP4"
      LLM_P_IMAGE="$engine_image"
      # Tensor for tensor the layout of qwen27b's checkpoint (2,194 tensors in
      # the same three shards, 208 projections in FP8, 193 in NVFP4), so it
      # takes qwen27b's budgets and its recipe in llm/serve-llm.sh, unchanged.
      # Measured 2026-11-25 on a Spark, both models through the same switch,
      # one after the other: KV cache 793,754 fp8 tokens against 796,683 for
      # qwen27b, 23.99 GiB consumed at start against 23.87, 104/121 GiB with
      # the two side engines up; 23.7 t/s on French prose against 23.5, 30.5
      # on code against 32.6, 94.5 t/s over six streams against 100.8. The
      # base model's MTP head still drafts for it (1.39 tokens accepted per
      # draft of 3 on prose against 1.37). First start cold, 7 min 50 s: the
      # FlashInfer autotune cache is keyed by model.
      LLM_P_GPU_MEM_UTIL="0.45"
      LLM_P_MAX_MODEL_LEN="262144"
      LLM_P_MAX_NUM_SEQS="6"
      LLM_P_CONTEXT_WINDOW="200000"
      LLM_P_MTP_TOKENS="3"
      LLM_P_NEEDS_BUILD="0"
      LLM_P_BUILD_DIR=""
      LLM_P_SWAPPINESS=""
      LLM_P_STT_MODEL="$LLM_STT_MODEL_DEFAULT"
      LLM_P_EMBED="1"
      LLM_P_PREFETCH="0"
      # 21.9 GB on disk.
      LLM_P_DISK_GB="25"
      ;;
    qwen4)
      # Qwen4-35B-A3B, Qwen's own FP8 checkpoint: a 35B mixture of experts with
      # 3B active per token, vision included, Apache-2.0, published 2026-12-04.
      # The routed experts are requantised to MXFP4 when the engine loads them
      # (llm/serve-llm.sh): as shipped, the FP8 weights take 37.4 GiB and the
      # box is ~2 GiB short of a 1M-token KV cache next to the two side
      # engines; in MXFP4 they take 24.0 GiB and it fits. Qwen's checkpoint
      # rather than a third party's NVFP4 build: one publisher to trust for the
      # weights AND for the Python the checkpoint brings (it needs
      # --trust-remote-code; serve-llm.sh pins the revision that was read).
      #
      # Measured 2026-12-04 on a Spark, embed and transcription up, on the 16
      # agent scenarios of the Suite 366 bench (deferred tools, 3 passes each).
      # What decides is the reasoning. Without it the model answers before it
      # has called its tools: 0.86 against 0.96 for qwen27b. With
      # `reasoning_effort: low` on the agent turn: 0.97-1.00 (95 scenarios out
      # of 96 over two series of three passes), level with qwen27b reasoning
      # (1.00), and the scenario takes 12-13 s at the median against 44 s for
      # qwen27b at `low` and 34 s for qwen27b without reasoning. The app (>= 1.37.2) therefore sends an effort on
      # this model's agent turns; the server default stays "no reasoning",
      # as for the other profiles, for everything short the app asks next to
      # an answer (titles, search rewriting, extraction).
      # Decode, same day, this recipe: 38-41 t/s on French prose, 56-59 on
      # code, 145 t/s over six streams; a 19k-token prompt read in 4.2 s.
      LLM_P_MODEL="Qwen/Qwen4-35B-A3B-FP8"
      LLM_P_IMAGE="$LLM_QWEN4_IMAGE"
      # The KV cache is sized in BYTES by the recipe (14 GiB of fp8 = 1,066,531
      # tokens = 4.07x a full 262k request), so this share only has to clear
      # vLLM's start-up check (free memory >= share x total), as for the
      # transcription engine. Measured with both side engines up, after a
      # real `switch-model.sh qwen4` on a Spark that had served all day:
      # 113/121 GiB used, 7.4-8.3 GiB available under load, 6.5 GiB of swap in
      # use (cold pages of the three engines) and no memory pressure. Far less
      # headroom than qwen27b (29 GiB available on that box an hour earlier):
      # the price of 24 GiB of weights, 14 GiB of KV and the n-gram table in
      # host memory (32 GiB of shared memory). The afternoon's test runs read
      # 10.8-12.7 GiB available with 9 GiB in swap: the same total, more of it
      # swapped out.
      LLM_P_GPU_MEM_UTIL="0.45"
      # Served at 262k like the 27B, for the same six seats: the model reads
      # up to 1M tokens, but one such request would be the whole KV cache.
      LLM_P_MAX_MODEL_LEN="262144"
      LLM_P_MAX_NUM_SEQS="6"
      LLM_P_CONTEXT_WINDOW="200000"
      # The checkpoint's MTP head, 3 tokens as in Qwen's recipe.
      LLM_P_MTP_TOKENS="3"
      LLM_P_NEEDS_BUILD="0"
      LLM_P_BUILD_DIR=""
      LLM_P_SWAPPINESS=""
      LLM_P_STT_MODEL="$LLM_STT_MODEL_DEFAULT"
      LLM_P_EMBED="1"
      LLM_P_PREFETCH="1"
      # 57 GB on disk (33 shards; 60 GB for the whole repository, which is
      # what `hf download` fetches). switch-model.sh downloads it before it
      # stops the running engine, with no deadline: the Hub served this
      # repository at 5-8 MiB/s the day it came out, well past the hour the
      # new engine is given to come up. A cut download resumes on the next try.
      LLM_P_DISK_GB="65"
      ;;
    orcasaq)
      # OrcaSAQ-2-27B: Qwen3.8-27B again, quantised by orcarouter with a
      # sensitivity-searched mixed-precision trellis code (EXL3 / QTIP family):
      # 3.21 bits per decoder weight, 6-bit lm_head, int8 embedding, 4-bit MTP
      # head, 12.3 GB on disk for 54 GB of BF16 (-77 %), and the card's own
      # figures put it within 0.02 % of BF16 perplexity on WikiText-2 (5.6482
      # against 5.6468, 93.2 % top-1 agreement). Text-only: the vision tower is
      # not shipped, so the app's vision role falls back to the same model
      # without images. Published 2026-09-24; the quantiser itself is not
      # public, only the serving code (exllamav3 + the orcasaq2 plugin, both in
      # the unified image). Same context, same parsers, same MTP head as
      # qwen27b — what changes is the memory. Measured 2026-09-25: 11.5 GiB resident against 20.8,
      # loaded in 56 s, serving 110 s after the container start with the
      # compile cache warm. At 0.45 (the same share as qwen27b) the KV cache is
      # 801,326 fp8 tokens = 3.06x a full 262k request, profiled as a switch
      # does it (embed up, transcription engine down); 0.30 was not enough for
      # ONE 262k request once the embed was charged against the share (7.85 of
      # the 9.13 GiB needed). All three engines up: 97/121 GiB, like qwen27b.
      # Decode 38 t/s on French prose and 45 on code against 19-20 and ~30
      # for the NVFP4 build (12 GiB over the same 273 GB/s); prefill SLOWER,
      # 1,014 tok/s against ~1,400, because above 144 rows every projection is
      # rebuilt to BF16 in a scratch buffer before its GEMM. The 4-bit MTP head
      # is what makes it fast: off, 15.7 t/s on prose and 15.6 on code; k=2
      # 33.9 / 37.5 (52 t/s over two streams); k=3 38.1 / 45.0 (47.7 over two).
      # k=3 as for qwen27b — one user at a time is the case — at 771,787 KV
      # tokens (2.94x a full request) instead of 796,858.
      LLM_P_MODEL="orcarouter/OrcaSAQ-2-27B"
      LLM_P_IMAGE="$engine_image"
      LLM_P_GPU_MEM_UTIL="0.45"
      LLM_P_MAX_MODEL_LEN="262144"
      LLM_P_MAX_NUM_SEQS="2"
      LLM_P_CONTEXT_WINDOW="200000"
      LLM_P_MTP_TOKENS="3"
      LLM_P_NEEDS_BUILD="0"
      LLM_P_BUILD_DIR=""
      LLM_P_SWAPPINESS=""
      LLM_P_STT_MODEL="$LLM_STT_MODEL_DEFAULT"
      LLM_P_EMBED="1"
      LLM_P_PREFETCH="0"
      # 12.3 GB on disk.
      LLM_P_DISK_GB="15"
      ;;
    orcasaq-batch)
      # OrcaSAQ again, ALONE on the box: no embedding engine, no transcription
      # engine, the whole pool for one generative model. For code agents run
      # in batch — many parallel requests, each with as much context as the
      # model has — where document search and dictation are not what the box
      # is for. Measured 2026-10-09 on the test Spark (vLLM 0.30, unified
      # image), embed and transcription down: at 0.80 the KV cache is
      # 1,897,981 fp8 tokens = 7.2 full 262k requests (771,787 at 0.45 next to
      # the two side engines); 110/121 GiB used, 10-14 GiB available under
      # load, no memory pressure, 0 errors over an hour of benches. 0.85 would
      # leave ~4 GiB: no. Single-stream speed is orcasaq's (31 t/s prose, 42
      # code, 1,040 tok/s of prefill); the aggregate over parallel streams
      # plateaus at ~75 t/s from 8 streams on (66 t/s over 4, 73 over 8, 78
      # over 16 — the EXL3 decode is compute-bound in batch, with or without
      # the MTP head), so 8 slots: a 9th request queues at no cost in
      # throughput, where 16 slots only stretched every stream to 5.6 t/s.
      # MTP k=3 stays: it wins up to 4 streams (66 against 47 t/s) and ties at
      # 8. Context is the model's native 262k; a 242k-token prompt prefills in
      # 410 s (590 tok/s, attention slows with length) and hits the prefix
      # cache in 6 s afterwards, which is what an agent loop relies on. YaRN to
      # 1M was measured working (2.05 requests of 1M) and left out: 484k tokens
      # took 21 min of prefill and the model card warns static YaRN costs
      # quality on short texts.
      LLM_P_MODEL="orcarouter/OrcaSAQ-2-27B"
      LLM_P_IMAGE="$engine_image"
      LLM_P_GPU_MEM_UTIL="0.80"
      LLM_P_MAX_MODEL_LEN="262144"
      LLM_P_MAX_NUM_SEQS="8"
      LLM_P_CONTEXT_WINDOW="200000"
      LLM_P_MTP_TOKENS="3"
      LLM_P_NEEDS_BUILD="0"
      LLM_P_BUILD_DIR=""
      LLM_P_SWAPPINESS=""
      # Both side engines down: 0.80 is their memory.
      LLM_P_STT_MODEL=""
      LLM_P_EMBED="0"
      LLM_P_PREFETCH="0"
      # The same checkpoint as orcasaq: 12.3 GB on disk.
      LLM_P_DISK_GB="15"
      ;;
    flash-next)
      # 176B ultra-sparse MoE, 6B active. 123.5 GB on disk for 121.6 GiB of RAM:
      # it only fits because the 47.7 GiB n-gram table is served from the NVMe
      # by the patch set in llm/flash-next/ instead of being loaded, leaving
      # ~77 GiB resident. Fastest of the three, and the only one that runs the
      # box at its memory wall.
      LLM_P_MODEL="nvidia/Qwen3.8-Flash-Next-NVFP4"
      LLM_P_IMAGE="$flash_next_tag"
      # 0.71 next to the capped embed -> KV 4-7 GiB = 1 to 2 requests of 131k.
      # 0.73 failed vLLM's start-up free-memory check the day after it worked;
      # 0.70 could not seat a single 262k request.
      LLM_P_GPU_MEM_UTIL="0.71"
      LLM_P_MAX_MODEL_LEN="131072"
      LLM_P_MAX_NUM_SEQS="2"
      LLM_P_CONTEXT_WINDOW="131072"
      # The recipe's default. k=3 measured +7 % decode for a point of quality.
      LLM_P_MTP_TOKENS="2"
      LLM_P_NEEDS_BUILD="1"
      LLM_P_BUILD_DIR="flash-next"
      # 117/121 GiB used and 7-10 GiB of swap in use once it is up; at the
      # default 60, pages were read back from swap during every generation.
      LLM_P_SWAPPINESS="10"
      # 5 GiB free and swap already in use: nothing else fits beside it.
      LLM_P_STT_MODEL=""
      LLM_P_EMBED="1"
      LLM_P_PREFETCH="1"
      # 123.5 GB on disk: the one profile whose first download can fill a
      # disk that already holds two other checkpoints.
      LLM_P_DISK_GB="140"
      ;;
    gemma)
      # The appliance's original model, kept so a box can go back to what it
      # shipped with. MoE, 4B active: it decodes FASTER than the 27B dense
      # (28-30 t/s against 19-20) but is a weaker model with a KV cache 4x
      # more expensive.
      LLM_P_MODEL="nvidia/Gemma-4-26B-A4B-NVFP4"
      # On the unified image since 2026-10-06, no longer pinned to the
      # `cu130-nightly` tag (vLLM 0.19, Marlin weight-only FP4) it shipped on:
      # measured on v0.30.0, the native FlashInfer MoE FP4 kernels load and give
      # the same 30 t/s, tools, thinking, JSON and vision pass, and the prefix
      # cache is back once the hybrid KV cache manager is off (llm/serve-llm.sh
      # says why). The 0.19 image is gone from the profiles; a box that still
      # has it keeps it on disk, unused.
      LLM_P_IMAGE="$engine_image"
      # 0.45, down from the 0.55 it shipped with, to leave the transcription
      # engine its room: at 0.55 the box had 7.9 GiB free once Gemma was up and
      # the transcription engine, which needs 12.2 free to clear vLLM's
      # start-up check, restarted nine times (2026-09-25). At 0.45 the KV cache
      # is ~300k fp8 tokens when Gemma profiles with the embed only (a switch)
      # and 222k when the transcription engine was still resident — which is
      # why switch-model.sh takes it down first. Gemma's KV is ~43 KiB per
      # token, 4x the dense 27B's, so 0.45 seats one 262k request, not three.
      LLM_P_GPU_MEM_UTIL="0.45"
      LLM_P_MAX_MODEL_LEN="262144"
      LLM_P_MAX_NUM_SEQS="2"
      LLM_P_CONTEXT_WINDOW="200000"
      LLM_P_MTP_TOKENS=""
      LLM_P_NEEDS_BUILD="0"
      LLM_P_BUILD_DIR=""
      LLM_P_SWAPPINESS=""
      # Measured 2026-09-25 with the share above: both engines up, 87/121 GiB
      # used, 35 s of French transcribed in 2.6 s through the proxy.
      LLM_P_STT_MODEL="$LLM_STT_MODEL_DEFAULT"
      LLM_P_EMBED="1"
      LLM_P_PREFETCH="0"
      # 18 GB on disk.
      LLM_P_DISK_GB="20"
      ;;
    *) return 1 ;;
  esac
}

# One line per profile for the operator, without loading anything.
llm_profile_summary() { # llm_profile_summary KEY
  case "$1" in
    qwen27b)    printf 'dense 27B, NVFP4 — 262k context, ~20 t/s, real headroom' ;;
    rallm)      printf 'dense 27B, NVFP4 — qwen27b fine-tuned by Devana for the Suite 366 assistant (tool use), same context, speed and memory' ;;
    qwen4)      printf 'MoE 35B-A3B, FP8 with MXFP4 experts — 262k context, ~40 t/s, agents reason lightly and still answer ~3x faster than qwen27b, 7-8 GiB of headroom, own image (vLLM development build)' ;;
    orcasaq)    printf 'dense 27B, 3.2-bit EXL3 — 262k context, ~38 t/s, 12 GB of weights' ;;
    orcasaq-batch) printf 'the same 27B EXL3 ALONE on the box — 8 parallel requests of 262k (1.9M tokens of KV), no embeddings, no transcription' ;;
    flash-next) printf 'MoE 176B-A6B — 131k context, ~30 t/s, n-gram table on the NVMe, no memory headroom, own image (vLLM 0.29)' ;;
    gemma)      printf 'MoE 26B-A4B — 262k context, ~30 t/s, the model the appliance shipped with' ;;
  esac
}
