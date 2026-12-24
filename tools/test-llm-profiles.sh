#!/usr/bin/env bash
# =============================================================================
# Self-test of the model-profile machinery — no hardware, no network, no Docker.
#
# What it actually guards:
#   • the seven profiles resolve to the model, image and budgets that were
#     measured, and nothing silently shares a value it should not;
#   • llm/serve-llm.sh builds the right flag set per profile, and refuses an
#     unknown one instead of serving something arbitrary;
#   • switch-model.sh reads a box's state, rejects a bad profile, and its
#     --dry-run tells the truth about the three places a model id lives;
#   • the SQL it would run touches the LLM row and the three known agents, and
#     never the embedding row;
#   • the transcription model rides along with the profiles that have the room
#     (qwen27b, rallm, orcasaq, gemma), through a compose profile, a lazily resolved
#     nginx route and its own AIModel row — and a profile without one
#     (flash-next) turns all of that off rather than leaving it half on;
#   • five profiles, the transcription engine and the embed share the unified
#     image, Flash-Next alone keeps its own, and the unified context pins every
#     third-party input by content.
# =============================================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()      { printf '  \033[32mok\033[0m   %s\n' "$1"; PASS=$((PASS+1)); }
ko()      { printf '  \033[31mKO\033[0m   %s\n' "$1"; FAIL=$((FAIL+1)); }
check()   { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (attendu '$3', obtenu '$2')"; fi; }
contains(){ case "$2" in *"$3"*) ok "$1" ;; *) ko "$1 (absent : $3)" ;; esac; }
absent()  { case "$2" in *"$3"*) ko "$1 (présent alors qu'il ne devrait pas : $3)" ;; *) ok "$1" ;; esac; }
head_()   { printf '\n== %s ==\n' "$1"; }

BASE=vllm/vllm-openai:v0.29.0
FLASH=suite366/vllm-flash-next:v0.29.0-b002c8a
# What a box builds over a PLAIN base, and what CI publishes for that base.
UNIFIED=suite366/vllm-unified:v0.29.0-u1
REGISTRY=ghcr.io/scriptor-group/suite-366-vllm:v0.29.0-u1
STT_MODEL=Qwen/Qwen3-ASR-1.7B

# --- 1. la table de profils ---------------------------------------------------
head_ "llm/profiles.sh"
# shellcheck disable=SC1091
source "$REPO_ROOT/llm/profiles.sh"

check "les sept profils sont déclarés" "$LLM_PROFILES" "qwen27b rallm qwen4 orcasaq orcasaq-batch flash-next gemma"
# Le défaut d'une box neuve et la pastille « déprécié » (24/12/2026) : deux profils
# courants, les cinq autres dépréciés mais toujours servis.
check "le profil par défaut est qwen4" "$LLM_PROFILE_DEFAULT" "qwen4"
current=""; for p in $LLM_PROFILES; do llm_profile_deprecated "$p" || current="$current$p "; done
check "les profils non dépréciés" "$current" "qwen4 orcasaq-batch "
for p in $LLM_PROFILES_DEPRECATED; do
  if llm_profile_known "$p"; then ok "déprécié mais toujours servi : $p"; else ko "déprécié mais toujours servi : $p"; fi
done

# lib/config.sh : LLM_PROFILE explicite, sinon ce que la box sert déjà, sinon le défaut.
# Relancer install.sh ne doit jamais changer le modèle d'une box en service.
CFG="$(mktemp -d)"; mkdir -p "$CFG/llm"
cfg_profile() { # cfg_profile [VAR=VALEUR…] -> le profil que l'installeur retient
  env -u LLM_PROFILE -u LLM_MODEL "$@" DATA_DIR="$CFG" SCRIPT_DIR="$REPO_ROOT" bash -c '
    set -euo pipefail
    die() { echo "die: $*"; exit 1; }
    source "$SCRIPT_DIR/lib/config.sh"; printf "%s %s" "$LLM_PROFILE" "$LLM_MODEL"' 2>&1
}
check "install : box neuve ⇒ qwen4" "$(cfg_profile)" "qwen4 Qwen/Qwen4-35B-A3B-FP8"
printf 'LLM_PROFILE=qwen27b\nLLM_MODEL=nvidia/Qwen3.8-27B-NVFP4\n' > "$CFG/llm/.env"
check "install relancé : la box garde qwen27b" "$(cfg_profile)" "qwen27b nvidia/Qwen3.8-27B-NVFP4"
check "install relancé : LLM_PROFILE explicite gagne" "$(cfg_profile LLM_PROFILE=orcasaq-batch)" "orcasaq-batch orcarouter/OrcaSAQ-2-27B"
printf 'LLM_MODEL=nvidia/Gemma-4-26B-A4B-NVFP4\n' > "$CFG/llm/.env"
check "install relancé : .env d'avant les profils, retrouvé par son modèle" "$(cfg_profile)" "gemma nvidia/Gemma-4-26B-A4B-NVFP4"
rm -rf "$CFG"

for p in qwen27b rallm qwen4 orcasaq orcasaq-batch flash-next gemma; do
  if llm_profile_known "$p"; then ok "profil connu : $p"; else ko "profil connu : $p"; fi
done
if llm_profile_known nope; then ko "un profil inconnu est refusé"; else ok "un profil inconnu est refusé"; fi

llm_profile_apply qwen27b "$UNIFIED" "$FLASH"
check "qwen27b : modèle"        "$LLM_P_MODEL"          "nvidia/Qwen3.8-27B-NVFP4"
check "qwen27b : image = l'image moteur (unifiée)" "$LLM_P_IMAGE" "$UNIFIED"
check "qwen27b : fraction"      "$LLM_P_GPU_MEM_UTIL"   "0.45"
check "qwen27b : contexte app"  "$LLM_P_CONTEXT_WINDOW" "200000"
# 6 places : 5 utilisateurs rejoués le 21/10/2026, 1er token 39 s -> 3,4 s.
check "qwen27b : 6 slots"       "$LLM_P_MAX_NUM_SEQS"   "6"
check "qwen27b : pas de build"  "$LLM_P_NEEDS_BUILD"    "0"
check "qwen27b : swappiness hôte" "$LLM_P_SWAPPINESS"   ""
check "qwen27b : transcription Qwen3-ASR" "$LLM_P_STT_MODEL" "$STT_MODEL"

llm_profile_apply orcasaq "$UNIFIED" "$FLASH"
check "orcasaq : modèle"        "$LLM_P_MODEL"          "orcarouter/OrcaSAQ-2-27B"
# Les noyaux EXL3 sont dans l'image unifiée : plus d'image propre, plus de build par profil.
check "orcasaq : image = l'image moteur (unifiée)" "$LLM_P_IMAGE" "$UNIFIED"
check "orcasaq : pas de build propre" "$LLM_P_NEEDS_BUILD" "0"
check "orcasaq : pas de contexte de build" "$LLM_P_BUILD_DIR" ""
check "orcasaq : contexte app"  "$LLM_P_CONTEXT_WINDOW" "200000"
# 0.30 ne logeait pas UNE requête de 262k une fois l'embed compté dans la part.
check "orcasaq : fraction"      "$LLM_P_GPU_MEM_UTIL"   "0.45"
check "orcasaq : swappiness hôte" "$LLM_P_SWAPPINESS"   ""
check "orcasaq : transcription Qwen3-ASR" "$LLM_P_STT_MODEL" "$STT_MODEL"
check "orcasaq : embed servi"   "$LLM_P_EMBED"          "1"

# orcasaq-batch : le même modèle SEUL sur la box, mesuré le 09/10/2026 — 0.80 =
# 1,9 M tokens de KV (7,2 requêtes de 262k), 8 slots (le cumul plafonne à ~75 t/s
# dès 8 flux), ni embed ni transcription : c'est leur mémoire qu'il prend.
llm_profile_apply orcasaq-batch "$UNIFIED" "$FLASH"
check "orcasaq-batch : même modèle qu'orcasaq" "$LLM_P_MODEL" "orcarouter/OrcaSAQ-2-27B"
check "orcasaq-batch : image = l'image moteur (unifiée)" "$LLM_P_IMAGE" "$UNIFIED"
check "orcasaq-batch : fraction 0.80 (seul)" "$LLM_P_GPU_MEM_UTIL" "0.80"
check "orcasaq-batch : 8 slots"       "$LLM_P_MAX_NUM_SEQS"   "8"
check "orcasaq-batch : contexte natif 262k" "$LLM_P_MAX_MODEL_LEN" "262144"
check "orcasaq-batch : contexte app"  "$LLM_P_CONTEXT_WINDOW" "200000"
check "orcasaq-batch : tête MTP à 3"  "$LLM_P_MTP_TOKENS"     "3"
check "orcasaq-batch : pas de build"  "$LLM_P_NEEDS_BUILD"    "0"
check "orcasaq-batch : pas de transcription" "$LLM_P_STT_MODEL" ""
check "orcasaq-batch : pas d'embed"   "$LLM_P_EMBED"          "0"
# rallm : RaLLM v2.4, le Qwen3.8-27B affiné par Devana pour l'assistant, fusionné puis
# quantifié avec la recette de NVIDIA. Même architecture, mêmes 21,9 Go : il n'a pas de
# budget à lui, il prend ceux de qwen27b — un écart entre les deux serait une erreur de saisie.
llm_profile_apply qwen27b "$UNIFIED" "$FLASH"
qwen_budgets="$LLM_P_IMAGE|$LLM_P_GPU_MEM_UTIL|$LLM_P_MAX_MODEL_LEN|$LLM_P_MAX_NUM_SEQS|$LLM_P_CONTEXT_WINDOW|$LLM_P_MTP_TOKENS|$LLM_P_NEEDS_BUILD|$LLM_P_BUILD_DIR|$LLM_P_SWAPPINESS|$LLM_P_STT_MODEL|$LLM_P_EMBED|$LLM_P_DISK_GB"
llm_profile_apply rallm "$UNIFIED" "$FLASH"
check "rallm : modèle"          "$LLM_P_MODEL"          "Devanaai/RaLLM-v2.4-NVFP4"
check "rallm : image = l'image moteur (unifiée)" "$LLM_P_IMAGE" "$UNIFIED"
check "rallm : pas de build"    "$LLM_P_NEEDS_BUILD"    "0"
check "rallm : transcription Qwen3-ASR" "$LLM_P_STT_MODEL" "$STT_MODEL"
check "rallm : embed servi"     "$LLM_P_EMBED"          "1"
check "rallm : image, budgets et moteurs annexes de qwen27b" \
  "$LLM_P_IMAGE|$LLM_P_GPU_MEM_UTIL|$LLM_P_MAX_MODEL_LEN|$LLM_P_MAX_NUM_SEQS|$LLM_P_CONTEXT_WINDOW|$LLM_P_MTP_TOKENS|$LLM_P_NEEDS_BUILD|$LLM_P_BUILD_DIR|$LLM_P_SWAPPINESS|$LLM_P_STT_MODEL|$LLM_P_EMBED|$LLM_P_DISK_GB" \
  "$qwen_budgets"

# qwen4 : le checkpoint FP8 de Qwen, sur l'image que vLLM a publiée pour lui. L'image est
# épinglée par digest (un tag qui suit une branche bouge), elle ne dépend ni de VLLM_IMAGE
# ni de l'image de Flash-Next, et la box la tire telle quelle : aucun build.
llm_profile_apply qwen4 "$UNIFIED" "$FLASH"
check "qwen4 : modèle"            "$LLM_P_MODEL"          "Qwen/Qwen4-35B-A3B-FP8"
check "qwen4 : image à lui"       "$LLM_P_IMAGE"          "$LLM_QWEN4_IMAGE"
if [[ "$LLM_QWEN4_IMAGE" =~ ^vllm/vllm-openai@sha256:[0-9a-f]{64}$ ]]; then
  ok "qwen4 : image épinglée par digest"
else
  ko "qwen4 : image épinglée par digest (lu : $LLM_QWEN4_IMAGE)"
fi
check "qwen4 : image tirée, pas construite" "$LLM_P_NEEDS_BUILD|$LLM_P_BUILD_DIR" "0|"
check "qwen4 : 262k servis"       "$LLM_P_MAX_MODEL_LEN"  "262144"
check "qwen4 : 6 slots"           "$LLM_P_MAX_NUM_SEQS"   "6"
check "qwen4 : contexte annoncé à l'app" "$LLM_P_CONTEXT_WINDOW" "200000"
check "qwen4 : tête MTP à 3"      "$LLM_P_MTP_TOKENS"     "3"
check "qwen4 : swappiness hôte"   "$LLM_P_SWAPPINESS"     ""
check "qwen4 : transcription Qwen3-ASR" "$LLM_P_STT_MODEL" "$STT_MODEL"
check "qwen4 : embed servi"       "$LLM_P_EMBED"          "1"
llm_profile_apply qwen4 some/other:image another/flash:tag
check "qwen4 : image indépendante de VLLM_IMAGE" "$LLM_P_IMAGE" "$LLM_QWEN4_IMAGE"

check "profils compose : embed + stt" "$(llm_compose_profiles 1 "$STT_MODEL")" "embed,stt"
check "profils compose : embed seul (flash-next)" "$(llm_compose_profiles 1 "")" "embed"
check "profils compose : aucun (orcasaq-batch)" "$(llm_compose_profiles 0 "")" ""
check "modèle d'embedding par défaut"  "$LLM_EMBED_MODEL_DEFAULT" "Qwen/Qwen3-VL-Embedding-8B"
# Le tag porte la base ET la révision : l'une ou l'autre bouge, la box reconstruit et CI republie.
check "tag de l'image unifiée construite sur la box" "$(llm_unified_image "$BASE")" "$UNIFIED"
check "tag de l'image unifiée publiée par CI"        "$(llm_unified_registry_image "$BASE")" "$REGISTRY"
if grep -q '^LLM_UNIFIED_IMAGE_REV=' "$REPO_ROOT/llm/profiles.sh"; then ok "LLM_UNIFIED_IMAGE_REV déclaré"; else ko "LLM_UNIFIED_IMAGE_REV déclaré"; fi
check "le label qui distingue l'image unifiée"       "$LLM_UNIFIED_LABEL" "suite366.unified"
# Flash-Next garde sa base v0.29.0 quelle que soit VLLM_IMAGE : le tag n'en dépend plus.
check "flash-next : tag indépendant de VLLM_IMAGE"   "$(llm_flash_next_image)" "$FLASH"
check "flash-next : base épinglée v0.29.0"           "$LLM_FLASH_NEXT_BASE_IMAGE" "vllm/vllm-openai:v0.29.0"

llm_profile_apply flash-next "$UNIFIED" "$FLASH"
check "flash-next : modèle"     "$LLM_P_MODEL"          "nvidia/Qwen3.8-Flash-Next-NVFP4"
check "flash-next : image construite" "$LLM_P_IMAGE"    "$FLASH"
check "flash-next : build requis" "$LLM_P_NEEDS_BUILD"  "1"
check "flash-next : contexte de build llm/flash-next" "$LLM_P_BUILD_DIR" "flash-next"
check "flash-next : swappiness 10" "$LLM_P_SWAPPINESS"  "10"
check "flash-next : contexte 131k" "$LLM_P_CONTEXT_WINDOW" "131072"
# 5 Gio de libre et du swap en usage : rien ne tient à côté.
check "flash-next : pas de transcription" "$LLM_P_STT_MODEL" ""

llm_profile_apply gemma "$UNIFIED" "$FLASH"
check "gemma : modèle"          "$LLM_P_MODEL"          "nvidia/Gemma-4-26B-A4B-NVFP4"
# Mesuré le 06/10/2026 sur v0.30.0 : Gemma tourne sur l'image unifiée, la nightly 0.19 est retirée.
check "gemma : image = l'image moteur (unifiée)" "$LLM_P_IMAGE" "$UNIFIED"
check "gemma : pas de tête MTP"  "$LLM_P_MTP_TOKENS"    ""
check "gemma : pas de build"     "$LLM_P_NEEDS_BUILD"    "0"
# 0.55 laissait 7,9 Gio libres : le moteur de transcription (12,2 requis) redémarrait en boucle.
check "gemma : fraction abaissée à 0.45 pour la transcription" "$LLM_P_GPU_MEM_UTIL" "0.45"
# Mesuré le 25/09/2026 à côté du moteur de transcription : il tient.
check "gemma : transcription Qwen3-ASR" "$LLM_P_STT_MODEL" "$STT_MODEL"
absent "plus aucune image par profil dans la table" "$(grep 'LLM_P_IMAGE=' "$REPO_ROOT/llm/profiles.sh")" "cu130-nightly"

# Ce que le checkpoint occupe une fois téléchargé (la ligne « On disk » du README,
# arrondie) : switch-model.sh y ajoute 10 Go et refuse un premier téléchargement
# qui ne tiendrait pas — 133 Go de Flash-Next sur un disque déjà plein meurent à
# mi-chemin et laissent un hub/models--… que checkpoint_on_disk prend pour présent.
for pair in qwen27b:25 rallm:25 qwen4:65 orcasaq:15 orcasaq-batch:15 flash-next:140 gemma:20; do
  llm_profile_apply "${pair%%:*}" "$UNIFIED" "$FLASH"
  check "${pair%%:*} : ${pair##*:} Go sur disque" "$LLM_P_DISK_GB" "${pair##*:}"
done

# Qui télécharge son checkpoint avant que le moteur courant ne s'arrête : les deux recettes qui
# font leur propre `hf download` (serve-llm.sh). Les autres laissent `vllm serve` le faire.
for pair in qwen27b:0 rallm:0 qwen4:1 orcasaq:0 orcasaq-batch:0 flash-next:1 gemma:0; do
  llm_profile_apply "${pair%%:*}" "$UNIFIED" "$FLASH"
  check "${pair%%:*} : préchargement = ${pair##*:}" "$LLM_P_PREFETCH" "${pair##*:}"
done

if llm_profile_apply bogus "$UNIFIED" "$FLASH" 2>/dev/null; then
  ko "llm_profile_apply refuse un profil inconnu"
else
  ok "llm_profile_apply refuse un profil inconnu"
fi

# --- 2. le lanceur dans le conteneur -----------------------------------------
head_ "llm/serve-llm.sh"
STUB="$(mktemp -d)"; printf '#!/bin/sh\necho "$*"\n' > "$STUB/vllm"; chmod +x "$STUB/vllm"
# timeout : l'entrée de l'essai de Xet (hf_xet_unless_blocked) ; XET_RC dit s'il a réussi.
mk_xet_stub() { # mk_xet_stub DIR
  cat > "$1/timeout" <<'STUBEOF'
#!/bin/sh
echo "$*" >> "${XET_LOG:-/dev/null}"
cat > /dev/null
[ -n "$XET_OUT" ] && echo "$XET_OUT"
exit "${XET_RC:-0}"
STUBEOF
  chmod +x "$1/timeout"
}
mk_xet_stub "$STUB"; export XET_LOG="$STUB/xet.log"
serve() { # serve PROFILE -> la ligne de commande vllm
  PATH="$STUB:$PATH" LLM_PROFILE="$1" LLM_MODEL=the-model LLM_MAX_MODEL_LEN=262144 \
    LLM_MAX_NUM_SEQS=2 LLM_GPU_MEM_UTIL=0.45 LLM_MTP_TOKENS=3 \
    bash "$REPO_ROOT/llm/serve-llm.sh" 2>&1
}
q="$(serve qwen27b)"
contains "qwen27b : parseur de raisonnement qwen3" "$q" "--reasoning-parser qwen3"
contains "qwen27b : parseur d'outils qwen3_xml"    "$q" "--tool-call-parser qwen3_xml"
contains "qwen27b : KV en fp8"                     "$q" "--kv-cache-dtype fp8"
contains "qwen27b : chargement fastsafetensors"    "$q" "--load-format fastsafetensors"
contains "qwen27b : tête MTP à 3"                  "$q" -- '"num_speculative_tokens":3'
absent   "qwen27b : pas le gabarit Gemma"          "$q" "tool_chat_template_gemma4"
# rallm suit la recette qwen27b : même format ModelOpt, même gabarit de chat, même tête MTP.
r="$(serve rallm)"
check    "rallm : même ligne vllm que qwen27b"     "$r" "$q"
# orcasaq-batch suit la recette orcasaq : seuls les budgets changent, et ils arrivent par l'env.
b="$(serve orcasaq-batch)"
o="$(serve orcasaq)"
check    "orcasaq-batch : même ligne vllm qu'orcasaq" "$b" "$o"

o="$(serve orcasaq)"
contains "orcasaq : parseur de raisonnement qwen3" "$o" "--reasoning-parser qwen3"
contains "orcasaq : parseur d'outils qwen3_xml"    "$o" "--tool-call-parser qwen3_xml"
contains "orcasaq : KV en fp8"                     "$o" "--kv-cache-dtype fp8"
contains "orcasaq : tête MTP à 3 (valeur passée)"  "$o" -- '"num_speculative_tokens":3'
# Le format est lu depuis config.json par le plugin de l'image : aucun flag de quantification.
absent   "orcasaq : pas de --quantization"         "$o" "--quantization"
absent   "orcasaq : pas de fastsafetensors (chargeur du plugin)" "$o" "fastsafetensors"
absent   "orcasaq : pas le gabarit Gemma"          "$o" "tool_chat_template_gemma4"

g="$(serve gemma)"
contains "gemma : parseur d'outils gemma4"         "$g" "--tool-call-parser gemma4"
contains "gemma : gabarit de chat monté"           "$g" "/app/tool_chat_template_gemma4.jinja"
contains "gemma : quantification modelopt"         "$g" "--quantization modelopt"
# Sur vLLM 0.30 les noyaux MoE FP4 natifs chargent : l'épinglage marlin de la 0.19 est parti.
absent   "gemma : plus de backend marlin"          "$g" "marlin"
# Sans ce flag le cache de préfixe ne touche jamais pour Gemma 4 (15 s le 2e tour au lieu de 0,4 s).
contains "gemma : gestionnaire KV hybride coupé"   "$g" "--disable-hybrid-kv-cache-manager"
absent   "gemma : aucune tête MTP"                 "$g" "speculative-config"
# Le flag est un remède à Gemma, pas une règle : les deux autres gardent le gestionnaire hybride.
absent   "qwen27b : gestionnaire KV hybride conservé" "$q" "disable-hybrid-kv-cache-manager"
absent   "orcasaq : gestionnaire KV hybride conservé" "$o" "disable-hybrid-kv-cache-manager"

# cached_tokens dans l'usage : un drapeau du serveur OpenAI, pas d'une recette. Il n'était posé
# que sur qwen27b ; une box en orcasaq-batch répondait donc sans ce chiffre (16/11/2026). Il vit
# dans le bloc commun : les sept profils l'ont, une seule fois chacun.
# Flash-Next sert un chemin de snapshot : un checkpoint factice, complet, sans config.json
# (hf-offline.sh ne sonde alors pas le Hub, le test reste sans réseau).
FN="$(mktemp -d)"; fsnap="$FN/hub/models--the-model/snapshots/rev0"
mkdir -p "$fsnap" "$FN/hub/models--the-model/refs"; printf 'rev0' > "$FN/hub/models--the-model/refs/main"
printf '{"weight_map":{"w":"w.safetensors"}}' > "$fsnap/model.safetensors.index.json"
: > "$fsnap/tokenizer.json"; : > "$fsnap/w.safetensors"
f="$(HF_HOME="$FN" serve flash-next)"
contains "flash-next : sert le snapshot du disque" "$f" "serve $fsnap --host 0.0.0.0"
# Qwen4 sert UNE révision du checkpoint, par son chemin : le checkpoint apporte du Python que
# vLLM exécute (--trust-remote-code), la box ne doit lancer que les fichiers qui ont été lus.
# Snapshot factice et complet à la révision épinglée : aucun téléchargement, aucun appel au Hub.
Q4REV="$(sed -n 's/^ *QWEN4_REVISION="\([0-9a-f]*\)"$/\1/p' "$REPO_ROOT/llm/serve-llm.sh")"
if [[ "$Q4REV" =~ ^[0-9a-f]{40}$ ]]; then ok "qwen4 : révision épinglée par son commit entier"; else ko "qwen4 : révision épinglée par son commit entier (lu : $Q4REV)"; fi
Q4="$(mktemp -d)"; q4snap="$Q4/hub/models--the-model/snapshots/$Q4REV"; mkdir -p "$q4snap"
printf '{"weight_map":{"w":"w.safetensors"}}' > "$q4snap/model.safetensors.index.json"
: > "$q4snap/config.json"; : > "$q4snap/w.safetensors"
printf '#!/bin/sh\necho "hf $* xet_off=${HF_HUB_DISABLE_XET:-unset}"\n' > "$STUB/hf"; chmod +x "$STUB/hf"
: > "$XET_LOG"
q4="$(HF_HOME="$Q4" serve qwen4)"
contains "qwen4 : sert le snapshot épinglé du disque"  "$q4" "serve $q4snap --host 0.0.0.0"
contains "qwen4 : garde l'id que l'app connaît"        "$q4" "--served-model-name the-model"
absent   "qwen4 : checkpoint complet, aucun téléchargement" "$q4" "hf download"
absent   "qwen4 : ne sonde pas le Hub (chemin local)"  "$q4" "Hugging Face Hub"
contains "qwen4 : code du checkpoint accepté"          "$q4" "--trust-remote-code"
contains "qwen4 : experts requantifiés en MXFP4 au chargement" "$q4" -- '--quantization-config {"moe": "mxfp4"}'
absent   "qwen4 : pas de --quantization (FP8 lu du checkpoint)" "$q4" "--quantization "
contains "qwen4 : KV de 14 Gio, en octets"             "$q4" "--kv-cache-memory-bytes 15032385536"
contains "qwen4 : KV en fp8"                           "$q4" "--kv-cache-dtype fp8"
contains "qwen4 : cache de l'indexeur en fp8"          "$q4" "--attention-config.indexer_kv_dtype fp8"
contains "qwen4 : parseur de raisonnement qwen4"       "$q4" "--reasoning-parser qwen4"
contains "qwen4 : parseur d'outils qwen4"              "$q4" "--tool-call-parser qwen4"
contains "qwen4 : raisonnement coupé par défaut"       "$q4" '--default-chat-template-kwargs {"enable_thinking": false}'
contains "qwen4 : tête MTP à 3, sélection de l'indexeur partagée" "$q4" -- '{"method":"mtp","num_speculative_tokens":3,"index_share_for_mtp_iteration":true}'
absent   "qwen4 : pas les réglages non mesurés des autres recettes" "$q4" "--max-num-batched-tokens"
absent   "qwen4 : pas le gabarit Gemma"                "$q4" "tool_chat_template_gemma4"
# Un shard manquant (téléchargement coupé) : le lanceur relance le téléchargement à la révision
# épinglée, et refuse de servir si le checkpoint reste incomplet.
# Téléchargement seul (switch-model.sh, avant d'arrêter le moteur courant) : checkpoint complet,
# rien à télécharger, sortie 0, et surtout aucun moteur lancé.
q4d="$(HF_HOME="$Q4" LLM_DOWNLOAD_ONLY=1 serve qwen4)"; q4drc=$?
check    "qwen4 téléchargement seul : sort en 0"          "$q4drc" "0"
contains "qwen4 téléchargement seul : le dit"            "$q4d" "download only, not serving"
absent   "qwen4 téléchargement seul : aucun moteur lancé" "$q4d" "serve $q4snap"
absent   "qwen4 téléchargement seul : complet, rien téléchargé" "$q4d" "hf download"
check    "qwen4 : checkpoint complet, Xet pas essayé"   "$(wc -l < "$XET_LOG")" "0"
rm "$q4snap/w.safetensors"
q4i="$(HF_HOME="$Q4" serve qwen4)"; q4rc=$?
contains "qwen4 : checkpoint incomplet, téléchargement à la révision épinglée" "$q4i" "hf download the-model --revision $Q4REV"
# 07/12/2026, box cliente : le réseau coupait chaque poignée TLS de hf_xet vers cas-server, rien
# d'autre ; une heure de bascule pour 0 octet. Avant de télécharger, Xet est essayé sur un petit
# fichier du dépôt : il passe, le téléchargement passe par Xet ; sinon, HTTPS simple.
contains "qwen4 : Xet essayé avant le téléchargement, à la révision épinglée" "$(cat "$XET_LOG")" "python3 - the-model $Q4REV"
contains "qwen4 : …borné dans le temps"                "$(cat "$XET_LOG")" "30 env -u HF_HUB_DISABLE_XET"
contains "qwen4 : Xet passe ⇒ téléchargement par Xet"  "$q4i" "xet_off=unset"
contains "…et le journal le dit"                       "$q4i" "Xet delivers from this network"
q4b="$(HF_HOME="$Q4" XET_RC=1 XET_OUT="ConnectionResetError: [Errno 104]" serve qwen4)"
contains "qwen4 : Xet coupé ⇒ HTTPS simple"            "$q4b" "xet_off=1"
contains "…et le journal dit pourquoi"                 "$q4b" "Xet failed on a test file (ConnectionResetError: [Errno 104])"
q4t="$(HF_HOME="$Q4" XET_RC=124 serve qwen4)"
contains "qwen4 : Xet muet jusqu'au bout ⇒ HTTPS simple" "$q4t" "xet_off=1"
q4n="$(HF_HOME="$Q4" XET_RC=3 XET_OUT="no file of the repository is stored in Xet" serve qwen4)"
contains "qwen4 : rien à essayer ⇒ HTTPS simple"       "$q4n" "xet_off=1"
: > "$XET_LOG"
q4x="$(HF_HOME="$Q4" HF_HUB_DISABLE_XET=0 serve qwen4)"
contains "qwen4 : …sauf si l'environnement en décide"  "$q4x" "xet_off=0"
check    "…sans essai"                                 "$(wc -l < "$XET_LOG")" "0"
absent   "qwen4 : checkpoint resté incomplet, rien n'est servi" "$q4i" "serve $q4snap"
check    "qwen4 : …et le conteneur sort en erreur"     "$q4rc" "1"
q4di="$(HF_HOME="$Q4" LLM_DOWNLOAD_ONLY=1 serve qwen4)"; q4dirc=$?
contains "qwen4 téléchargement seul : télécharge ce qui manque" "$q4di" "hf download the-model --revision $Q4REV"
check    "qwen4 téléchargement seul : incomplet après coup ⇒ erreur" "$q4dirc" "1"
absent   "qwen4 téléchargement seul : jamais de moteur" "$q4di" "serve $q4snap"
rm -rf "$Q4" "$STUB/hf"
# Les recettes qui laissent le téléchargement à `vllm serve` : rien à précharger, et jamais de moteur
# dans un conteneur de téléchargement.
for p_ in qwen27b rallm orcasaq orcasaq-batch gemma; do
  d_="$(LLM_DOWNLOAD_ONLY=1 serve "$p_")"; drc_=$?
  check    "$p_ téléchargement seul : sort en 0"           "$drc_" "0"
  contains "$p_ téléchargement seul : rien à précharger"   "$d_" "nothing to fetch ahead"
  absent   "$p_ téléchargement seul : aucun moteur lancé"  "$d_" "--host 0.0.0.0"
done
fd="$(HF_HOME="$FN" LLM_DOWNLOAD_ONLY=1 serve flash-next)"; fdrc=$?
check    "flash-next téléchargement seul : sort en 0"          "$fdrc" "0"
absent   "flash-next téléchargement seul : aucun moteur lancé" "$fd" "serve $fsnap"
# Quand `vllm serve` télécharge lui-même : le même essai si rien n'est sur disque, aucun sinon.
printf '#!/bin/sh\necho "xet_off=${HF_HUB_DISABLE_XET:-unset} $*"\n' > "$STUB/vllm"
: > "$XET_LOG"
contains "qwen27b sans checkpoint : Xet passe ⇒ vllm serve télécharge par Xet" "$(serve qwen27b)" "xet_off=unset serve"
contains "…Xet essayé sur le dépôt du modèle"          "$(cat "$XET_LOG")" "python3 - the-model main"
contains "qwen27b sans checkpoint : Xet coupé ⇒ HTTPS simple" "$(XET_RC=1 serve qwen27b)" "xet_off=1 serve"
OD="$(mktemp -d)"; mkdir -p "$OD/hub/models--the-model/refs" "$OD/hub/models--the-model/snapshots/r1"
printf 'r1' > "$OD/hub/models--the-model/refs/main"; : > "$OD/hub/models--the-model/snapshots/r1/config.json"
printf '#!/bin/sh\nexit 0\n' > "$STUB/curl"; chmod +x "$STUB/curl"   # le Hub répond
: > "$XET_LOG"
contains "qwen27b sur disque : HTTPS, rien de gros à télécharger" "$(HF_HOME="$OD" serve qwen27b)" "xet_off=1 serve"
check    "…sans essai de Xet"                          "$(wc -l < "$XET_LOG")" "0"
rm -rf "$OD" "$STUB/curl"
printf '#!/bin/sh\necho "$*"\n' > "$STUB/vllm"
for pair in "qwen27b:$q" "rallm:$r" "qwen4:$q4" "orcasaq:$o" "orcasaq-batch:$b" "flash-next:$f" "gemma:$g"; do
  n="$(grep -o -- '--enable-prompt-tokens-details' <<<"${pair#*:}" | wc -l)"
  check "${pair%%:*} : cached_tokens dans l'usage (drapeau commun, une fois)" "$n" "1"
done
rm -rf "$FN"
if ! grep -q 'VLLM_NVFP4_GEMM_BACKEND=\|VLLM_USE_FLASHINFER_MOE_FP4=' "$REPO_ROOT/llm/serve-llm.sh" "$REPO_ROOT/llm/docker-compose.yml"; then
  ok "plus aucun forçage de backend NVFP4 (les trois modèles prennent le noyau natif)"
else
  ko "un forçage de backend NVFP4 traîne dans serve-llm.sh ou le compose"
fi

out="$(PATH="$STUB:$PATH" LLM_PROFILE=bogus LLM_MODEL=m LLM_MAX_MODEL_LEN=1 LLM_MAX_NUM_SEQS=1 \
        LLM_GPU_MEM_UTIL=0.5 bash "$REPO_ROOT/llm/serve-llm.sh" 2>&1)"; rc=$?
check "un profil inconnu sort en 64" "$rc" "64"
contains "…en le nommant" "$out" "unknown LLM_PROFILE: bogus"
rm -rf "$STUB"

# --- 2-bis. démarrer sans le Hub Hugging Face ------------------------------------
# 12 et 13/11/2026, box cliente : l'unité vLLM part 7 s après le noyau, le WiFi
# s'associe 90 s à 3 min plus tard. `vllm serve <id>` liste le dépôt sur le Hub
# à chaque démarrage, sans repli sur le cache : le LLM sortait en boucle, compose
# lisait « unhealthy » et ne lançait ni proxy, ni embed, ni transcription.
head_ "llm/hf-offline.sh"
HF="$(mktemp -d)"; HSTUB="$HF/bin"; mkdir -p "$HSTUB"
# vllm : dit s'il a été lancé hors-ligne, puis sa ligne de commande.
printf '#!/bin/sh\necho "offline=${HF_HUB_OFFLINE:-unset} $*"\n' > "$HSTUB/vllm"
# curl : le Hub répond (CURL_RC=0) ou non ; son argv et son stdin sont gardés.
cat > "$HSTUB/curl" <<'STUBEOF'
#!/bin/sh
echo "$*" >> "$CURL_LOG"
case " $* " in *" -K - "*) cat >> "$CURL_STDIN" ;; esac
exit "${CURL_RC:-0}"
STUBEOF
chmod +x "$HSTUB/vllm" "$HSTUB/curl"
mk_xet_stub "$HSTUB"
export CURL_LOG="$HF/curl.log" CURL_STDIN="$HF/curl.stdin" XET_LOG="$HF/xet.log"
REV=482ca0f3832238542f8f5295dde86b5f22711d80
seed() { # seed MODEL [sans-config] -> un cache HF où refs/main nomme un snapshot
  local d="$HF/home/hub/models--${1//\//--}"
  mkdir -p "$d/refs" "$d/snapshots/$REV"; printf '%s' "$REV" > "$d/refs/main"
  [[ "${2:-}" == sans-config ]] || : > "$d/snapshots/$REV/config.json"
}
engine() { # engine CURL_RC ARGS… -> hf-offline.sh ARGS, Hub joignable ou non
  local rc="$1"; shift
  : > "$CURL_LOG"; : > "$CURL_STDIN"
  env -u HF_HUB_OFFLINE -u HF_TOKEN -u HUGGING_FACE_HUB_TOKEN -u HF_ENDPOINT -u HF_HUB_DISABLE_XET \
    PATH="$HSTUB:$PATH" HF_HOME="$HF/home" CURL_RC="$rc" "${ENGINE_ENV[@]}" \
    bash "$REPO_ROOT/llm/hf-offline.sh" "$@" 2>&1
}
ENGINE_ENV=(HF_PROBE_TIMEOUT=5)

# Premier démarrage : rien sur disque, il FAUT le Hub — jamais hors-ligne.
e="$(engine 6 serve org/absent --port=8000)"
contains "rien sur disque, Hub muet : démarrage en ligne (téléchargement)" "$e" "offline=unset serve org/absent --port=8000"
check    "rien sur disque : le Hub n'est même pas sondé" "$(wc -l < "$CURL_LOG")" "0"

seed org/model
e="$(engine 0 serve org/model --runner=pooling --port=8000)"
contains "sur disque, le Hub répond : rien ne change"  "$e" "offline=unset serve org/model --runner=pooling --port=8000"
contains "…la sonde vise le dépôt du modèle"           "$(cat "$CURL_LOG")" "https://huggingface.co/api/models/org/model"
contains "…bornée dans le temps"                        "$(cat "$CURL_LOG")" "-m 5"
contains "…un 5xx ou un portail captif n'est pas une réponse (-f)" "$(cat "$CURL_LOG")" "-fsS"

e="$(engine 6 serve org/model --runner=pooling --port=8000)"
contains "sur disque, Hub muet : servi depuis le disque" "$e" "offline=1 serve org/model --runner=pooling --port=8000"
contains "…et le journal dit pourquoi, avec la révision" "$e" "does not answer — serving the checkpoint on disk (revision $REV"

# Un téléchargement interrompu laisse refs/main sans config.json : pas un checkpoint.
seed org/partiel sans-config
e="$(engine 6 serve org/partiel)"
contains "refs/main sans config.json : pas hors-ligne"  "$e" "offline=unset serve org/partiel"

# Un HF_HUB_OFFLINE posé par l'opérateur est une décision, dans les deux sens.
ENGINE_ENV=(HF_HUB_OFFLINE=0);  e="$(engine 6 serve org/model)"
contains "HF_HUB_OFFLINE=0 posé à la main est gardé"    "$e" "offline=0 serve org/model"
check    "…sans sonde"                                   "$(wc -l < "$CURL_LOG")" "0"
ENGINE_ENV=(HF_HUB_OFFLINE=1);  e="$(engine 0 serve org/absent)"
contains "HF_HUB_OFFLINE=1 posé à la main est gardé"    "$e" "offline=1 serve org/absent"

# Modèle à accès restreint : le jeton part dans la config de curl, jamais dans son argv.
ENGINE_ENV=(HUGGING_FACE_HUB_TOKEN=hf_SECRET); e="$(engine 0 serve org/model)"
absent   "le jeton n'est pas sur la ligne de commande de curl" "$(cat "$CURL_LOG")" "hf_SECRET"
contains "…il passe par stdin (-K -)"                   "$(cat "$CURL_STDIN")" 'header = "Authorization: Bearer hf_SECRET"'
ENGINE_ENV=(HF_ENDPOINT=https://hub.example); e="$(engine 0 serve org/model)"
contains "HF_ENDPOINT est respecté par la sonde"        "$(cat "$CURL_LOG")" "https://hub.example/api/models/org/model"
ENGINE_ENV=(HF_PROBE_TIMEOUT=5)

# 07/12/2026 : un réseau client coupait chaque connexion TLS de hf_xet (les deux images l'ont).
# L'embed et la transcription essaient Xet avant un premier téléchargement, comme le LLM.
printf '#!/bin/sh\necho "xet_off=${HF_HUB_DISABLE_XET:-unset} $*"\n' > "$HSTUB/vllm"
: > "$XET_LOG"; e="$(engine 6 serve org/absent)"
contains "embed/transcription sans checkpoint : Xet passe ⇒ par Xet" "$e" "xet_off=unset serve org/absent"
contains "…Xet essayé sur ce dépôt"                      "$(cat "$XET_LOG")" "python3 - org/absent main"
e="$(XET_RC=124 engine 6 serve org/absent)"
contains "embed/transcription : Xet muet ⇒ HTTPS simple" "$e" "xet_off=1 serve org/absent"
: > "$XET_LOG"; e="$(engine 6 serve org/model)"
contains "checkpoint sur disque : HTTPS, sans essai"     "$e" "xet_off=1 serve org/model"
check    "…aucun essai de Xet"                           "$(wc -l < "$XET_LOG")" "0"
ENGINE_ENV=(HF_HUB_DISABLE_XET=0); e="$(engine 6 serve org/absent)"
contains "…sauf si l'environnement en décide"            "$e" "xet_off=0 serve org/absent"
ENGINE_ENV=(HF_PROBE_TIMEOUT=5)
printf '#!/bin/sh\necho "offline=${HF_HUB_OFFLINE:-unset} $*"\n' > "$HSTUB/vllm"

# Une image sans curl ne peut pas sonder : elle démarre comme avant, pas hors-ligne.
NOCURL="$HF/nocurl"; mkdir -p "$NOCURL"
for b in bash cat env dirname; do ln -s "$(command -v "$b")" "$NOCURL/$b"; done
cp "$HSTUB/vllm" "$NOCURL/vllm"
e="$(env -u HF_HUB_OFFLINE PATH="$NOCURL" HF_HOME="$HF/home" bash "$REPO_ROOT/llm/hf-offline.sh" serve org/model 2>&1)"
contains "sans curl dans l'image : démarrage inchangé"  "$e" "offline=unset serve org/model"

e="$(engine 0 2>&1)"; rc=$?
check    "sans sous-commande : sort en 64"               "$rc" "64"
e="$(engine 0 serve 2>&1)"; rc=$?
check    "serve sans modèle : sort en 64"                "$rc" "64"

# Le LLM passe par serve-llm.sh, qui prend la même décision avant son `case`.
llm() { # llm CURL_RC -> la ligne vllm de serve-llm.sh pour un modèle sur disque
  : > "$CURL_LOG"
  env -u HF_HUB_OFFLINE PATH="$HSTUB:$PATH" HF_HOME="$HF/home" CURL_RC="$1" \
    LLM_PROFILE=qwen27b LLM_MODEL=org/model LLM_MAX_MODEL_LEN=262144 LLM_MAX_NUM_SEQS=6 \
    LLM_GPU_MEM_UTIL=0.45 LLM_MTP_TOKENS=3 bash "${2:-$REPO_ROOT/llm/serve-llm.sh}" 2>&1
}
l="$(llm 6)"
contains "serve-llm.sh, Hub muet : LLM servi depuis le disque" "$l" "offline=1 serve org/model --host 0.0.0.0"
contains "…avec sa recette intacte"                     "$l" "--tool-call-parser qwen3_xml"
l="$(llm 0)"
contains "serve-llm.sh, le Hub répond : rien ne change" "$l" "offline=unset serve org/model --host 0.0.0.0"
# Un conteneur créé avant ce montage a serve-llm.sh sans hf-offline.sh à côté.
mkdir -p "$HF/alone"; cp "$REPO_ROOT/llm/serve-llm.sh" "$HF/alone/serve-llm.sh"
l="$(llm 6 "$HF/alone/serve-llm.sh")"
contains "serve-llm.sh seul (ancien conteneur) : démarre comme avant" "$l" "offline=unset serve org/model --host 0.0.0.0"
rm -rf "$HF"; unset CURL_LOG CURL_STDIN

# Le compose : la décision est prise par les trois moteurs, et jamais figée.
CH="$(cat "$REPO_ROOT/llm/docker-compose.yml")"
check    "compose : hf-offline.sh monté dans les trois moteurs" \
  "$(grep -c -- '- ./hf-offline.sh:/app/hf-offline.sh:ro' "$REPO_ROOT/llm/docker-compose.yml")" "3"
check    "compose : embed et transcription démarrent par hf-offline.sh" \
  "$(grep -c 'entrypoint: \["/bin/bash", "/app/hf-offline.sh", "serve"\]' "$REPO_ROOT/llm/docker-compose.yml")" "2"
contains "compose : le LLM garde serve-llm.sh"          "$CH" 'entrypoint: ["/bin/bash", "/app/serve-llm.sh"]'
# Un HF_HUB_OFFLINE: "1" en dur rendrait le premier démarrage (téléchargement) impossible.
if grep -Eq '^[[:space:]]+HF_HUB_OFFLINE:' "$REPO_ROOT/llm/docker-compose.yml"; then
  ko "compose : HF_HUB_OFFLINE est figé dans l'environnement d'un service"
else
  ok "compose : HF_HUB_OFFLINE n'est figé nulle part"
fi
proxy_block="$(sed -n '/^  vllm-proxy:/,$p' "$REPO_ROOT/llm/docker-compose.yml")"
absent   "compose : le proxy n'a rien à voir avec le Hub" "$proxy_block" "hf-offline"

# --- 2a. le contexte unifié : tout est épinglé par contenu ----------------------
head_ "llm/unified/"
X="$(cat "$REPO_ROOT/llm/unified/Dockerfile")"
contains "Dockerfile : porte le label que la box reconnaît" "$X" 'LABEL suite366.unified="${UNIFIED_REV}"'
contains "Dockerfile : base v0.30.0 par défaut"     "$X" 'ARG BASE_IMAGE=vllm/vllm-openai:v0.30.0'
contains "Dockerfile : gabarit Gemma embarqué"      "$X" 'COPY tool_chat_template_gemma4.jinja /app/tool_chat_template_gemma4.jinja'
contains "Dockerfile : base paramétrée"             "$X" 'FROM ${BASE_IMAGE}'
contains "Dockerfile : exllamav3 épinglé par sha256" "$X" 'ADD --checksum=sha256:${EXL3_SHA256}'
contains "Dockerfile : compilé pour sm_121"         "$X" 'TORCH_CUDA_ARCH_LIST="${CUDA_ARCH}"'
contains "Dockerfile : correctif arm64 appliqué avant pip" "$X" 'arm64-build.sh'
contains "Dockerfile : plugin épinglé sur un commit" "$X" 'ARG ORCASAQ2_COMMIT='
check    "Dockerfile : le commit du plugin est celui d'UPSTREAM_COMMIT" \
  "$(sed -n 's/^ARG ORCASAQ2_COMMIT=//p' "$REPO_ROOT/llm/unified/Dockerfile")" "$(cat "$REPO_ROOT/llm/unified/UPSTREAM_COMMIT")"
# Huit fichiers du plugin, chacun avec sa somme : aucun ADD sans --checksum.
check    "Dockerfile : 8 fichiers du plugin, tous épinglés" \
  "$(grep -c 'ADD --checksum=sha256:[0-9a-f]\{64\} ${ORCASAQ2}/' "$REPO_ROOT/llm/unified/Dockerfile")" "8"
absent   "Dockerfile : aucun ADD non épinglé"       "$(grep '^ADD ' "$REPO_ROOT/llm/unified/Dockerfile" | grep -v -- '--checksum=')" "ADD"
contains "Dockerfile : le plugin est bien un plugin vLLM (entry point vérifié)" "$X" "vllm.general_plugins"
# Le script de correctif refuse un arbre où upstream aurait déplacé ce qu'il patche.
A="$(cat "$REPO_ROOT/llm/unified/arm64-build.sh")"
contains "arm64-build.sh : échoue si une source x86 attendue manque" "$A" "expected x86 source missing"
contains "arm64-build.sh : échoue si le builtin pause a changé"     "$A" "expected x86 pause builtin missing"
contains "arm64-build.sh : ne touche à rien hors aarch64"           "$A" "nothing to patch"
S_="$(cat "$REPO_ROOT/llm/unified/aarch64_stubs.cpp")"
contains "stubs : les sondes ISA répondent absent"   "$S_" "bool is_avx2_supported() { return false; }"
contains "stubs : la voie CPU refuse plutôt que calculer" "$S_" "TORCH_CHECK(false"

# --- 2b. le conteneur de transcription : compose, nginx, la couche audio -------
head_ "llm/docker-compose.yml + nginx.conf + la couche audio de l'image unifiée"
C="$(cat "$REPO_ROOT/llm/docker-compose.yml")"
contains "compose : service vllm-stt"                 "$C" "container_name: suite366-vllm-stt"
contains "compose : derrière le profil compose stt"   "$C" 'profiles: ["stt"]'
contains "compose : image de transcription interpolée" "$C" 'image: ${VLLM_STT_IMAGE:-'
contains "compose : budget KV explicite"              "$C" -- '--kv-cache-memory-bytes=${STT_KV_CACHE_BYTES:-'
contains "compose : max_model_len borné"              "$C" -- '--max-model-len=${STT_MAX_MODEL_LEN:-'
contains "compose : port dédié"                       "$C" '${BIND_IP}:${STT_PORT:-8003}:8000'
# Le proxy ne doit PAS dépendre du service : un depends_on activerait le profil
# de force et le conteneur tournerait pour tous les modèles.
proxy_block="$(sed -n '/^  vllm-proxy:/,$p' "$REPO_ROOT/llm/docker-compose.yml")"
absent   "compose : le proxy ne dépend pas de vllm-stt" "$proxy_block" "vllm-stt"
# 09/12/2026 : embed et stt attendaient le seul LLM et chargeaient dans la même
# seconde ; en qwen4 la somme des deux pics a figé gb10-c02nqm4 au démarrage.
# La transcription attend l'embed, sans l'exiger (profil embed absent, embed mort).
stt_deps="$(sed -n '/^  vllm-stt:/,/^  vllm-proxy:/p' "$REPO_ROOT/llm/docker-compose.yml" | sed -n '/^    depends_on:/,/^    healthcheck:/p')"
contains "compose : stt attend le LLM"                "$stt_deps" "      vllm-llm:"
contains "compose : stt attend aussi l'embed"         "$stt_deps" "      vllm-embed:"
check    "compose : l'embed attendu sain, et non exigé" "$(grep -A2 '^      vllm-embed:$' <<<"$stt_deps" | tr -d ' ' | tr '\n' ' ')" "vllm-embed: condition:service_healthy required:false "

N="$(cat "$REPO_ROOT/llm/nginx.conf")"
contains "nginx : route /v1/audio/"                   "$N" "location /v1/audio/ {"
contains "nginx : résolution à la requête (resolver)" "$N" "resolver 127.0.0.11"
contains "nginx : proxy_pass par variable"            "$N" 'proxy_pass         $stt_upstream'
# 06/10/2026 : les IP de vllm-llm et vllm-embed ont permuté après un stop/start,
# le proxy figé envoyait les chats à l'embed. Les trois routes résolvent à la requête.
contains "nginx : la route LLM résout à la requête"   "$N" 'proxy_pass         $llm_upstream'
contains "nginx : la route embed résout à la requête" "$N" 'proxy_pass         $embed_upstream'
absent   "nginx : plus aucun bloc upstream statique"  "$N" "upstream vllm_"
# Un bloc upstream statique ferait refuser le démarrage à nginx quand le service
# est absent, et emporterait le LLM et l'embedding avec lui.
absent   "nginx : pas d'upstream statique vers vllm-stt" "$N" "server vllm-stt:8000"
# 13/10/2026 : vLLM ne demande la clé que sur /v1/* ; relayé en catch-all, le
# proxy répondait /tokenize, /invocations, /metrics et /version SANS clé à tout
# pod de la box. Seul /v1/ est relayé, le reste est un 404 du proxy lui-même.
contains "nginx : relais /v1/ (préfixe) vers le LLM" "$N" "location /v1/ {"
root_loc="$(sed -n '/^    location \/ {/,/^    }/p' "$REPO_ROOT/llm/nginx.conf")"
contains "nginx : location / existe et répond 404"  "$root_loc" "return 404;"
absent   "nginx : plus de relais nu sur location /"  "$root_loc" "proxy_pass"
check    "nginx : deux relais vers le LLM, /v1/models et /v1/" "$(grep -c 'set                \$llm_upstream' "$REPO_ROOT/llm/nginx.conf")" "2"
contains "nginx : /health reste servi par le proxy"  "$N" "location = /health {"

# Les journaux : rien ne les tournait (ni daemon.json sur DGX OS, ni option
# ici), et vLLM écrit une ligne par requête. 50 Mo x 5 par conteneur, les quatre.
contains "compose : rotation json-file déclarée"     "$C" "driver: json-file"
contains "compose : 50 Mo par fichier"               "$C" 'max-size: "50m"'
contains "compose : 5 fichiers"                      "$C" 'max-file: "5"'
check    "compose : les quatre services tournent leurs journaux" "$(grep -c 'logging: \*default-logging' "$REPO_ROOT/llm/docker-compose.yml")" "4"
check    "compose : les quatre services retirent NET_RAW (CVE-2026-98432)" "$(grep -c '^    cap_drop: \[NET_RAW\]$' "$REPO_ROOT/llm/docker-compose.yml")" "4"
absent   "compose : aucune capacité ajoutée" "$C" "cap_add"

contains "Dockerfile : soundfile épinglé"             "$X" "soundfile=="
contains "Dockerfile : PyAV épinglé"                  "$X" "av=="
# Sur les lignes RUN, pas dans les commentaires qui expliquent justement pourquoi pas.
absent   "Dockerfile : pas de vllm[audio] (re-résolution de vllm sur arm64)" "$(grep -A2 '^RUN' "$REPO_ROOT/llm/unified/Dockerfile")" 'vllm[audio]'
# Le contexte est llm/ (le gabarit y vit) : .env n'a rien à faire dans un build.
contains ".dockerignore : .env exclu du contexte"     "$(cat "$REPO_ROOT/llm/.dockerignore")" ".env"

# Le chart reçoit le modèle, vide quand le profil n'en a pas, et install.sh le substitue.
contains "values.yaml : VLLM_MODEL_TRANSCRIPTION"     "$(cat "$REPO_ROOT/values.yaml")" 'VLLM_MODEL_TRANSCRIPTION: "@STT_MODEL@"'
contains "lib/suite.sh : substitue @STT_MODEL@"       "$(cat "$REPO_ROOT/lib/suite.sh")" '@STT_MODEL@|$LLM_STT_MODEL'
V="$(cat "$REPO_ROOT/lib/vllm.sh")"
contains "lib/vllm.sh : COMPOSE_PROFILES dans .env (embed + stt selon le profil)" "$V" 'COMPOSE_PROFILES=$(llm_compose_profiles "$LLM_P_EMBED" "$LLM_STT_MODEL")'
contains "lib/vllm.sh : l'embed n'est attendu que si le profil le sert" "$V" 'if [[ "$LLM_P_EMBED" == "1" ]]; then'
contains "lib/suite.sh : le chart reçoit l'embed servi, pas le modèle brut" "$(cat "$REPO_ROOT/lib/suite.sh")" '@EMBED_MODEL@|$EMBED_MODEL_SERVED'
contains "compose : l'embed derrière un profil"      "$(cat "$REPO_ROOT/llm/docker-compose.yml")" 'profiles: ["embed"]'
contains "compose : le proxy n'exige pas l'embed"    "$(python3 -c "
import re,sys; t=open('$REPO_ROOT/llm/docker-compose.yml').read(); i=t.index('vllm-proxy:'); print(t[i:])")" 'required: false'
contains "lib/vllm.sh : STT_MODEL dans .env"          "$V" 'STT_MODEL=$LLM_STT_MODEL'
contains "lib/vllm.sh : résout l'image moteur avant d'écrire .env" "$V" "ensure_engine_image"
contains "lib/vllm.sh : ne construit que Flash-Next à part"  "$V" 'if [[ "$LLM_P_NEEDS_BUILD" == "1" ]]; then build_profile_image "$VLLM_LLM_IMAGE" "$LLM_P_BUILD_DIR"; fi'
contains "lib/vllm.sh : la transcription reçoit l'image moteur" "$V" 'VLLM_STT_IMAGE="$ENGINE_IMAGE"'

# --- 3. switch-model.sh sur une fausse box ------------------------------------
head_ "switch-model.sh"
BOX="$(mktemp -d)"; mkdir -p "$BOX/llm"; cp "$REPO_ROOT/llm/profiles.sh" "$BOX/llm/"
cat > "$BOX/llm/.env" <<EOF
VLLM_IMAGE=$BASE
VLLM_LLM_IMAGE=$FLASH
LLM_PROFILE=flash-next
LLM_MODEL=nvidia/Qwen3.8-Flash-Next-NVFP4
LLM_GPU_MEM_UTIL=0.71
LLM_MAX_MODEL_LEN=131072
LLM_MAX_NUM_SEQS=2
BIND_IP=10.99.0.1
PROXY_PORT=8000
EOF
printf '  VLLM_MODEL_HIGH: "nvidia/Qwen3.8-Flash-Next-NVFP4"\n  VLLM_MAX_CONTEXT_WINDOW: "131072"\n' > "$BOX/values.yaml"
sw() { DATA_DIR="$BOX" bash "$REPO_ROOT/switch-model.sh" "$@" 2>&1; }

l="$(sw list)"
contains "list : les quatre profils"     "$l" "qwen27b"
contains "list : rallm listé avec son modèle" "$l" "rallm         Devanaai/RaLLM-v2.4-NVFP4"
contains "list : orcasaq listé avec sa transcription" "$l" "orcasaq"
contains "list : marque l'actif"         "$l" "*flash-next"
contains "list : qwen4 marqué par défaut" "$(grep -F 'Qwen/Qwen4-35B-A3B-FP8' <<<"$l")" "[default]"
contains "list : qwen27b marqué déprécié" "$(grep -F 'nvidia/Qwen3.8-27B-NVFP4' <<<"$l")" "[deprecated]"
absent   "list : orcasaq-batch pas déprécié" "$(grep -F 'orcasaq-batch' <<<"$l")" "[deprecated]"
s_="$(sw status)"
contains "status : lit le profil de .env" "$s_" "profile        flash-next"
contains "status : lit les valeurs du chart" "$s_" "chart values   nvidia/Qwen3.8-Flash-Next-NVFP4"
contains "status : transcription absente sur flash-next" "$s_" "transcription  none for this profile"

sw bogus >/dev/null 2>&1; check "un profil inconnu sort en erreur" "$?" "1"

d="$(sw qwen27b --dry-run)"
contains "dry-run : nouveau modèle dans .env"   "$d" "LLM_MODEL=nvidia/Qwen3.8-27B-NVFP4"
contains "dry-run : nouvelle fraction"          "$d" "LLM_GPU_MEM_UTIL=0.45"
# Sans docker sous la main, VLLM_IMAGE (une base nue) n'est pas reconnue comme
# unifiée : l'image moteur est celle que la box construit, et le dry-run le dit.
contains "dry-run : image moteur = l'unifiée construite sur la box" "$d" "VLLM_LLM_IMAGE=$UNIFIED"
contains "dry-run : annonce le build de l'image unifiée" "$d" "image build: $UNIFIED (from $BASE + llm/unified/"
contains "dry-run : contexte annoncé à l'app"   "$d" "VLLM_MAX_CONTEXT_WINDOW -> 200000"
contains "dry-run : cible la ligne AIModel LLM" "$d" -- '"modelType" = '"'"'LLM'"'"
contains "dry-run : borne aux agents des 3 modèles connus" "$d" "'nvidia/Gemma-4-26B-A4B-NVFP4'"
# Plusieurs organisations sur une box : le renommage ne touche que NOS lignes
# (un vLLM distant qu'un admin d'org a branché garde son modèle), et les agents
# suivent l'organisation qui possède une de ces lignes.
contains "dry-run : le renommage LLM est borné à NOS providers"   "$d" '"providerId" IN (SELECT id FROM ours)'
absent   "dry-run : plus de renommage sur TOUT provider VLLM"      "$d" "WHERE provider = 'VLLM')"
contains "dry-run : les agents suivent leur organisation"         "$d" '"organizationId" IN (SELECT "organizationId" FROM ours)'
contains "dry-run : ours est défini avant d'être lu (CTE non récursive)" "$d" "WITH ours AS ("
# La ligne d'embedding n'est jamais RENOMMÉE (elle sert un autre modèle) ; elle
# est allumée/éteinte avec l'embed, comme la ligne de transcription. Cette fausse
# box n'a pas EMBED_MODEL dans .env : le défaut de l'installeur est pris, jamais ''.
contains "dry-run : le renommage ne vise que les lignes LLM" "$d" '"modelType" = '"'"'LLM'"'"' AND "supportsTranscription" = false'
contains "dry-run qwen27b : SQL — la ligne d'embedding est servie" "$d" "\\set embed 'Qwen/Qwen3-VL-Embedding-8B'"
contains "dry-run qwen27b : SQL — dimensions du vecteur" "$d" "\\set embed_dims 4096"
contains "dry-run qwen27b : SQL — défaut d'organisation (embedding)" "$d" 'SET "defaultEmbeddingModelId" = e.id'
contains "dry-run qwen27b : chart informé (embedding)" "$d" "VLLM_MODEL_EMBEDDING -> Qwen/Qwen3-VL-Embedding-8B"
contains "dry-run qwen27b : conteneur embed conservé" "$d" "suite366-vllm-embed kept"
absent "dry-run : ne modifie rien"              "$(cat "$BOX/llm/.env")" "qwen27b"

# rallm : la bascule de qwen27b, au nom du modèle près — les trois endroits où l'id vit
# (.env, chart, lignes AIModel/Agent) reçoivent celui de RaLLM, et il entre dans la liste
# des modèles de la box : sans lui, les agents d'une box passée sur rallm ne suivraient plus
# la bascule suivante.
r_="$(sw rallm --dry-run)"
contains "dry-run rallm : modèle dans .env"        "$r_" "LLM_MODEL=Devanaai/RaLLM-v2.4-NVFP4"
contains "dry-run rallm : profil dans .env"        "$r_" "LLM_PROFILE=rallm"
contains "dry-run rallm : même image moteur que qwen27b" "$r_" "VLLM_LLM_IMAGE=$UNIFIED"
contains "dry-run rallm : fraction de qwen27b"     "$r_" "LLM_GPU_MEM_UTIL=0.45"
contains "dry-run rallm : 6 slots"                 "$r_" "LLM_MAX_NUM_SEQS=6"
contains "dry-run rallm : tête MTP à 3"            "$r_" "LLM_MTP_TOKENS=3"
contains "dry-run rallm : transcription activée"   "$r_" "STT_MODEL=$STT_MODEL"
contains "dry-run rallm : conteneur embed conservé" "$r_" "suite366-vllm-embed kept"
contains "dry-run rallm : contexte annoncé à l'app" "$r_" "VLLM_MAX_CONTEXT_WINDOW -> 200000"
contains "dry-run rallm : SQL — le modèle"         "$r_" "\\set model 'Devanaai/RaLLM-v2.4-NVFP4'"
contains "dry-run rallm : 35 Go libres exigés (25 + 10)" "$r_" "needs 35 GB free (25 + 10 margin)"
absent   "dry-run rallm : aucun build de l'image Flash-Next" "$r_" "image build: $FLASH"
contains "dry-run : les agents en RaLLM suivent la bascule suivante" "$d" "'Devanaai/RaLLM-v2.4-NVFP4'"

# qwen4 : son image vient d'un registre, épinglée par digest. La bascule la tire (le modèle
# en place continue de servir pendant ce temps) et ne construit rien, ni elle ni Flash-Next ;
# la transcription et l'embed restent sur l'image moteur.
q4_="$(sw qwen4 --dry-run)"
contains "dry-run qwen4 : modèle dans .env"          "$q4_" "LLM_MODEL=Qwen/Qwen4-35B-A3B-FP8"
contains "dry-run qwen4 : profil dans .env"          "$q4_" "LLM_PROFILE=qwen4"
contains "dry-run qwen4 : son image dans .env"       "$q4_" "VLLM_LLM_IMAGE=$LLM_QWEN4_IMAGE"
contains "dry-run qwen4 : image tirée, annoncée"     "$q4_" "engine image: $LLM_QWEN4_IMAGE (the profile's own, pulled unless already there)"
absent   "dry-run qwen4 : aucun build de l'image Flash-Next" "$q4_" "image build: $FLASH"
# Sur cette fausse box l'image unifiée reste à construire : le dry-run le dit pour la transcription.
contains "dry-run qwen4 : l'image unifiée n'est construite que pour la transcription" "$q4_" "image build: $UNIFIED (from $BASE + llm/unified/, unless already built — the transcription engine runs it)"
contains "dry-run qwen4 : la transcription garde l'image moteur" "$q4_" "transcription engine: $UNIFIED (the engine image)"
contains "dry-run qwen4 : 6 slots"                   "$q4_" "LLM_MAX_NUM_SEQS=6"
contains "dry-run qwen4 : tête MTP à 3"              "$q4_" "LLM_MTP_TOKENS=3"
contains "dry-run qwen4 : transcription activée"     "$q4_" "STT_MODEL=$STT_MODEL"
contains "dry-run qwen4 : conteneur embed conservé"  "$q4_" "suite366-vllm-embed kept"
contains "dry-run qwen4 : contexte annoncé à l'app"  "$q4_" "VLLM_MAX_CONTEXT_WINDOW -> 200000"
contains "dry-run qwen4 : swappiness hôte"           "$q4_" "swappiness host default"
contains "dry-run qwen4 : 75 Go libres exigés (65 + 10)" "$q4_" "needs 75 GB free (65 + 10 margin)"
contains "dry-run : les agents en Qwen4 suivent la bascule suivante" "$d" "'Qwen/Qwen4-35B-A3B-FP8'"

# Flash-Next et OrcaSAQ demandent un build, chacun depuis son contexte ; seul
# Flash-Next touche à la swappiness.
f="$(sw flash-next --dry-run)"
contains "dry-run flash-next : annonce le build" "$f" "image build: $FLASH"
contains "dry-run flash-next : depuis llm/flash-next/" "$f" "llm/flash-next/"
contains "dry-run flash-next : swappiness 10"    "$f" "swappiness 10"
absent   "dry-run qwen27b : aucun build de l'image Flash-Next" "$d" "image build: $FLASH"
o_="$(sw orcasaq --dry-run)"
contains "dry-run orcasaq : même image moteur que qwen27b" "$o_" "VLLM_LLM_IMAGE=$UNIFIED"
contains "dry-run orcasaq : annonce le build de l'image unifiée" "$o_" "image build: $UNIFIED"
absent   "dry-run orcasaq : plus d'image EXL3 à part" "$o_" "vllm-exl3"
contains "dry-run orcasaq : swappiness hôte"     "$o_" "swappiness host default"
contains "dry-run orcasaq : transcription activée" "$o_" "STT_MODEL=$STT_MODEL"
absent   "dry-run orcasaq : aucun build de l'image Flash-Next" "$o_" "image build: $FLASH"

# Le disque du premier démarrage : la fausse box n'a aucun checkpoint, le dry-run
# dit ce qu'il faudrait (profil + 10 Go) et ce que le disque a — `df` vient du
# PATH, donc un faux df fait dire au dry-run ce que la bascule refuserait.
contains "dry-run qwen27b : 35 Go libres exigés (25 + 10)"  "$d" "needs 35 GB free (25 + 10 margin)"
contains "dry-run flash-next : 150 Go libres exigés"       "$f" "needs 150 GB free (140 + 10 margin)"
contains "dry-run flash-next : le téléchargement est annoncé" "$f" "the first start downloads ~140 GB"
DF="$(mktemp -d)"; printf '#!/bin/sh\nprintf "Avail\\n1G\\n"\n' > "$DF/df"; chmod +x "$DF/df"
f1="$(PATH="$DF:$PATH" sw flash-next --dry-run)"
contains "dry-run flash-next : avec 1 Go libre, la bascule refuserait" "$f1" "the switch would refuse to start"
contains "…en disant ce que le disque a"                   "$f1" "has 1 GB"
printf '#!/bin/sh\nprintf "Avail\\n500G\\n"\n' > "$DF/df"
f2="$(PATH="$DF:$PATH" sw flash-next --dry-run)"
absent   "dry-run flash-next : avec 500 Go libres, rien à refuser" "$f2" "would refuse"
contains "…et le dry-run le dit"                           "$f2" "has 500 GB"
rm -rf "$DF"

# suite-366 >= 1.19.0 : plus aucune ligne AIModel pour le vLLM de la box
# (provider inclus system-local, modèle lu dans state.json) — l'étape 5 (SQL)
# disparaît ; 1.18, une version inconnue ou illisible gardent l'ancien chemin.
# Un faux k3s : le cluster est illisible, seule l'épingle de values.yaml compte.
K3="$(mktemp -d)"; printf '#!/bin/sh\nexit 0\n' > "$K3/k3s"; chmod +x "$K3/k3s"
VSAVE="$(cat "$BOX/values.yaml")"
for t in 1.18.0 garbage 1.19.0-rc.1; do
  { printf 'image:\n  tag: "%s"\n' "$t"; printf '%s\n' "$VSAVE"; } > "$BOX/values.yaml"
  v_="$(PATH="$K3:$PATH" sw qwen27b --dry-run)"
  contains "dry-run app $t : le SQL est montré (ancien chemin)" "$v_" "\\set stt '$STT_MODEL'"
  absent   "dry-run app $t : pas d'annonce « SQL: none »"       "$v_" "SQL: none"
done
for t in 1.19.0 1.20.2; do
  { printf 'image:\n  tag: "%s"\n' "$t"; printf '%s\n' "$VSAVE"; } > "$BOX/values.yaml"
  v_="$(PATH="$K3:$PATH" sw qwen27b --dry-run)"
  contains "dry-run app $t : aucun SQL, le modèle vient de state.json" "$v_" "SQL: none — the app ($t) reads the model from state.json"
  absent   "dry-run app $t : aucune requête construite"              "$v_" "\\set stt"
  contains "dry-run app $t : values.yaml reste mis à jour (repli env)" "$v_" "VLLM_MAX_CONTEXT_WINDOW -> 200000"
done
printf '%s\n' "$VSAVE" > "$BOX/values.yaml"
rm -rf "$K3"
# La vraie bascule : l'étape 5 entière est sous la même garde.
step5="$(sed -n '/^# --- 5\. the rows/,/^# --- 6\./p' "$REPO_ROOT/switch-model.sh")"
contains "étape 5 : gardée par APP_LOCAL_PROVIDER" "$step5" 'if [[ "$APP_LOCAL_PROVIDER" == 1 ]]; then'
check    "étape 5 : un seul build_sql, dans la branche else" "$(sed -n '/^if \[\[ "\$APP_LOCAL_PROVIDER" == 1 \]\]; then/,/^fi$/p' <<<"$step5" | sed -n '/^else$/,/^fi$/p' | grep -c 'build_sql |')" "1"

# --- 3b. la transcription suit le profil ---------------------------------------
head_ "switch-model.sh : transcription"
contains "dry-run qwen27b : STT_MODEL dans .env"        "$d" "STT_MODEL=$STT_MODEL"
contains "dry-run qwen27b : profils compose embed + stt" "$d" "COMPOSE_PROFILES=embed,stt"
# La fausse box date d'avant la transcription (pas de STT_PORT) : le port doit
# tomber sur 8003, pas sur vide — le vide envoyait le warm-up sur le 80 de Traefik.
contains "dry-run qwen27b : STT_PORT par défaut sur une box d'avant" "$d" "STT_PORT=8003"
contains "dry-run qwen27b : la transcription tourne sur l'image moteur" "$d" "transcription engine: $UNIFIED"
contains "dry-run qwen27b : conteneur démarré après le moteur" "$d" "suite366-vllm-stt up after the engine is healthy"
contains "dry-run qwen27b : chart informé"              "$d" "VLLM_MODEL_TRANSCRIPTION -> $STT_MODEL"
contains "dry-run qwen27b : SQL — la ligne de transcription" "$d" '"supportsTranscription", "supportsTools", "supportsVision", "isEnabled"'
contains "dry-run qwen27b : SQL — modèle passé à psql"  "$d" "\\set stt '$STT_MODEL'"
contains "dry-run qwen27b : SQL — défaut d'organisation" "$d" 'SET "defaultTranscriptionModelId" = s.id'
contains "dry-run qwen27b : SQL — bornée à NOS providers vLLM" "$d" "http://10.99.0.1:8000/%"
contains "dry-run qwen27b : SQL — id fourni (Prisma ne le génère que côté client)" "$d" "gen_random_uuid()::text"
# Trouvé à la deuxième bascule réelle : la ligne STT est modelType LLM elle aussi,
# et le renommage du modèle génératif la percutait sur la clé unique.
contains "dry-run : le renommage LLM épargne la ligne de transcription" "$d" '"modelType" = '"'"'LLM'"'"' AND "supportsTranscription" = false'
# Vers un profil sans transcription : tout s'éteint, rien ne reste à moitié allumé.
contains "dry-run flash-next : STT_MODEL vidé"          "$f" "STT_MODEL="$'\n'
contains "dry-run flash-next : profil compose embed seul" "$f" "COMPOSE_PROFILES=embed"$'\n'
contains "dry-run flash-next : conteneur arrêté AVANT le moteur" "$f" "taken down before the engine starts"
contains "dry-run flash-next : SQL — modèle vide"       "$f" "\\set stt ''"
contains "dry-run flash-next : SQL — défaut effacé"     "$f" 'SET "defaultTranscriptionModelId" = NULL'
absent   "dry-run flash-next : pas d'image moteur à construire" "$f" "image build: $UNIFIED"
# Vers orcasaq-batch : les DEUX moteurs annexes tombent avant le moteur, le
# chart et la base le disent, et aucun des deux ne reste à moitié allumé.
head_ "switch-model.sh : orcasaq-batch (seul sur la box)"
ob="$(sw orcasaq-batch --dry-run)"
contains "dry-run orcasaq-batch : fraction 0.80"      "$ob" "LLM_GPU_MEM_UTIL=0.80"
contains "dry-run orcasaq-batch : 8 slots"            "$ob" "LLM_MAX_NUM_SEQS=8"
contains "dry-run orcasaq-batch : aucun profil compose" "$ob" "COMPOSE_PROFILES="$'\n'
contains "dry-run orcasaq-batch : STT_MODEL vidé"      "$ob" "STT_MODEL="$'\n'
contains "dry-run orcasaq-batch : embed retiré AVANT le moteur" "$ob" "suite366-vllm-embed taken down before the engine starts"
contains "dry-run orcasaq-batch : chart — pas d'embedding" "$ob" 'VLLM_MODEL_EMBEDDING -> "" (this profile runs the generative model alone)'
contains "dry-run orcasaq-batch : SQL — embed vide"    "$ob" "\\set embed ''"
contains "dry-run orcasaq-batch : SQL — lignes EMBEDDING éteintes" "$ob" '"modelType" = '"'"'EMBEDDING'"'"' AND "isEnabled" = true'
contains "dry-run orcasaq-batch : SQL — défaut embedding effacé" "$ob" 'SET "defaultEmbeddingModelId" = NULL'
contains "dry-run orcasaq-batch : l'opérateur sait que le modèle tourne seul" "$ob" "runs the generative model ALONE"
contains "list : orcasaq-batch listé"                  "$l" "orcasaq-batch"
# La ligne d'embedding suit l'embed (posée/éteinte), elle n'est jamais renommée :
# le renommage vise les lignes LLM, l'embedding a son propre bloc.
contains "dry-run : la ligne d'embedding a son propre bloc (jamais renommée)" "$d" "'EMBEDDING', 8192, 0"
contains "dry-run flash-next : l'embed reste servi"     "$f" "VLLM_MODEL_EMBEDDING -> Qwen/Qwen3-VL-Embedding-8B"
rm -rf "$BOX"

# --- 4. le pont vers l'app : state.json ---------------------------------------
head_ "switch-model.sh publish-state (pont UI)"
BOX2="$(mktemp -d)"; mkdir -p "$BOX2/llm" "$BOX2/models/hub/models--nvidia--Qwen3.8-27B-NVFP4"
cp "$REPO_ROOT/llm/profiles.sh" "$BOX2/llm/"
printf 'VLLM_IMAGE=%s\nLLM_PROFILE=qwen27b\nLLM_MODEL=nvidia/Qwen3.8-27B-NVFP4\nMODELS_DIR=%s/models\n' \
  "$BASE" "$BOX2" > "$BOX2/llm/.env"
DATA_DIR="$BOX2" LLM_STATE_DIR="$BOX2/llm-state" bash "$REPO_ROOT/switch-model.sh" publish-state >/dev/null 2>&1
STATE="$BOX2/llm-state/state.json"
if [[ -f "$STATE" ]]; then ok "state.json est écrit"; else ko "state.json est écrit"; fi
if python3 -m json.tool "$STATE" >/dev/null 2>&1; then ok "state.json est du JSON valide"; else ko "state.json est du JSON valide"; fi
probe() { python3 -c "import json,sys; d=json.load(open('$STATE')); print($1)" 2>/dev/null; }
check "state : profil actif"           "$(probe 'd["active"]')" "qwen27b"
check "state : les sept profils"       "$(probe 'len(d["profiles"])')" "7"
# La pastille de l'app : un booléen par profil, faux pour les deux profils courants.
check "state : profils sans pastille « déprécié »" "$(probe '[p["key"] for p in d["profiles"] if p["deprecated"] is False]')" "['qwen4', 'orcasaq-batch']"
# La carte de RaLLM dans l'app : son modèle, la fenêtre de qwen27b, et un checkpoint
# qui n'est PAS sur ce disque (seul celui de qwen27b y est) — 22 Go à télécharger.
check "state : rallm publie son modèle" "$(probe '[p for p in d["profiles"] if p["key"]=="rallm"][0]["model"]')" "Devanaai/RaLLM-v2.4-NVFP4"
check "state : rallm publie la fenêtre de qwen27b" "$(probe '[p for p in d["profiles"] if p["key"]=="rallm"][0]["context_window"]')" "200000"
check "state : rallm pas encore téléchargé" "$(probe '[p for p in d["profiles"] if p["key"]=="rallm"][0]["downloaded"]')" "False"
# Ce que la carte du profil annonce : avec ou sans embed (recherche documentaire).
check "state : qwen27b annonce son embed"     "$(probe '[p for p in d["profiles"] if p["key"]=="qwen27b"][0]["embed"]')" "True"
check "state : orcasaq-batch n'en annonce pas" "$(probe '[p for p in d["profiles"] if p["key"]=="orcasaq-batch"][0]["embed"]')" "False"
check "state : moteur d'embedding publié"      "$(probe 'sorted(d["embed"].keys())')" "['health', 'model', 'state']"
# La fausse box n'a que la base nue et pas d'image unifiée construite (pas de docker
# ici) : la bascule compilerait d'abord, et l'UI doit le dire — pour les trois profils.
check "state : orcasaq demande un build (image unifiée absente)" "$(probe '[p for p in d["profiles"] if p["key"]=="orcasaq"][0]["needs_build"]')" "True"
check "state : qwen27b aussi (même image moteur)" "$(probe '[p for p in d["profiles"] if p["key"]=="qwen27b"][0]["needs_build"]')" "True"
check "state : orcasaq annonce sa transcription" "$(probe '[p for p in d["profiles"] if p["key"]=="orcasaq"][0]["stt_model"]')" "$STT_MODEL"
check "state : statut de bascule au repos" "$(probe 'd["switch"]["status"]')" "idle"
# Ce que l'UI doit pouvoir dire à l'admin AVANT qu'il clique : ce modèle est-il
# déjà sur le disque, ou est-ce 133 Go à télécharger ?
check "state : checkpoint présent détecté" "$(probe '[p for p in d["profiles"] if p["key"]=="qwen27b"][0]["downloaded"]')" "True"
check "state : checkpoint absent détecté"  "$(probe '[p for p in d["profiles"] if p["key"]=="flash-next"][0]["downloaded"]')" "False"
# Le checkpoint est là : rien à télécharger, donc rien à exiger du disque.
# (Un values.yaml : sans lui le dry-run s'arrête dans build_sql, avant la ligne.)
printf '  VLLM_MODEL_HIGH: "nvidia/Qwen3.8-27B-NVFP4"\n  VLLM_EMBEDDING_DIMENSIONS: "4096"\n' > "$BOX2/values.yaml"
d2="$(DATA_DIR="$BOX2" bash "$REPO_ROOT/switch-model.sh" qwen27b --dry-run 2>&1)"
contains "dry-run : checkpoint présent, pas de téléchargement ni d'exigence" "$d2" "already on disk (no download)"
absent   "…pas de seuil affiché"                     "$d2" "GB free"
check "state : flash-next demande un build" "$(probe '[p for p in d["profiles"] if p["key"]=="flash-next"][0]["needs_build"]')" "True"
# Ce que la carte du profil peut annoncer : avec ou sans transcription.
check "state : qwen27b annonce sa transcription" "$(probe '[p for p in d["profiles"] if p["key"]=="qwen27b"][0]["stt_model"]')" "$STT_MODEL"
check "state : flash-next n'en annonce pas"      "$(probe '[p for p in d["profiles"] if p["key"]=="flash-next"][0]["stt_model"]')" ""
check "state : moteur de transcription publié"   "$(probe 'sorted(d["stt"].keys())')" "['health', 'model', 'state']"
# Aucun secret ne doit transiter par le répertoire partagé avec le pod.
if grep -rqi "api.key\|sk-" "$BOX2/llm-state/" 2>/dev/null; then
  ko "le répertoire partagé ne contient aucun secret"
else
  ok "le répertoire partagé ne contient aucun secret"
fi
rm -rf "$BOX2"

printf '\n%d ok, %d KO\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
