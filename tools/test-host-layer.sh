#!/usr/bin/env bash
# =============================================================================
# Self-test of the host layer — no hardware, no Docker, no root.
#
# What it guards:
#   • host-layer.sh is what tools/bundle-host-layer.sh produces from this tree
#     (a stale committed copy would be signed and shipped), and unpacks to the
#     very files it was built from, with the installer's modes;
#   • `switch-model.sh converge` turns a July 2026 box (LLM_MODEL, no profile,
#     no cache dir, no transcription keys, base image already moved to v0.29.0
#     by the channel) into a profile-driven one WITHOUT moving its model: Gemma
#     keeps its pinned nightly, tuned budgets are kept, missing keys get the
#     installer's defaults, the transcription engine the profile allows comes up, the
#     proxy is reloaded, the units are rewritten;
#   • update.sh's in-place values.yaml patch adds every missing app <-> host
#     bridge, is idempotent, and leaves a current file untouched;
#   • a missing stamp shows up as an update — only on a box with a vLLM stack.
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
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# --- 1. le bundle ---------------------------------------------------------------
head_ "host-layer.sh"
if "$REPO_ROOT/tools/bundle-host-layer.sh" --stdout | cmp -s - "$REPO_ROOT/host-layer.sh"; then
  ok "host-layer.sh est à jour (régénération identique octet pour octet)"
else
  ko "host-layer.sh est PÉRIMÉ — lance tools/bundle-host-layer.sh et committe le résultat"
fi
X="$WORK/extract"; bash "$REPO_ROOT/host-layer.sh" extract "$X" >/dev/null 2>&1 || ko "extract a échoué"
n=0; bad=0
while IFS= read -r f; do
  n=$((n+1)); cmp -s "$REPO_ROOT/$f" "$X/$f" || { bad=$((bad+1)); ko "contenu différent : $f"; }
done < <(bash "$REPO_ROOT/host-layer.sh" list)
[[ "$bad" == 0 ]] && ok "les $n fichiers extraits sont identiques aux sources"
check "switch-model.sh est root-only (750)" "$(stat -c %a "$X/switch-model.sh")" "750"
check "serve-llm.sh est exécutable (755)"   "$(stat -c %a "$X/llm/serve-llm.sh")" "755"
check "profiles.sh est une donnée (644)"     "$(stat -c %a "$X/llm/profiles.sh")" "644"
contains "le bundle embarque le contexte Flash-Next" "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/flash-next/Dockerfile"
contains "le bundle embarque le contexte unifié"     "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/unified/Dockerfile"
contains "…avec son correctif arm64"                 "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/unified/arm64-build.sh"
contains "…et ses stubs"                             "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/unified/aarch64_stubs.cpp"
contains "…et le .dockerignore du contexte llm/"     "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/.dockerignore"
# Monté dans les trois moteurs : absent du bundle, docker créerait un RÉPERTOIRE à sa place.
contains "le bundle embarque hf-offline.sh"          "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/hf-offline.sh"
absent   "plus de contexte STT ni EXL3 à part"       "$(bash "$REPO_ROOT/host-layer.sh" list)" "llm/stt/"
absent   "le bundle ne transporte pas de doc"        "$(bash "$REPO_ROOT/host-layer.sh" list)" "README"

# --- 2. converge sur une box de juillet ----------------------------------------------
head_ "switch-model.sh converge (box de juillet 2026)"
STUB="$WORK/stub"; mkdir -p "$STUB"
cat > "$STUB/docker" <<'STUBEOF'
#!/bin/bash
echo "docker $*" >> "$DOCKER_LOG"
case "$1 $2" in
  "inspect -f")
    # health / state / image for any container; healthy so the waits return at once
    # STUB_NO_EMBED=1: the embed container does not exist (a box on orcasaq-batch).
    if [[ "$4" == suite366-vllm-embed && "${STUB_NO_EMBED:-0}" == 1 ]]; then exit 1; fi
    case "$3" in
      *Health*) echo healthy ;;
      *Status*) echo running ;;
      *) echo "img" ;;
    esac ;;
  # every image is present (no build, no pull) — except the one a test names
  # in STUB_MISSING_IMAGE, which the box has to build; STUB_BUILD_FAIL=1 makes
  # that build fail. The label query (`-f '{{index .Config.Labels …}}' IMAGE`)
  # answers like the real daemon would: the channel's image and a locally
  # built unified image carry the label, a plain upstream image does not.
  "image inspect")
    if [[ "$3" == "-f" && "$4" == *suite366.unified* ]]; then
      case "$5" in *suite-366-vllm*|*vllm-unified*) echo 1 ;; esac; exit 0
    fi
    case "$3" in *"${STUB_MISSING_IMAGE:-@none@}"*) exit 1 ;; *) exit 0 ;; esac ;;
  "build "*) [[ "${STUB_BUILD_FAIL:-0}" == 1 ]] && exit 1; exit 0 ;;
  "compose "*) exit 0 ;;
  # The proxy's view of nginx.conf: the host file (the mount is fresh), or an
  # older content when a test sets STUB_STALE_PROXY=1 (the bind mount kept the
  # inode the host layer replaced).
  "exec "*)
    if [[ "$2 $3 $4" == "suite366-vllm-proxy cat /etc/nginx/nginx.conf" ]]; then
      if [[ "${STUB_STALE_PROXY:-0}" == 1 ]]; then echo "upstream vllm_llm { server vllm-llm:8000; }"; else cat "$DATA_DIR/llm/nginx.conf"; fi
    fi
    exit 0 ;;
  *) exit 0 ;;
esac
STUBEOF
printf '#!/bin/bash\necho "systemctl $*" >> "$DOCKER_LOG"; exit 0\n' > "$STUB/systemctl"
printf '#!/bin/bash\nexit 0\n' > "$STUB/sysctl"
chmod +x "$STUB"/*
mkbox() { # mkbox DIR MODEL [EXTRA_ENV_LINES]
  local box="$1"; mkdir -p "$box/llm"
  bash "$REPO_ROOT/host-layer.sh" extract "$box" >/dev/null
  cat > "$box/llm/.env" <<ENV
VLLM_IMAGE=vllm/vllm-openai:v0.29.0
PROXY_IMAGE=nginx:1.31-alpine
HF_TOKEN=
VLLM_API_KEY=sk-test
MODELS_DIR=$box/models
BIND_IP=10.99.0.1
LLM_MODEL=$2
EMBED_MODEL=Qwen/Qwen3-VL-Embedding-8B
LLM_PORT=8001
EMBED_PORT=8002
PROXY_PORT=8000
LLM_GPU_MEM_UTIL=0.55
EMBED_GPU_MEM_UTIL=0.30
LLM_MAX_NUM_SEQS=2
LLM_MAX_MODEL_LEN=262144
EMBED_MAX_MODEL_LEN=8192
${3:-}
ENV
  mkdir -p "$box/models/hub"
}
conv() { # conv BOX -> output
  DOCKER_LOG="$1/docker.log" PATH="$STUB:$PATH" DATA_DIR="$1" SYSTEMD_DIR="$1/systemd" \
  VLLM_SYSCTL_FILE="$1/sysctl.conf" LLM_STATE_DIR="$1/llm-state" SWITCH_MODEL_SELFTEST=1 \
    bash "$1/switch-model.sh" converge 2>&1
}
envv() { sed -n "s/^$2=//p" "$1/llm/.env" | head -1; }

BOX="$WORK/gemma-box"; mkbox "$BOX" nvidia/Gemma-4-26B-A4B-NVFP4; mkdir -p "$BOX/systemd"
out="$(conv "$BOX")"; rc=$?
check "converge sort en 0"                          "$rc" "0"
contains "reconnaît le profil d'après le modèle"    "$out" "profile for nvidia/Gemma-4-26B-A4B-NVFP4: gemma"
# Les images remplacées ne partaient jamais : converge élague les orphelines,
# et seulement elles (-a emporterait l'image que le retour arrière renomme).
contains "converge : élague les images orphelines"  "$(cat "$BOX/docker.log")" "docker image prune -f"
absent   "…jamais -a"                               "$(cat "$BOX/docker.log")" "prune -a"
contains "converge : le dit"                        "$out" "dangling images pruned"
check ".env : LLM_PROFILE posé"                     "$(envv "$BOX" LLM_PROFILE)" "gemma"
# Une box de juillet a une base NUE dans VLLM_IMAGE : l'image moteur est celle
# que la box construit par-dessus (le stub la dit déjà construite), et VLLM_IMAGE
# n'est pas touché — c'est le canal qui le déplace, pas la convergence.
check ".env : Gemma passe sur l'image unifiée construite sur la box" "$(envv "$BOX" VLLM_LLM_IMAGE)" "suite366/vllm-unified:v0.29.0-u1"
check ".env : la base reste celle du canal"         "$(envv "$BOX" VLLM_IMAGE)" "vllm/vllm-openai:v0.29.0"
check ".env : la transcription tourne sur l'image moteur" "$(envv "$BOX" VLLM_STT_IMAGE)" "suite366/vllm-unified:v0.29.0-u1"
# Gemma est passé de 0,55 à 0,45 pour loger le moteur de transcription : la
# part d'une box restée à 0,55 est ABAISSÉE (à 0,55 la transcription redémarrait
# en boucle). Une part réglée plus bas que le profil est conservée (box LOW).
check ".env : part abaissée au profil (0.55 -> 0.45)" "$(envv "$BOX" LLM_GPU_MEM_UTIL)" "0.45"
check ".env : budget embed conservé"                "$(envv "$BOX" EMBED_GPU_MEM_UTIL)" "0.30"
check ".env : CACHE_DIR par défaut"                 "$(envv "$BOX" CACHE_DIR)" "$BOX/cache"
check ".env : pas de tête MTP pour Gemma"           "$(envv "$BOX" LLM_MTP_TOKENS)" ""
# Depuis le 25/09/2026 Gemma sert la transcription : une box de juillet la reçoit à la convergence.
check ".env : transcription pour Gemma"             "$(envv "$BOX" STT_MODEL)" "Qwen/Qwen3-ASR-1.7B"
check ".env : profils compose embed + stt"          "$(envv "$BOX" COMPOSE_PROFILES)" "embed,stt"
check ".env : STT_PORT par défaut"                  "$(envv "$BOX" STT_PORT)" "8003"
if [[ -d "$BOX/cache/vllm" && -d "$BOX/cache/flashinfer" && -d "$BOX/cache/triton" ]]; then ok "caches JIT créés"; else ko "caches JIT créés"; fi
D="$(cat "$BOX/docker.log")"
absent   "conteneur STT conservé (le profil en a un)"   "$D" "rm -sf vllm-stt"
contains "compose up -d (recrée ce qui a changé)"       "$D" "docker compose up -d"
absent   "pas de --force-recreate (rien d'inutile)"     "$D" "force-recreate"
contains "proxy rechargé"                               "$D" "docker exec suite366-vllm-proxy nginx -s reload"
contains "daemon-reload après les unités"               "$D" "systemctl daemon-reload"
# Le bind mount d'un FICHIER suit l'inode : la couche hôte pose un nouveau
# nginx.conf, le conteneur voit encore l'ancien, et un reload relit l'ancien
# (vu le 07/10/2026 sur deux box). Quand le contenu diffère, le proxy est recréé.
SP="$WORK/stale-proxy"; mkbox "$SP" nvidia/Qwen3.8-27B-NVFP4 "LLM_PROFILE=qwen27b"; mkdir -p "$SP/systemd"
out="$(STUB_STALE_PROXY=1 conv "$SP")"
contains "proxy périmé : recréé plutôt que rechargé"   "$(cat "$SP/docker.log")" "docker compose up -d --force-recreate vllm-proxy"
absent   "proxy périmé : pas de reload sur l'ancien fichier" "$(cat "$SP/docker.log")" "nginx -s reload"
contains "proxy périmé : l'opérateur est prévenu"      "$out" "recreating the proxy"
absent   "proxy à jour : pas de recréation inutile"    "$D" "force-recreate vllm-proxy"
U="$(cat "$BOX/systemd/suite366-vllm.service" 2>/dev/null)"
contains "unité vLLM réécrite avec le rafraîchissement CDI" "$U" "ExecStartPre=-/usr/bin/nvidia-ctk cdi generate"
contains "unité vLLM : WorkingDirectory de la box"          "$U" "WorkingDirectory=$BOX/llm"
if [[ -f "$BOX/systemd/suite366-llm-switch.path" ]]; then ok "unité .path du déclencheur écrite"; else ko "unité .path du déclencheur écrite"; fi
ST="$BOX/llm-state/state.json"
if python3 -m json.tool "$ST" >/dev/null 2>&1; then ok "state.json publié et valide"; else ko "state.json publié et valide"; fi
check "state : profil actif gemma" "$(python3 -c "import json;print(json.load(open('$ST'))['active'])")" "gemma"
check "state : bascule au repos"   "$(python3 -c "import json;print(json.load(open('$ST'))['switch']['status'])")" "idle"
# Idempotent : une seconde passe n'écrit rien dans .env.
env1="$(cat "$BOX/llm/.env")"; out2="$(conv "$BOX")"
check "seconde passe : .env inchangé"  "$(cat "$BOX/llm/.env")" "$env1"
contains "seconde passe : 0 clé écrite" "$out2" ".env: 0 key(s) written"
# Une part réglée PLUS BAS que le profil est une décision mémoire : conservée.
LOW="$WORK/gemma-low"; mkbox "$LOW" nvidia/Gemma-4-26B-A4B-NVFP4; mkdir -p "$LOW/systemd"
sed -i 's/^LLM_GPU_MEM_UTIL=.*/LLM_GPU_MEM_UTIL=0.40/' "$LOW/llm/.env"; conv "$LOW" >/dev/null
check ".env : une part réglée plus bas est conservée (0.40)" "$(envv "$LOW" LLM_GPU_MEM_UTIL)" "0.40"

BOX2="$WORK/qwen-box"; mkbox "$BOX2" nvidia/Qwen3.8-27B-NVFP4; mkdir -p "$BOX2/systemd"
out="$(conv "$BOX2")"
check "qwen27b : profil reconnu"            "$(envv "$BOX2" LLM_PROFILE)" "qwen27b"
check "qwen27b : image = l'unifiée construite sur la box" "$(envv "$BOX2" VLLM_LLM_IMAGE)" "suite366/vllm-unified:v0.29.0-u1"
check "qwen27b : transcription activée"     "$(envv "$BOX2" STT_MODEL)" "Qwen/Qwen3-ASR-1.7B"
check "qwen27b : profils compose embed + stt" "$(envv "$BOX2" COMPOSE_PROFILES)" "embed,stt"
absent "qwen27b : le conteneur embed n'est pas retiré" "$(cat "$BOX2/docker.log")" "rm -sf vllm-embed"

# orcasaq-batch tourne SEUL : à la convergence les deux moteurs annexes sont
# retirés, aucun profil compose n'est écrit, et state.json le dit à l'app.
# La box a basculé dessus (la bascule a écrit 0.80) ; converge ne relève jamais
# une part, il la garde.
BB="$WORK/batch-box"; mkbox "$BB" orcarouter/OrcaSAQ-2-27B "LLM_PROFILE=orcasaq-batch"; mkdir -p "$BB/systemd"
sed -i -e 's|^VLLM_IMAGE=.*|VLLM_IMAGE=ghcr.io/scriptor-group/suite-366-vllm:v0.30.0-u1|' -e 's|^LLM_GPU_MEM_UTIL=.*|LLM_GPU_MEM_UTIL=0.80|' "$BB/llm/.env"
out="$(STUB_NO_EMBED=1 conv "$BB")"; rc=$?
check "orcasaq-batch : converge sort en 0"            "$rc" "0"
check "orcasaq-batch : aucun profil compose"          "$(envv "$BB" COMPOSE_PROFILES)" ""
check "orcasaq-batch : STT_MODEL vide"                "$(envv "$BB" STT_MODEL)" ""
check "orcasaq-batch : part 0.80"                     "$(envv "$BB" LLM_GPU_MEM_UTIL)" "0.80"
check "orcasaq-batch : EMBED_MODEL conservé dans .env (le compose l'interpole)" "$(envv "$BB" EMBED_MODEL)" "Qwen/Qwen3-VL-Embedding-8B"
D="$(cat "$BB/docker.log")"
contains "orcasaq-batch : conteneur embed retiré"     "$D" "docker compose --profile embed rm -sf vllm-embed"
contains "orcasaq-batch : conteneur STT retiré"       "$D" "docker compose --profile stt rm -sf vllm-stt"
contains "orcasaq-batch : l'opérateur sait qu'il tourne seul" "$out" "alone: no embeddings"
SB="$BB/llm-state/state.json"
check "orcasaq-batch : state — embed absent"          "$(python3 -c "import json;print(json.load(open('$SB'))['embed']['model'])")" ""
check "orcasaq-batch : state — la carte du profil le dit" "$(python3 -c "import json;print([p for p in json.load(open('$SB'))['profiles'] if p['key']=='orcasaq-batch'][0]['embed'])")" "False"
check "qwen27b : state — embed servi"                 "$(python3 -c "import json;print(json.load(open('$BOX2/llm-state/state.json'))['embed']['model'])")" "Qwen/Qwen3-VL-Embedding-8B"
check "qwen27b : tête MTP à 3"              "$(envv "$BOX2" LLM_MTP_TOKENS)" "3"
# La fixture est à 2 places, l'ancien défaut de qwen27b : converge la remonte à 6.
check "qwen27b : 2 places (ancien défaut) -> 6" "$(envv "$BOX2" LLM_MAX_NUM_SEQS)" "6"
# Une autre valeur est un choix d'opérateur : conservée.
Q3="$WORK/qwen-3slots"; mkbox "$Q3" nvidia/Qwen3.8-27B-NVFP4; mkdir -p "$Q3/systemd"
sed -i 's/^LLM_MAX_NUM_SEQS=.*/LLM_MAX_NUM_SEQS=3/' "$Q3/llm/.env"; conv "$Q3" >/dev/null
check "qwen27b : 3 places réglées par l'opérateur conservées" "$(envv "$Q3" LLM_MAX_NUM_SEQS)" "3"
# Les autres profils gardent leurs 2 places.
check "gemma : 2 places conservées"         "$(envv "$BOX" LLM_MAX_NUM_SEQS)" "2"
absent "qwen27b : le conteneur STT n'est pas retiré" "$(cat "$BOX2/docker.log")" "rm -sf vllm-stt"

# --- 2b. une image à construire : les moteurs en place s'arrêtent AVANT ----------
# Compiler exllamav3 à côté d'un Flash-Next résident a mis une Spark cliente à
# genoux (swap plein, charge 74, app injoignable, 25/09/2026). Le moteur en
# place s'arrête avant le build, revient si le build échoue, et .env n'a pas bougé.
# Ici la box a la base nue et pas encore d'image unifiée : la convergence la construit.
head_ "switch-model.sh converge : build avec les moteurs arrêtés"
OB="$WORK/orca-box"; mkbox "$OB" orcarouter/OrcaSAQ-2-27B "LLM_PROFILE=orcasaq
VLLM_LLM_IMAGE=suite366/vllm-exl3:v0.29.0-r1"; mkdir -p "$OB/systemd"
out="$(STUB_MISSING_IMAGE=vllm-unified conv "$OB")"; rc=$?
check "build : converge sort en 0"                       "$rc" "0"
D="$(cat "$OB/docker.log")"
contains "build : les moteurs sont arrêtés d'abord"      "$D" "docker compose --profile stt stop vllm-llm vllm-stt"
contains "build : l'image unifiée est construite depuis llm/unified, contexte llm/" "$D" "docker build -q -f $OB/llm/unified/Dockerfile --build-arg BASE_IMAGE=vllm/vllm-openai:v0.29.0 --build-arg UNIFIED_REV=1 -t suite366/vllm-unified:v0.29.0-u1 $OB/llm"
check "build : stop AVANT build"                         "$(grep -n "stop vllm-llm\|docker build" "$OB/docker.log" | head -2 | cut -d: -f2- | cut -c1-19 | tr '\n' '|')" "docker compose --pr|docker build -q -f |"
contains "build : puis compose up -d"                    "$D" "docker compose up -d"
contains "build : l'opérateur est prévenu que les moteurs s'arrêtent" "$out" "Stopping the running engines for the build"
check "build : .env pointe sur la nouvelle image"        "$(envv "$OB" VLLM_LLM_IMAGE)" "suite366/vllm-unified:v0.29.0-u1"
check "build : une seule construction pour le LLM et la transcription" "$(grep -c 'docker build' "$OB/docker.log")" "1"
# Le build échoue : les moteurs reviennent, .env n'a pas bougé, converge sort en erreur.
FB="$WORK/orca-box-fail"; mkbox "$FB" orcarouter/OrcaSAQ-2-27B "LLM_PROFILE=orcasaq
VLLM_LLM_IMAGE=suite366/vllm-exl3:v0.29.0-r0"; mkdir -p "$FB/systemd"
out="$(STUB_MISSING_IMAGE=vllm-unified STUB_BUILD_FAIL=1 conv "$FB")"; rc=$?
check "build raté : converge sort en erreur"             "$rc" "1"
D="$(cat "$FB/docker.log")"
contains "build raté : les moteurs précédents reviennent" "$D" "docker compose up -d"
check "build raté : .env n'a pas bougé (ancienne image)" "$(envv "$FB" VLLM_LLM_IMAGE)" "suite366/vllm-exl3:v0.29.0-r0"
contains "build raté : l'UI voit l'erreur"               "$(cat "$FB/llm-state/state.json")" "could not be built"
# Sans build à faire, rien ne s'arrête : une box à jour ne coupe pas son moteur pour rien.
absent "qwen27b : aucun arrêt des moteurs sans build"    "$(cat "$BOX2/docker.log")" "stop vllm-llm"

# --- 2c. la box du canal : VLLM_IMAGE EST l'image unifiée, rien à construire ------
# Le cas normal après le roll : le canal nomme l'image publiée par CI, le label
# la fait reconnaître, et le moteur, la transcription et l'embed la partagent.
head_ "switch-model.sh converge : l'image unifiée du canal"
CB="$WORK/channel-box"; mkbox "$CB" nvidia/Qwen3.8-27B-NVFP4 "LLM_PROFILE=qwen27b"; mkdir -p "$CB/systemd"
sed -i 's|^VLLM_IMAGE=.*|VLLM_IMAGE=ghcr.io/scriptor-group/suite-366-vllm:v0.30.0-u1|' "$CB/llm/.env"
out="$(conv "$CB")"; rc=$?
check "canal : converge sort en 0"                       "$rc" "0"
check "canal : l'image moteur est celle du canal"        "$(envv "$CB" VLLM_LLM_IMAGE)" "ghcr.io/scriptor-group/suite-366-vllm:v0.30.0-u1"
check "canal : la transcription aussi"                   "$(envv "$CB" VLLM_STT_IMAGE)" "ghcr.io/scriptor-group/suite-366-vllm:v0.30.0-u1"
absent "canal : aucun build"                             "$(cat "$CB/docker.log")" "docker build"
absent "canal : aucun arrêt des moteurs"                 "$(cat "$CB/docker.log")" "stop vllm-llm"

BOX3="$WORK/custom-box"; mkbox "$BOX3" someone/Custom-Model; mkdir -p "$BOX3/systemd"
out="$(conv "$BOX3")"; rc=$?
check "modèle inconnu : sort en 0 sans casser"   "$rc" "0"
contains "modèle inconnu : le dit et n'invente rien" "$out" "no profile serves 'someone/Custom-Model'"
check "modèle inconnu : .env sans LLM_PROFILE"   "$(envv "$BOX3" LLM_PROFILE)" ""
absent "modèle inconnu : aucun compose up"       "$(cat "$BOX3/docker.log" 2>/dev/null)" "compose up"
if [[ -f "$BOX3/systemd/suite366-vllm.service" ]]; then ok "modèle inconnu : l'unité est quand même réécrite"; else ko "modèle inconnu : l'unité est quand même réécrite"; fi

# --- 3. values.yaml : les ponts, en place ---------------------------------------------
head_ "update.sh ensure_appliance_values"
vals_run() { # vals_run BOX -> rc ; output in $VOUT
  VOUT="$(bash -c '
    set -uo pipefail
    info() { printf "    %s\n" "$*"; }; warn() { printf "!!  %s\n" "$*"; }
    have() { command -v "$1" >/dev/null 2>&1; }
    DATA_DIR="$1"; APP_GID=1001; cur_app=1.11.8; want_app=""
    ONLYOFFICE_IMAGE="$(sed -n "s/^ONLYOFFICE_IMAGE=\"\(.*\)\"$/\1/p" "$2")"
    for f in detect_stt_model ensure_appliance_values; do eval "$(sed -n "/^$f() {/,/^}/p" "$2")"; done
    ensure_appliance_values ${3:-}
  ' _ "$1" "$REPO_ROOT/update.sh" "${2:-}" 2>&1)"
}
JULY="$WORK/july"; mkdir -p "$JULY/llm"
cat > "$JULY/values.yaml" <<'Y'
image:
  tag: "1.8.22"
secrets:
  VLLM_API_KEY: "sk-x"
  LICENSE_KEY: "eyJa.eyJb.c"
config:
  NODE_ENV: "production"
  VLLM_BASE_URL: "http://10.99.0.1:8000/v1"
  VLLM_MODEL_HIGH: "nvidia/Gemma-4-26B-A4B-NVFP4"
  VLLM_MODEL_EMBEDDING: "Qwen/Qwen3-VL-Embedding-8B"
  VLLM_MAX_CONTEXT_WINDOW: "200000"

sandbox:
  enabled: true
  namespace: sandbox
  createNamespace: false
  api:
    image: ghcr.io/scriptor-group/suite-366-sandbox-api:1.8.22
    pullPolicy: IfNotPresent
  runnerImage: ghcr.io/scriptor-group/suite-366-sandbox-runner:1.8.22

ingress:
  enabled: true
Y
cp "$BOX/llm/.env" "$JULY/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$JULY/llm/profiles.sh"
# --check d'abord : dit qu'il y a à faire, n'écrit RIEN — c'est ce que `check` publie comme mise à jour.
j0="$(cat "$JULY/values.yaml")"; vals_run "$JULY" --check; rc=$?
check "juillet --check : annonce un changement (rc 0)" "$rc" "0"
check "juillet --check : n'écrit rien"                 "$(cat "$JULY/values.yaml")" "$j0"
if [[ -d "$JULY/llm-state" ]]; then ko "juillet --check : ne crée pas les répertoires"; else ok "juillet --check : ne crée pas les répertoires"; fi
vals_run "$JULY"; rc=$?
check "juillet : signale un changement (rc 0)" "$rc" "0"
V="$(cat "$JULY/values.yaml")"
for b in APPLIANCE_UPDATE_DIR SUPPORT_ACCESS_DIR APPLIANCE_BACKUP_DIR APPLIANCE_LLM_DIR APPLIANCE_REMOTE_DIR; do
  contains "juillet : env $b" "$V" "name: $b"
done
for m in appliance-update support-access appliance-backup appliance-llm appliance-remote; do
  contains "juillet : montage + volume $m" "$V" "- name: $m"
done
contains "juillet : hostPath sous DATA_DIR"           "$V" "path: $JULY/llm-state"
contains "juillet : VLLM_MODEL_TRANSCRIPTION = celle du profil (Gemma en a une depuis le 25/09)" "$V" 'VLLM_MODEL_TRANSCRIPTION: "Qwen/Qwen3-ASR-1.7B"'
# Insérée dans le bloc config, juste après l'embedding, pas en fin de fichier.
check "juillet : la clé suit VLLM_MODEL_EMBEDDING" "$(grep -A1 'VLLM_MODEL_EMBEDDING' "$JULY/values.yaml" | tail -1 | sed 's/ *$//')" '  VLLM_MODEL_TRANSCRIPTION: "Qwen/Qwen3-ASR-1.7B"'
# L'appel vocal PersonIA : allumé, juste après la transcription, une seule fois.
check "juillet : PERSONIA_VOICE_CALL_ENABLED suit VLLM_MODEL_TRANSCRIPTION" "$(grep -A1 'VLLM_MODEL_TRANSCRIPTION' "$JULY/values.yaml" | tail -1 | sed 's/ *$//')" '  PERSONIA_VOICE_CALL_ENABLED: "true"'
check "juillet : PERSONIA_VOICE_CALL_ENABLED une seule fois" "$(grep -c 'PERSONIA_VOICE_CALL_ENABLED' "$JULY/values.yaml")" "1"
# La licence d'instance et la clé vLLM sont sous secrets: et n'y bougent pas ;
# APPLIANCE_ADMIN_EMAIL et APPLIANCE_CLAIM_LAN_ONLY ne sont JAMAIS ajoutés à une
# box qui a déjà sa première organisation (ils ne gatent que l'amorçage d'une
# box vierge).
contains "juillet : LICENSE_KEY conservé sous secrets"       "$V" 'LICENSE_KEY: "eyJa.eyJb.c"'
contains "juillet : VLLM_API_KEY conservé sous secrets"      "$V" 'VLLM_API_KEY: "sk-x"'
absent   "juillet : APPLIANCE_ADMIN_EMAIL non ajouté (la première organisation existe)" "$V" "APPLIANCE_ADMIN_EMAIL"
absent   "juillet : APPLIANCE_CLAIM_LAN_ONLY non ajouté (même raison : box déjà réclamée)" "$V" "APPLIANCE_CLAIM_LAN_ONLY"
contains "juillet : workbench borné par organisation (gabarit)" "$V" '      maxPerOrg: "8"'
for d in updates support backup remote llm-state; do [[ -d "$JULY/$d" ]] || ko "répertoire de pont $d créé"; done; ok "répertoires de pont créés"
# Le workbench : le bloc entier, épinglé sur la version d'app installée, sous sandbox.
contains "juillet : bloc workbench ajouté"           "$V" "  workbench:"
contains "juillet : workbench activé"                "$V" "    enabled: true"
contains "juillet : runner épinglé sur l'app"        "$V" "suite-366-workbench-runner:1.11.8"
contains "juillet : quota du gabarit"                "$V" 'requestsStorage: "300Gi"'
# Les deux délais d'inactivité, CITÉS : Helm 3.21.1 rend 1800000 en "1.8e+06" et parseInt en fait 1 ms.
contains "juillet : sandbox.limits.idleTimeoutMs cité"      "$V" '    idleTimeoutMs: "1800000"'
contains "juillet : workbench.limits.idleStopMs cité"       "$V" '      idleStopMs: "7200000"'
check    "juillet : un seul bloc limits sous sandbox"       "$(grep -c '^  limits:' "$JULY/values.yaml")" "1"
check "juillet : le bloc suit runnerImage, sous sandbox" "$(grep -A1 'suite-366-sandbox-runner' "$JULY/values.yaml" | tail -1)" "  workbench:"
absent "juillet : l'ingress qui suit n'a pas bougé de place" "$(sed -n '/^ingress:/,$p' "$JULY/values.yaml")" "workbench"
if python3 -c "import yaml" 2>/dev/null; then
  if python3 -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1])); assert len(d['extraEnv'])==5 and len(d['extraVolumes'])==5 and len(d['extraVolumeMounts'])==5; assert d['sandbox']['workbench']['enabled'] is True and d['sandbox']['workbench']['resourceQuota']['pods']=='10' and d['sandbox']['enabled'] is True; assert d['sandbox']['limits']['idleTimeoutMs']=='1800000' and d['sandbox']['workbench']['limits']['idleStopMs']=='7200000' and d['sandbox']['workbench']['limits']['maxPerOrg']=='8'; assert d['secrets']['LICENSE_KEY']=='eyJa.eyJb.c'" "$JULY/values.yaml" 2>/dev/null; then ok "juillet : YAML valide, 5 ponts par liste, workbench sous sandbox, délais en chaînes, licence intacte"; else ko "juillet : YAML valide, 5 ponts par liste, workbench sous sandbox, délais en chaînes, licence intacte"; fi
else
  ok "juillet : (PyYAML absent — validation structurelle sautée)"
fi
v1="$(cat "$JULY/values.yaml")"; vals_run "$JULY"; rc=$?
check "juillet : seconde passe sans changement (rc 1)" "$rc" "1"
check "juillet : seconde passe, fichier identique"     "$(cat "$JULY/values.yaml")" "$v1"

SEP="$WORK/sep"; mkdir -p "$SEP/llm"; cp "$BOX2/llm/.env" "$SEP/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$SEP/llm/profiles.sh"
cat > "$SEP/values.yaml" <<'Y'
config:
  VLLM_MODEL_EMBEDDING: "Qwen/Qwen3-VL-Embedding-8B"
extraEnv:
  - name: APPLIANCE_UPDATE_DIR
    value: /appliance-update
extraVolumeMounts:
  - name: appliance-update
    mountPath: /appliance-update
extraVolumes:
  - name: appliance-update
    hostPath:
      path: /opt/suite366/updates
      type: DirectoryOrCreate
Y
touch "$SEP/values-appliance-update.yaml"
vals_run "$SEP"
V="$(cat "$SEP/values.yaml")"
check "pont update déjà là : non dupliqué" "$(grep -c 'name: APPLIANCE_UPDATE_DIR' "$SEP/values.yaml")" "1"
contains "les quatre autres ajoutés"        "$V" "name: APPLIANCE_LLM_DIR"
contains "qwen27b : VLLM_MODEL_TRANSCRIPTION suit le profil" "$V" 'VLLM_MODEL_TRANSCRIPTION: "Qwen/Qwen3-ASR-1.7B"'
if [[ ! -f "$SEP/values-appliance-update.yaml" ]]; then ok "overlay legacy supprimé (replié dans values.yaml)"; else ko "overlay legacy supprimé"; fi
contains "…et dit qu'il l'a fait" "$VOUT" "overlay removed"

# Un admin qui a ÉTEINT le workbench le garde éteint : présent = pas touché.
OFF="$WORK/off"; mkdir -p "$OFF/llm"; cp "$BOX/llm/.env" "$OFF/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$OFF/llm/profiles.sh"
cat > "$OFF/values.yaml" <<'Y'
config:
  VLLM_MODEL_EMBEDDING: "e"
sandbox:
  enabled: true
  runnerImage: ghcr.io/scriptor-group/suite-366-sandbox-runner:1.11.7
  workbench:
    enabled: false
    runnerImage: ghcr.io/scriptor-group/suite-366-workbench-runner:1.11.7
Y
vals_run "$OFF"
check "workbench éteint par l'admin : un seul bloc"  "$(grep -c '^  workbench:' "$OFF/values.yaml")" "1"
contains "workbench éteint par l'admin : reste éteint" "$(cat "$OFF/values.yaml")" "    enabled: false"
absent   "workbench éteint par l'admin : pas de quota injecté" "$(cat "$OFF/values.yaml")" "resourceQuota"

# Le navigateur des agents : bloc ajouté entier en fin de fichier quand il manque,
# adresse de l'API = node-ip de la config k3s ; présent = jamais touché.
contains "juillet : bloc browser ajouté"          "$(cat "$JULY/values.yaml")" "browser:"
check    "juillet : browser puis rclone en dernier, clés de premier niveau" "$(grep -E '^[a-zA-Z]' "$JULY/values.yaml" | tail -2 | tr '\n' ' ')" "browser: rclone: "
absent   "juillet : sans config k3s, pas d'adresse d'API (lue par le chart)" "$(sed -n '/^browser:/,$p' "$JULY/values.yaml")" "apiserverCidrs"
# rclone (stockages distants) : bloc ajouté entier en fin de fichier, volumes sous DATA_DIR,
# dossier créé lisible par le pod ; présent = jamais touché.
if python3 -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1]))['rclone']; assert d=={'enabled':True,'localVolumes':{'hostPath':sys.argv[2]+'/remote-storage','readOnly':True}}, d" "$JULY/values.yaml" "$JULY" 2>/dev/null; then ok "juillet : bloc rclone, volumes sous DATA_DIR en lecture seule"; else ko "juillet : bloc rclone, volumes sous DATA_DIR en lecture seule" "$(sed -n '/^rclone:/,$p' "$JULY/values.yaml" | tr '\n' '|')"; fi
[[ -d "$JULY/remote-storage" ]] && ok "juillet : dossier des volumes rclone créé" || ko "juillet : dossier des volumes rclone créé"
ROFF="$WORK/rclone-off"; mkdir -p "$ROFF/llm"; cp "$BOX/llm/.env" "$ROFF/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$ROFF/llm/profiles.sh"
{ sed '/^# Remote storages/,$d' "$JULY/values.yaml"; printf 'rclone:\n  enabled: false\n'; } > "$ROFF/values.yaml"
vals_run "$ROFF"
check    "rclone éteint par l'admin : un seul bloc"   "$(grep -c '^rclone:' "$ROFF/values.yaml")" "1"
check    "rclone éteint par l'admin : reste éteint, rien d'injecté" "$(sed -n '/^rclone:/,$p' "$ROFF/values.yaml" | tr '\n' '|')" "rclone:|  enabled: false|"
VOFF="$WORK/voice-off"; mkdir -p "$VOFF/llm"; cp "$BOX/llm/.env" "$VOFF/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$VOFF/llm/profiles.sh"
sed 's/^  PERSONIA_VOICE_CALL_ENABLED: "true"$/  PERSONIA_VOICE_CALL_ENABLED: "false"/' "$JULY/values.yaml" > "$VOFF/values.yaml"
check    "appel vocal coupé par l'admin : la fixture est à false" "$(grep -c '^  PERSONIA_VOICE_CALL_ENABLED: "false"$' "$VOFF/values.yaml")" "1"
v0="$(cat "$VOFF/values.yaml")"; vals_run "$VOFF" --check; rc=$?
check    "appel vocal coupé par l'admin --check : rien à faire (rc 1)" "$rc" "1"
vals_run "$VOFF"
check    "appel vocal coupé par l'admin : reste coupé, fichier intact" "$(cat "$VOFF/values.yaml")" "$v0"
BRW="$WORK/browser"; mkdir -p "$BRW/llm"; cp "$BOX/llm/.env" "$BRW/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$BRW/llm/profiles.sh"
printf 'node-ip: 10.99.0.1\nflannel-iface: suite0\ntls-san:\n  - 10.99.0.1\n' > "$BRW/k3s-config.yaml"
cat > "$BRW/values.yaml" <<'Y'
image:
  tag: "1.33.1"
config:
  VLLM_MODEL_EMBEDDING: "e"
  VLLM_MODEL_TRANSCRIPTION: ""
sandbox:
  enabled: true
  limits:
    idleTimeoutMs: "1800000"
  workbench:
    enabled: true
    limits:
      idleStopMs: "7200000"
Y
K3S_CONFIG="$BRW/k3s-config.yaml" vals_run "$BRW"
if python3 -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1]))['browser']; assert d['enabled'] is True and d['singleNode'] is True and d['live']['enabled'] is True and d['hostUsers'] is False; assert d['maxSessions']==4 and d['maxPerOrg']==4 and d['maxPerUser']==2; assert d['networkPolicy']['apiserverCidrs']==['10.99.0.1/32']" "$BRW/values.yaml" 2>/dev/null; then ok "browser : YAML valide, live sur un nœud, hostUsers false, API = node-ip/32"; else ko "browser : YAML valide, live sur un nœud, hostUsers false, API = node-ip/32" "$(sed -n '/^browser:/,$p' "$BRW/values.yaml" | tr '\n' '|')"; fi
before="$(sha256sum < "$BRW/values.yaml")"
K3S_CONFIG="$BRW/k3s-config.yaml" vals_run "$BRW"
check "browser : une fois ajouté, plus rien à converger" "$(sha256sum < "$BRW/values.yaml")" "$before"
BOFF="$WORK/browser-off"; mkdir -p "$BOFF/llm"; cp "$BOX/llm/.env" "$BOFF/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$BOFF/llm/profiles.sh"
{ cat "$BRW/values.yaml" | sed '/^browser:/,$d' | sed '/^# Agents/,$d'; printf 'browser:\n  enabled: false\n'; } > "$BOFF/values.yaml"
K3S_CONFIG="$BRW/k3s-config.yaml" vals_run "$BOFF"
check    "browser éteint par l'admin : un seul bloc"  "$(grep -c '^browser:' "$BOFF/values.yaml")" "1"
contains "browser éteint par l'admin : reste éteint"  "$(sed -n '/^browser:/,$p' "$BOFF/values.yaml")" "  enabled: false"
absent   "browser éteint par l'admin : rien d'injecté" "$(sed -n '/^browser:/,$p' "$BOFF/values.yaml")" "singleNode"
# browser.egress : le sous-bloc qui rend un intranet OUVRABLE (neverCidrs réduit au cluster
# et au nœud), sans rien ouvrir. Ajouté à un bloc browser allumé qui ne l'a pas, jamais par-dessus.
if python3 -c "import yaml,sys; e=yaml.safe_load(open(sys.argv[1]))['browser']['egress']; assert e=={'neverCidrs':'10.42.0.0/16,10.43.0.0/16,10.99.0.1/32','allowHosts':'','intranetCidrs':[],'denyCidrs':''}, e" "$BRW/values.yaml" 2>/dev/null; then ok "egress : bloc créé avec le navigateur, cluster et nœud jamais ouvrables, rien d'ouvert"; else ko "egress : bloc créé avec le navigateur, cluster et nœud jamais ouvrables, rien d'ouvert" "$(sed -n '/^  egress:/,$p' "$BRW/values.yaml" | tr '\n' '|')"; fi
absent   "egress : navigateur éteint par l'admin, rien d'injecté" "$(cat "$BOFF/values.yaml")" "egress:"
# Une box du 20/11 : bloc browser du modèle d'alors, sans egress.
BEG="$WORK/browser-egress"; mkdir -p "$BEG/llm"; cp "$BOX/llm/.env" "$BEG/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$BEG/llm/profiles.sh"
sed '/^  # Egress proxy/,$d' "$BRW/values.yaml" > "$BEG/values.yaml"
absent   "egress (box du 20/11) : point de départ sans le bloc" "$(cat "$BEG/values.yaml")" "egress:"
K3S_CONFIG="$BRW/k3s-config.yaml" vals_run "$BEG"
if python3 -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1]))['browser']; assert d['egress']['neverCidrs']=='10.42.0.0/16,10.43.0.0/16,10.99.0.1/32' and d['egress']['intranetCidrs']==[] and d['networkPolicy']['apiserverCidrs']==['10.99.0.1/32'] and d['maxPerUser']==2" "$BEG/values.yaml" 2>/dev/null; then ok "egress (box du 20/11) : sous-bloc ajouté, le reste du bloc intact"; else ko "egress (box du 20/11) : sous-bloc ajouté, le reste du bloc intact" "$(sed -n '/^browser:/,$p' "$BEG/values.yaml" | tr '\n' '|')"; fi
before="$(sha256sum < "$BEG/values.yaml")"
K3S_CONFIG="$BRW/k3s-config.yaml" vals_run "$BEG"
check    "egress : une fois ajouté, plus rien à converger" "$(sha256sum < "$BEG/values.yaml")" "$before"
# Des entrées posées depuis l'app ne sont jamais réécrites par la convergence.
sed -i 's|^    allowHosts: ""|    allowHosts: "intranet.test=192.168.50.0/24"|; s|^    intranetCidrs: \[\]|    intranetCidrs: ["192.168.50.0/24"]|' "$BEG/values.yaml"
before="$(sha256sum < "$BEG/values.yaml")"
K3S_CONFIG="$BRW/k3s-config.yaml" vals_run "$BEG"
check    "egress : les sites ouverts depuis l'app survivent à la convergence" "$(sha256sum < "$BEG/values.yaml")" "$before"
# Plages k3s non standard : lues dans la config, pas supposées.
BCC="$WORK/browser-egress-cidr"; mkdir -p "$BCC/llm"; cp "$BOX/llm/.env" "$BCC/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$BCC/llm/profiles.sh"
sed '/^  # Egress proxy/,$d' "$BRW/values.yaml" > "$BCC/values.yaml"
printf 'node-ip: 10.99.0.1\ncluster-cidr: 10.52.0.0/16\nservice-cidr: 10.53.0.0/16\n' > "$BCC/k3s-config.yaml"
K3S_CONFIG="$BCC/k3s-config.yaml" vals_run "$BCC"
contains "egress : plages de pods et de Services lues dans la config k3s" "$(cat "$BCC/values.yaml")" 'neverCidrs: "10.52.0.0/16,10.53.0.0/16,10.99.0.1/32"'
# Sans adresse de nœud, pas de bloc : l'egress refuserait de démarrer sur un neverCidrs qui ne la couvre pas.
BNN="$WORK/browser-egress-nonode"; mkdir -p "$BNN/llm"; cp "$BOX/llm/.env" "$BNN/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$BNN/llm/profiles.sh"
sed '/^  # Egress proxy/,$d' "$BRW/values.yaml" > "$BNN/values.yaml"
K3S_CONFIG="$WORK/absent.yaml" vals_run "$BNN"
absent   "egress : sans node-ip connu, rien d'ajouté (défaut du chart : tout fermé)" "$(cat "$BNN/values.yaml")" "egress:"

# Un admin qui a déjà réglé les délais garde ses valeurs, même non citées.
TUNED="$WORK/tuned"; mkdir -p "$TUNED/llm"; cp "$BOX/llm/.env" "$TUNED/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$TUNED/llm/profiles.sh"
cat > "$TUNED/values.yaml" <<'Y'
config:
  VLLM_MODEL_EMBEDDING: "e"
  VLLM_MODEL_TRANSCRIPTION: ""
sandbox:
  enabled: true
  limits:
    idleTimeoutMs: 900000
  workbench:
    enabled: true
    limits:
      idleStopMs: 3600000
Y
vals_run "$TUNED"
check "délais réglés : idleTimeoutMs conservé" "$(grep -c 'idleTimeoutMs: 900000' "$TUNED/values.yaml")" "1"
check "délais réglés : idleStopMs conservé"    "$(grep -c 'idleStopMs: 3600000' "$TUNED/values.yaml")" "1"
check "délais réglés : pas de doublon"          "$(grep -c 'idleStopMs' "$TUNED/values.yaml")" "1"

# L'image OnlyOffice : l'amont (tout tag) ou un ancien tag à nous passe sur
# ONLYOFFICE_IMAGE (l'amont réinstalle son plugin IA à chaque démarrage) ; une
# image posée par un opérateur ne bouge pas. Une seule image, trois sources.
OOI="$(sed -n 's/^ONLYOFFICE_IMAGE="\(.*\)"$/\1/p' "$REPO_ROOT/update.sh")"
oo_base="$(sed -n 's/^ARG BASE_IMAGE=//p' "$REPO_ROOT/onlyoffice/Dockerfile")"; oo_rev="$(sed -n 's/^ARG SUITE366_REV=//p' "$REPO_ROOT/onlyoffice/Dockerfile")"
check "ONLYOFFICE_IMAGE = le tag que publie onlyoffice/Dockerfile" "$OOI" "ghcr.io/scriptor-group/suite-366-onlyoffice:${oo_base##*:}-s${oo_rev}"
check "values.yaml épingle ONLYOFFICE_IMAGE" "$(sed -n 's/^  image: \([^ ]*suite-366-onlyoffice[^ ]*\).*/\1/p' "$REPO_ROOT/values.yaml")" "$OOI"
oo_img() { sed -n '/^onlyoffice:/,/^$/p' "$1/values.yaml" | grep '^  image:'; }
oo_box() { # oo_box DIR IMAGE_LINE
  mkdir -p "$1/llm"; cp "$BOX/llm/.env" "$1/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$1/llm/profiles.sh"
  printf 'config:\n  VLLM_MODEL_EMBEDDING: "e"\n  VLLM_MODEL_TRANSCRIPTION: ""\n\nonlyoffice:\n  enabled: true\n%s\n  persistence:\n    enabled: true\n  ingress:\n    host: office.example\n\nlivekit:\n  image: livekit/livekit-server:v1.13.2\n' "$2" > "$1/values.yaml"
}
OO="$WORK/oo-upstream"; oo_box "$OO" "  image: onlyoffice/documentserver:9.4.0   # pinned (chart default is :latest)"
o0="$(cat "$OO/values.yaml")"; vals_run "$OO" --check; rc=$?
check "OnlyOffice amont --check : annonce un changement (rc 0)" "$rc" "0"
check "OnlyOffice amont --check : n'écrit rien"                 "$(cat "$OO/values.yaml")" "$o0"
vals_run "$OO"; rc=$?
check "OnlyOffice amont : signale un changement (rc 0)" "$rc" "0"
check "OnlyOffice amont : passe sur ONLYOFFICE_IMAGE, commentaire gardé" "$(oo_img "$OO")" "  image: $OOI   # pinned (chart default is :latest)"
check "OnlyOffice amont : livekit intact" "$(grep -c 'image: livekit/livekit-server:v1.13.2' "$OO/values.yaml")" "1"
o1="$(cat "$OO/values.yaml")"; vals_run "$OO"; rc=$?
check "OnlyOffice : seconde passe sans changement (rc 1)" "$rc" "1"
check "OnlyOffice : seconde passe, fichier identique"     "$(cat "$OO/values.yaml")" "$o1"
OO="$WORK/oo-old"; oo_box "$OO" '  image: "docker.io/onlyoffice/documentserver:9.2.1"'
vals_run "$OO"; check "OnlyOffice 9.2.1 cité (docker.io) : passe sur ONLYOFFICE_IMAGE" "$(oo_img "$OO")" "  image: $OOI"
OO="$WORK/oo-ours"; oo_box "$OO" "  image: ghcr.io/scriptor-group/suite-366-onlyoffice:9.3.0-s1"
vals_run "$OO"; check "ancien tag à nous : passe sur ONLYOFFICE_IMAGE" "$(oo_img "$OO")" "  image: $OOI"
OO="$WORK/oo-custom"; oo_box "$OO" "  image: registry.example/acme/documentserver-ee:9.4.0"
vals_run "$OO"; check "image d'opérateur : intacte" "$(oo_img "$OO")" "  image: registry.example/acme/documentserver-ee:9.4.0"
vals_run "$OO"; check "image d'opérateur : seconde passe sans changement (rc 1)" "$?" "1"

CUR="$WORK/current"; mkdir -p "$CUR/llm"; cp "$BOX2/llm/.env" "$CUR/llm/.env"; cp "$REPO_ROOT/llm/profiles.sh" "$CUR/llm/profiles.sh"
sed "s#@DATA_DIR@#$CUR#g" "$REPO_ROOT/tools/testdata/values-plain.rendered.yaml" > "$CUR/values.yaml"
c0="$(cat "$CUR/values.yaml")"; vals_run "$CUR"; rc=$?
check "un values.yaml courant : rien à faire (rc 1)" "$rc" "1"
vals_run "$CUR" --check; check "un values.yaml courant --check : rien à annoncer (rc 1)" "$?" "1"
check "un values.yaml courant : intact"              "$(cat "$CUR/values.yaml")" "$c0"

# --- 4. la décision « mise à jour disponible » -------------------------------------------
head_ "update.sh compute_diffs (couche hôte)"
diffs() { # diffs HOST_APPLICABLE CUR_HOST WANT_HOST
  bash -c '
    set -uo pipefail
    info() { :; }; warn() { :; }
    UPDATE_SOURCE=online; channel=stable
    cur_chart=0.10.0; want_chart=0.10.0; cur_app=1.11.7; want_app=1.11.7; cur_vllm=img; want_vllm=img
    host_applicable="$1"; cur_host="$2"; want_host="$3"
    for f in ver_gt compute_diffs up_to_date; do eval "$(sed -n "/^$f() {/,/^}/p" "$4")"; done
    compute_diffs >/dev/null 2>&1
    if up_to_date; then u=up-to-date; else u=update; fi
    printf "%s %s %s\n" "$host_diff" "$u" "${summary_line:-<none>}"
  ' _ "$1" "$2" "$3" "$REPO_ROOT/update.sh" 2>&1
}
out="$(diffs 1 "" abc123def456)";  check "box sans stamp : la couche hôte est une mise à jour" "${out%% *}" "1"
contains "…et le résumé le dit"     "$out" "host layer (model switch, transcription) -> abc123def456"
out="$(diffs 1 abc123def456 abc123def456)"; check "stamp = canal : rien" "${out%% *}" "0"
contains "…et la box est à jour"    "$out" "up-to-date"
out="$(diffs 1 old000000000 abc123def456)"; check "stamp différent : mise à jour" "${out%% *}" "1"
out="$(diffs 0 "" abc123def456)";  check "box SKIP_VLLM : jamais concernée" "${out%% *}" "0"
out="$(diffs 1 "" "")";            check "canal sans host_layer_sha256 : rien à proposer" "${out%% *}" "0"
# La dérive de values.yaml est une mise à jour à part entière : bouton Appliquer dans l'UI.
vdiff() { # vdiff RC — the stubbed `ensure_appliance_values --check` returns RC: 0 = would change, 1 = nothing
  bash -c '
    set -uo pipefail
    info() { :; }; warn() { :; }
    UPDATE_SOURCE=online; channel=stable
    cur_chart=0.10.0; want_chart=0.10.0; cur_app=1.11.8; want_app=1.11.8; cur_vllm=img; want_vllm=img
    host_applicable=1; cur_host=a; want_host=a
    ensure_appliance_values() { [[ "$1" == "--check" ]] && return '"$1"'; return 1; }
    for f in ver_gt compute_diffs up_to_date; do eval "$(sed -n "/^$f() {/,/^}/p" "$2")"; done
    compute_diffs >/dev/null 2>&1
    if up_to_date; then u=up-to-date; else u=update; fi
    printf "%s %s %s
" "$values_diff" "$u" "${summary_line:-<none>}"
  ' _ "$1" "$REPO_ROOT/update.sh" 2>&1
}
out="$(vdiff 1)"; check "values.yaml à jour : pas une mise à jour"  "${out%% *}" "0"
contains "…et la box est à jour" "$out" "up-to-date"
out="$(vdiff 0)"; check "values.yaml en retard : mise à jour"      "${out%% *}" "1"
contains "…nommée pour l'admin" "$out" "configuration (values.yaml: bridges, workbench, agents' browser, OnlyOffice image)"

# --- 5. sandbox-api suit la ConfigMap convergée ------------------------------------------
head_ "update.sh restart_sandbox_api"
U="$(cat "$REPO_ROOT/update.sh")"
contains "la fonction existe"                         "$U" "restart_sandbox_api() {"
check    "appelée après CHAQUE roll de values.yaml"   "$(grep -c '^\s*if \[\[ "\$values_changed" == 1 \]\]; then restart_sandbox_api; fi\|^\s*restart_sandbox_api$' "$REPO_ROOT/update.sh")" "2"
# Le namespace vient du bloc sandbox de values.yaml, pas d'un autre `namespace:`.
NSBOX="$WORK/ns"; mkdir -p "$NSBOX"; printf 'other:\n  namespace: wrong\nsandbox:\n  enabled: true\n  namespace: sbx\n' > "$NSBOX/values.yaml"
ns="$(DATA_DIR="$NSBOX" bash -c 'eval "$(sed -n "/^restart_sandbox_api() {/,/^}/p" "$1")"; awk "/^sandbox:/{f=1;next} f&&/^[a-z]/{f=0} f&&/^  namespace:/{print \$2; exit}" "$DATA_DIR/values.yaml"' _ "$REPO_ROOT/update.sh")"
check    "lit le namespace sous sandbox: (pas le premier venu)" "$ns" "sbx"

# --- 6. l'updater se rafraîchit EN PREMIER — sur apply seulement ----------------------
# Depuis le 13/10/2026 `check` (le timer quotidien) ne remplace plus update.sh :
# c'est la confirmation de l'admin (apply) qui vaut consentement, et c'est
# l'updater rafraîchi qui exécute ensuite cet apply.
head_ "update.sh self_update_first"
absent   "check : PAS de rafraîchissement (le timer ne remplace pas du code root)" "$(awk '/^  check\)/,/;;/' "$REPO_ROOT/update.sh")" "self_update_first"
contains "apply : rafraîchissement avant survey"  "$(awk '/^  apply\)/,/;;/' "$REPO_ROOT/update.sh" | tr -s ' \n' ' ')" "fetch_manifest_online || true load_offline_source self_update_first survey"
RX="$WORK/reexec"; mkdir -p "$RX"; printf '#!/bin/bash\necho OLD\n' > "$RX/update.sh"; chmod +x "$RX/update.sh"
out="$(bash -c '
  set -uo pipefail
  info() { :; }
  DATA_DIR="$1"; SELF_UPDATE=1; online_reachable=1; ORIG_ARGS=(check --flag)
  self_update() { printf "#!/bin/bash\necho NEW-UPDATER args=[\$*] reexec=\${SUITE366_UPDATER_REEXEC:-0}\n" > "$DATA_DIR/update.sh"; chmod +x "$DATA_DIR/update.sh"; }
  eval "$(sed -n "/^self_update_first() {/,/^}/p" "$2")"
  self_update_first
  echo "NOT-REEXECED"
' _ "$RX" "$REPO_ROOT/update.sh" 2>&1)"
contains "un updater plus récent est relancé avec les mêmes arguments" "$out" "NEW-UPDATER args=[check --flag] reexec=1"
absent   "…et l'ancien ne continue pas"                               "$out" "NOT-REEXECED"
out="$(bash -c '
  set -uo pipefail
  info() { :; }
  DATA_DIR="$1"; SELF_UPDATE=1; online_reachable=1; ORIG_ARGS=(check)
  self_update() { :; }
  eval "$(sed -n "/^self_update_first() {/,/^}/p" "$2")"
  self_update_first; echo "CONTINUES"
' _ "$RX" "$REPO_ROOT/update.sh" 2>&1)"
contains "updater déjà à jour : on continue sans relance" "$out" "CONTINUES"
out="$(SUITE366_UPDATER_REEXEC=1 bash -c '
  set -uo pipefail
  info() { :; }
  DATA_DIR="$1"; SELF_UPDATE=1; online_reachable=1; ORIG_ARGS=(check)
  self_update() { printf "#!/bin/bash\necho LOOP\n" > "$DATA_DIR/update.sh"; }
  eval "$(sed -n "/^self_update_first() {/,/^}/p" "$2")"
  self_update_first; echo "GUARDED"
' _ "$RX" "$REPO_ROOT/update.sh" 2>&1)"
contains "le marqueur d'environnement coupe toute boucle" "$out" "GUARDED"
absent   "…pas de seconde relance"                        "$out" "LOOP"

printf '\n%d ok, %d KO\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
