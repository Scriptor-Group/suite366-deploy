#!/usr/bin/env bash
# =============================================================================
# Suite 366 — all-in-one installer for NVIDIA DGX Spark (Ubuntu 22.04 / DGX OS)
#
#   curl -fsSL https://<host>/install.sh | sudo bash
#
# Deploys:
#   • single-node k3s (Traefik + local-path + CoreDNS);
#   • vLLM ×2 (generative + embeddings) on Docker host, on the Blackwell GPU;
#   • the full Suite 366 (drive + Postgres + Redis + MinIO + OnlyOffice +
#     LiveKit/TURN) via the `drive` Helm chart;
#   • nightly encrypted backups (restic) to an S3 destination;
#   • local TLS (self-signed CA, or your own certificates) + mDNS on
#     *.suite366.local (Avahi) — or your own DNS, or a public name published
#     through Scriptor's proxy alongside the LAN ones. See HOST_MODE below.
#
# Idempotent. Interactive prompts via /dev/tty (compatible with curl|bash), OR
# via environment variables (non-interactive mode):
#   HF_TOKEN                   HuggingFace token (optional, gated models)
#   HOST_MODE                  mdns (default) | dns | proxy — how clients
#                              RESOLVE the appliance. mdns is tied to `.local`;
#                              dns serves a routable domain from your own DNS;
#                              proxy publishes the box on the internet through
#                              Scriptor's proxy (names allocated there, see
#                              suite366-fleet) AND keeps the LAN names.
#   DOMAIN                     default: suite366.local
#   LOCAL_DOMAIN               HOST_MODE=proxy only, default suite366.local:
#                              the `.local` names kept beside the public ones,
#                              published over mDNS with a local-CA certificate
#                              exactly as on an unpublished box — so a LAN
#                              client needs no change and keeps working with
#                              the WAN down. Set to "" to publish only the
#                              public names.
#   LOCAL_APP_HOST,            the LAN names. Default to drive./office./
#   LOCAL_OFFICE_HOST,         livekit./turn.<LOCAL_DOMAIN>.
#   LOCAL_LIVEKIT_HOST,
#   LOCAL_TURN_HOST
#   APP_HOST, OFFICE_HOST,     the four public names. Default to
#   LIVEKIT_HOST, TURN_HOST    drive./office./livekit./turn.<DOMAIN>; override
#                              individually for non-uniform naming.
#   TLS_MODE                   local-ca (default, self-signed CA via
#                              cert-manager) | provided (you supply the
#                              certificates; cert-manager is not deployed).
#                              acme is refused — see lib/preflight.sh.
#   TLS_CERT_FILE,             TLS_MODE=provided: PEM cert + key covering all
#   TLS_KEY_FILE               four names (multi-SAN or wildcard). Per-service
#                              overrides: {APP,OFFICE,LIVEKIT,TURN}_TLS_*_FILE
#   TLS_CA_FILE                TLS_MODE=provided: the issuing CA, mounted into
#                              drive-app so it trusts OnlyOffice server-side
#   ADMIN_EMAIL                the appliance administrator (default
#                              admin@<DOMAIN>): the ONLY account allowed to
#                              register the first organisation; only appliance
#                              administrators create organisations after that.
#   APPLIANCE_CLAIM_LAN_ONLY=1 set by suite366-fleet for an UNCLAIMED box: no
#                              admin@<DOMAIN> default and no prompt — ADMIN_EMAIL
#                              may be empty — and the app lets the first
#                              administrator be created from the LAN only
#                              (never through the public tunnel).
#   PASSBOLT_MODE              the Passbolt every organisation gets by default
#                              for the agents' browser sign-in: bundled
#                              (default, deployed next to the app) | external
#                              (yours, at PASSBOLT_URL) | off. Organisation
#                              administrators can still pick another one, or
#                              none, in the app. See lib/passbolt.sh.
#   PASSBOLT_HOST              bundled: its one name (default passbolt.<DOMAIN>,
#                              passbolt.<LOCAL_DOMAIN> in proxy mode — LAN only).
#                              TLS_MODE=provided: PASSBOLT_TLS_{CERT,KEY}_FILE
#                              or the shared pair must cover it.
#   PASSBOLT_URL               external: your Passbolt's address
#   PASSBOLT_SMTP_HOST, _PORT, bundled, optional: outgoing mail (invitations).
#   _TLS, _USER, _PASSWORD,    Without it: update.sh passbolt link <e-mail>
#   _FROM
#   LICENSE_KEY                optional instance licence (EdDSA JWT, scope
#                              "instance", issued off-box by the owner). Lets
#                              the box host several organisations, seats
#                              pooled. A secret, kept across re-runs; later:
#                              update.sh license set -
#   LLM_PROFILE                which generative model to serve: qwen27b
#                              (default), rallm (the same model fine-tuned
#                              by Devana for the Suite 366 assistant),
#                              qwen4 (Qwen4-35B-A3B, on vLLM's own image
#                              for that model),
#                              orcasaq, orcasaq-batch (the same model alone
#                              on the box: no embed, no transcription),
#                              flash-next or gemma. Each
#                              carries its own image, memory budget and vLLM
#                              flags — see
#                              llm/profiles.sh and README "Choosing a model".
#                              Change it later with switch-model.sh, no reinstall.
#   LLM_MODEL, EMBED_MODEL     HuggingFace models to serve. LLM_MODEL defaults to
#                              whatever LLM_PROFILE names; EMBED_MODEL defaults to
#                              Qwen3-VL-Embedding-8B and is the same for every
#                              profile that serves it (orcasaq-batch does not).
#   LLM_STT_MODEL              transcription model served by a third vLLM on
#                              /v1/audio/transcriptions. Defaults to what the
#                              profile allows (Qwen3-ASR-1.7B with qwen27b, none
#                              with the other two); LLM_STT_MODEL= (empty)
#                              turns it off.
#   VLLM_IMAGE                 vLLM image arm64/Blackwell sm_121 (default: the
#                              unified image CI publishes from llm/unified/,
#                              ghcr.io/scriptor-group/suite-366-vllm, see
#                              README): the embed, the transcription engine and
#                              the qwen27b/rallm/orcasaq/gemma profiles run it. Given
#                              a plain upstream image instead, the box builds
#                              the same Dockerfile over it. Flash-Next has its
#                              own image, built on the box over vLLM v0.29.0;
#                              Qwen4 runs vLLM's image for that model, pulled
#                              by its digest.
#   PROXY_IMAGE                URL-path proxy image (default nginx:alpine) —
#                              unifies the 2 vLLM instances behind a single
#                              OpenAI-compatible endpoint, wired into the
#                              Suite 366 chart.
#   LLM_GPU_MEM_UTIL,          fractions of the 121 GiB unified pool allocated
#   EMBED_GPU_MEM_UTIL         to each vLLM (sum < 1.0). The generative side is
#                              profile-driven (0.45 / 0.71 / 0.55); the embed is
#                              0.20 for all three, with an explicit 4 GiB KV cap.
#   LLM_MAX_NUM_SEQS,          generative tuning (slots per profile: 6 qwen27b, rallm and qwen4, 8 orcasaq-batch, 2 others; context
#   LLM_MAX_MODEL_LEN          262144 or 131072 per profile — see README)
#   EMBED_MAX_MODEL_LEN        embed max length (default 8192, enough for RAG)
#   VLLM_EMBEDDING_DIMENSIONS  embedding vector dimension served by the local
#                              model (default 4096 = Qwen3-VL-Embedding-8B)
#   VLLM_MAX_CONTEXT_WINDOW    max context window (tokens) the app advertises
#                              for the local model (default 200000)
#   LICENSE_PUBLIC_KEY         Ed25519 SPKI PEM the app uses to VERIFY signed
#                              license tokens (default: shipped public key).
#                              Verification-only — cannot sign/forge licenses.
#   SUITE_IP                   stable internal IP the cluster is pinned to,
#                              carried by an always-up dummy interface so k3s +
#                              vLLM + the app survive LAN changes/offline
#                              (default 10.99.0.1; outside pod/service CIDRs)
#   SUITE_IFACE                name of that dummy interface (default suite0)
#   BACKUP_REPO                restic destination, e.g.
#                              s3:s3.fr-par.scw.cloud/<bucket>/<machine-id>.
#                              EMPTY (default) installs the backup mechanism
#                              armed but idle — set it later in
#                              <DATA_DIR>/backup-private/backup.env.
#   BACKUP_S3_ACCESS_KEY,      credentials for that destination
#   BACKUP_S3_SECRET_KEY,
#   BACKUP_S3_REGION
#   BACKUP_PASSWORD            repository encryption key (generated when empty
#                              and printed ONCE — there is no recovery path)
#   BACKUP_SCHEDULE            HH:MM local, default 02:40 (+15 min jitter)
#   BACKUP_KEEP_DAILY,         retention, default 7 / 4 / 6
#   BACKUP_KEEP_WEEKLY,
#   BACKUP_KEEP_MONTHLY
#   SKIP_BACKUP=1              do not install the backup layer at all
#   ASSUME_YES=1               don't prompt, accept defaults
#
# Test / non-Spark hosts (relax hardware checks — see README "Running without
# a GPU"). Pass through sudo: `... | sudo SKIP_GPU=1 SKIP_ARCH_CHECK=1 bash`:
#   SKIP_GPU=1                 skip NVIDIA driver/toolkit/CDI (implies SKIP_VLLM=1)
#   SKIP_VLLM=1                don't deploy the vLLM stack (k3s + app only)
#   SKIP_ARCH_CHECK=1          allow arches other than aarch64/x86_64 (exotic)
#   SKIP_NET_CHECK=1           skip the outbound-connectivity preflight
#
# -----------------------------------------------------------------------------
# Structure: this file is a thin BOOTSTRAP. The real logic lives in lib/*.sh,
# loaded at runtime by load_module() below. When run locally (repo cloned) the
# modules are sourced from $SCRIPT_DIR/lib; in curl|bash mode they are fetched
# from $BASE_URL/lib (same local-first/remote-fallback rule as fetch()). To add
# a step, drop a lib/<name>.sh defining a function and wire it into MODULES +
# main() here.
# =============================================================================
set -euo pipefail

# --- Source of accompanying files --------------------------------------------
# Next to the script if run locally, otherwise downloaded from BASE_URL
# (curl|bash mode). Applies to both lib/*.sh modules and data files (values.yaml,
# llm/*, tls/*, dns/*, update.sh).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")"
BASE_URL="${BASE_URL:-https://raw.githubusercontent.com/Scriptor-Group/suite366-deploy/main}"

# --- Output helpers (kept here: the loader needs them before lib/common.sh) --
c_b="\033[1m"; c_g="\033[32m"; c_y="\033[33m"; c_r="\033[31m"; c_0="\033[0m"
START_TS="$(date +%s)"
_elapsed() { local s=$(( $(date +%s) - START_TS )); printf '%d:%02d' $((s/60)) $((s%60)); }
log()  { printf "${c_g}==>${c_0} ${c_b}[%s] %s${c_0}\n" "$(_elapsed)" "$*"; }
info() { printf "    [%s] %s\n" "$(_elapsed)" "$*"; }
warn() { printf "${c_y}!!  [%s] %s${c_0}\n" "$(_elapsed)" "$*"; }
die()  { printf "${c_r}xx  [%s] %s${c_0}\n" "$(_elapsed)" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

fetch() { # fetch RELATIVE_PATH -> stdout (local file if available, otherwise BASE_URL)
  local rel="$1"
  if [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/$rel" ]]; then cat "$SCRIPT_DIR/$rel"
  else curl -fsSL "$BASE_URL/$rel"; fi
}

# --- Module loader -----------------------------------------------------------
# Source a lib/*.sh module: directly from the local checkout if present,
# otherwise download it to a temp file (with a hard error on failure — process
# substitution would hide a failed curl under `set -o pipefail`) and source it.
load_module() { # load_module NAME  (=> sources lib/NAME.sh)
  local name="$1" rel="lib/$1.sh"
  if [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/$rel" ]]; then
    # shellcheck disable=SC1090
    source "$SCRIPT_DIR/$rel"
  else
    local tmp; tmp="$(mktemp)"
    curl -fsSL "$BASE_URL/$rel" -o "$tmp" \
      || die "Failed to download module $rel from $BASE_URL (network? wrong BASE_URL?)."
    # shellcheck disable=SC1090
    source "$tmp"
    rm -f "$tmp"
  fi
}

# Load order matters: config (defaults) and common (helpers) first, then each
# deploy step in the order main() calls it.
MODULES=(config common preflight passbolt network k3s vllm cert-manager suite ingress vllm-db mdns updater backup summary)
for _m in "${MODULES[@]}"; do load_module "$_m"; done

main() {
  preflight
  gather_inputs
  setup_stable_ip
  install_k3s
  if [[ "$SKIP_VLLM" == "1" ]]; then warn "vLLM stack not deployed (SKIP_VLLM)."; else deploy_vllm; fi
  install_cert_manager
  deploy_suite
  # The tunnel's own Traefik entrypoint (lib/ingress.sh). Before
  # setup_update_timer, which publishes PUBLIC_INGRESS_PORT only if it is live.
  setup_public_ingress
  # The chart has just re-pushed the key into the app's Secret; realign the copy
  # in Postgres, which is the only one an LLM call reads (see lib/vllm-db.sh).
  reconcile_vllm_provider_row
  setup_mdns
  setup_update_timer
  setup_backup
  verify_vllm_provider_row
  summary
  # Fails the install AFTER the summary is printed, so a broken key does not
  # cost the operator the URLs and the backup-key fingerprint.
  vllm_db_gate
}
main "$@"
