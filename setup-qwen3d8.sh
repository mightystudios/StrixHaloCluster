#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

NODE_ROLE="${NODE_ROLE:-}"
TARGET_USER="${TARGET_USER:-${SUDO_USER:-$(logname 2>/dev/null || true)}}"
TARGET_PASSWORD_FILE="${TARGET_PASSWORD_FILE:-}"

RUN_FOUNDATION="${RUN_FOUNDATION:-1}"
INSTALL_ROCM="${INSTALL_ROCM:-1}"
CONFIGURE_MEMORY="${CONFIGURE_MEMORY:-1}"
BUILD_LLAMA_CPP="${BUILD_LLAMA_CPP:-1}"
DOWNLOAD_MODEL="${DOWNLOAD_MODEL:-1}"
INSTALL_WEBUI="${INSTALL_WEBUI:-1}"

ROCM_VERSION="${ROCM_VERSION:-10.0.0}"
ROCM_APT_VERSION="${ROCM_APT_VERSION:-10.0}"
ROCM_GFX="${ROCM_GFX:-gfx1151}"
ROCM_REPO_URL="${ROCM_REPO_URL:-}"
ROCM_GPG_URL="${ROCM_GPG_URL:-https://stable.repo.amd.com/rocm/gpg/packages.gpg}"
ROCM_PKG="${ROCM_PKG:-}"
ROCM_DEV_PKG="${ROCM_DEV_PKG:-}"

GTT_GIB="${GTT_GIB:-120}"

LLAMA_CPP_REPO="${LLAMA_CPP_REPO:-https://github.com/ggml-org/llama.cpp}"
# Per-node serving with MTP requires a llama.cpp build with --spec-type
# draft-mtp. The default follows mainline main; pin LLAMA_CPP_TAG and
# LLAMA_CPP_COMMIT together for a reproducible deployment.
LLAMA_CPP_TAG="${LLAMA_CPP_TAG:-main}"
LLAMA_CPP_COMMIT="${LLAMA_CPP_COMMIT:-main}"
LLAMA_SRC="${LLAMA_SRC:-/opt/llama.cpp-qwen3d8}"
LLAMA_BUILD="${LLAMA_BUILD:-$LLAMA_SRC/build}"

LLAMA_USER="${LLAMA_USER:-llama}"
LLAMA_HOME="${LLAMA_HOME:-/var/lib/llama}"
MODEL_ROOT="${MODEL_ROOT:-/srv/models/Qwen3.8-Flash-Next}"
# The controller owns the model artifacts; the peer mounts this path read-only over USB4 NFS.
# Signal is a minimally invasive fine-tune of Qwen3.8-Flash-Next tuned for
# agentic coding: MTP draft acceptance rises from 69% to 90%, and answers
# drop hesitation tokens. Tiers are single-file Agention Precision GGUFs with
# the n-gram table resident on disk under mmap.
QUANT="${QUANT:-Q5}"
MODEL_QUANT=""
MODEL_DIR=""
MODEL_FILE=""
MODEL_SHA256=""
MODEL_REPO="${MODEL_REPO:-agentionai/Signal-3.8-Flash-Next-GGUF}"
MODEL_REVISION="${MODEL_REVISION:-main}"
MODEL_EXPECTED_BYTES=""
MODEL_RESIDENT_ESTIMATE_GIB=""
MODEL_ARTIFACT_GIB=""
MODEL_ALIAS=""
MMPROJ_FILE=""
MMPROJ_EXPECTED_BYTES=904004128
MMPROJ_SHA256="f456cd796fdbdef0cadb22710b54e0071b6cdf22c07963365baa898267aec517"
MMPROJ_MEMORY_ESTIMATE_GIB=1
MTP_REPO="${MTP_REPO:-agentionai/Qwen3.8-Flash-Next-MTP-Q8_0-GGUF}"
MTP_FILE=""
MTP_EXPECTED_BYTES=4135893408
MTP_SHA256="554f3d1230cc1a8e2d63e3322f113218f3e052156d98328e9f21fb97db48af7f"
MTP_MEMORY_ESTIMATE_GIB=4
MTP_DRAFT_N_MAX="${MTP_DRAFT_N_MAX:-4}"
HF_TOOLS_VENV="${HF_TOOLS_VENV:-/opt/qwen3d8-hf-tools}"
MODEL_SIZE_SOURCE="${MODEL_SIZE_SOURCE:-https://huggingface.co/$MODEL_REPO/tree/main}"
CONFIG_ROOT="/etc/qwen3d8"

LLAMA_PORT="${LLAMA_PORT:-8081}"
ROUTER_PEER_IP=""
WEBUI_HOST_PORT="${WEBUI_HOST_PORT:-3000}"
NGINX_PORT="${NGINX_PORT:-80}"

PARALLEL_SLOTS="${PARALLEL_SLOTS:-1}"
CONTEXT_K="${CONTEXT_K:-}"
LEGACY_CONTEXT_PER_SLOT="${CONTEXT_PER_SLOT:-}"
CONTEXT_PER_SLOT=""
NATIVE_CONTEXT_K=256
NATIVE_CONTEXT_PER_SLOT=$((NATIVE_CONTEXT_K * 1024))
MAX_CONTEXT_K=512
CONTEXT_SCALING="native"
YARN_ROPE_SCALE=""
YARN_MODEL_CONTEXT_OVERRIDE=""
YARN_SERVER_ARGS=""
KV_CACHE_TYPE="${KV_CACHE_TYPE:-q8_0}"
SIGNAL_TEMPERATURE="${SIGNAL_TEMPERATURE:-0.6}"
SIGNAL_TOP_P="${SIGNAL_TOP_P:-0.95}"
SIGNAL_TOP_K="${SIGNAL_TOP_K:-20}"
SIGNAL_MIN_P="${SIGNAL_MIN_P:-0.05}"
ACTIVATION_BUFFER_ESTIMATE_GIB="${ACTIVATION_BUFFER_ESTIMATE_GIB:-6}"
MIN_COMFYUI_HEADROOM_GIB="${MIN_COMFYUI_HEADROOM_GIB:-30}"
KV_MEMORY_ESTIMATE_GIB=""
NODE_MEMORY_ESTIMATE_GIB=""
NODE_HEADROOM_GIB=""

OPENWEBUI_IMAGE="${OPENWEBUI_IMAGE:-ghcr.io/open-webui/open-webui:main}"
OPENWEBUI_CONTAINER="${OPENWEBUI_CONTAINER:-open-webui}"
OPENWEBUI_DATA="${OPENWEBUI_DATA:-/var/lib/open-webui}"
OPENWEBUI_SECRET_FILE="${OPENWEBUI_SECRET_FILE:-/etc/qwen3d8/openwebui-secret}"

LAN_NETS="${LAN_NETS:-10.0.0.0/8 172.16.0.0/12 192.168.0.0/16}"

BOLD=$'\e[1m'
RED=$'\e[31m'
GRN=$'\e[32m'
YLW=$'\e[33m'
BLU=$'\e[34m'
RST=$'\e[0m'

log()  { echo "${BLU}${BOLD}==>${RST} ${BOLD}$*${RST}"; }
ok()   { echo "${GRN}  ok:${RST} $*"; }
warn() { echo "${YLW}  warn:${RST} $*"; }
die()  { echo "${RED}${BOLD}ERROR:${RST} $*" >&2; exit 1; }

trap 'die "failed at line $LINENO. See the output above."' ERR

ACTIONS=()
note_action() { ACTIONS+=("$*"); }
REBOOT_REQUIRED=0

ensure_boot_unit() {
  local unit="$1"
  local state

  systemctl enable "$unit" >/dev/null 2>&1 || true
  state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
  case "$state" in
    enabled|enabled-runtime|static|indirect|generated|alias)
      ok "$unit is boot-persistent ($state)"
      ;;
    *)
      die "$unit is not boot-persistent (state: ${state:-unknown})"
      ;;
  esac
}

# =============================================================================
# 1. CONFIGURATION AND VALIDATION
# =============================================================================
usage() {
  cat <<USAGE
Usage:
  sudo bash $SCRIPT_NAME --role <server|peer> [options]

Topology: each node serves Signal-3.8-Flash-Next with one
$KV_CACHE_TYPE KV, $PARALLEL_SLOTS-slot llama-server and an MTP draft head.
The controller downloads and stores the model artifacts once; the peer reads
the controller's model directory over read-only NFS on USB4. Both nodes load
the model into their own GTT window. The controller also runs Nginx and
Open WebUI and routes the shared /v1 endpoint across both nodes.

Recommended order:
  1. Run --role server on the controller.
  2. Run --role peer on the second node.
  3. Reboot both nodes if requested.

The same script is used on both nodes so ROCm and llama.cpp remain identical.

Options:
  --role <server|peer>       Router/API node or second inference node
  --quant <Q4|Q5>            Signal tier: Q4 = AP-Q4_K_XL, Q5 = AP-Q5_K_M
                             (default: Q5)
  --parallel <slots>         Local inference slots per node (default: $PARALLEL_SLOTS)
  --context <K>              Context per slot in Ki-tokens; 256 = 262,144
                             tokens (default: 512). Contexts above the native
                             256 Ki use 2x YaRN automatically.
  --user <name>              Desktop account passed to setup-environment.sh
  --password-file <path>     Password file passed to setup-environment.sh
  --model-root <path>        Shared model path (controller exports; peer mounts read-only)
  --peer-host <ip>           Router target for the peer llama-server
                             (default: the peer USB4 address)
  --gtt-gib <gib>            TTM/GTT mapping limit (default: $GTT_GIB)
  --kv-cache <type>          llama.cpp K/V cache type (default: $KV_CACHE_TYPE;
                             Signal requires q8_0 or f16 for long traces)
  --draft-n-max <n>          MTP draft tokens per step (default: $MTP_DRAFT_N_MAX)
  --llama-tag <ref>          llama.cpp release tag to build (default: $LLAMA_CPP_TAG)
  --llama-commit <sha|ref>   llama.cpp commit to check out (default: $LLAMA_CPP_COMMIT)
  --skip-foundation          Do not run setup-environment.sh
  --skip-rocm                Do not install ROCm
  --skip-memory              Do not configure TTM/GTT
  --skip-build               Do not build llama.cpp
  --skip-model               Skip downloading and validating model artifacts;
                             the peer still mounts the controller's model store
  --no-webui                 Do not install Docker, Open WebUI, or Nginx
  -h, --help                 Show this help

Planning values:
  Q4 = 95 GiB download / about 67 GiB resident (Signal AP figures).
  Q5 = 104 GiB download / about 77 GiB resident (Signal AP figures).
  Each node budgets one 512 Ki slot with $KV_CACHE_TYPE KV, the MTP draft
  head, the vision projector, and activation buffers, then reserves at least
  $MIN_COMFYUI_HEADROOM_GIB GiB of ComfyUI headroom.
USAGE
}

need_arg() {
  [ -n "${2:-}" ] || die "$1 requires a value"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --role)
      need_arg "$1" "${2:-}"
      NODE_ROLE="$2"
      shift
      ;;
    --quant)
      need_arg "$1" "${2:-}"
      QUANT="$2"
      shift
      ;;
    --parallel)
      need_arg "$1" "${2:-}"
      PARALLEL_SLOTS="$2"
      shift
      ;;
    --peer-host)
      need_arg "$1" "${2:-}"
      ROUTER_PEER_IP="$2"
      shift
      ;;
    --draft-n-max)
      need_arg "$1" "${2:-}"
      MTP_DRAFT_N_MAX="$2"
      shift
      ;;
    --llama-tag)
      need_arg "$1" "${2:-}"
      LLAMA_CPP_TAG="$2"
      shift
      ;;
    --llama-commit)
      need_arg "$1" "${2:-}"
      LLAMA_CPP_COMMIT="$2"
      shift
      ;;
    --context|--context-k)
      need_arg "$1" "${2:-}"
      CONTEXT_K="$2"
      shift
      ;;
    --user)
      need_arg "$1" "${2:-}"
      TARGET_USER="$2"
      shift
      ;;
    --password-file)
      need_arg "$1" "${2:-}"
      TARGET_PASSWORD_FILE="$2"
      shift
      ;;
    --model-root)
      need_arg "$1" "${2:-}"
      MODEL_ROOT="$2"
      shift
      ;;
    --rpc-cache|--enable-rpc-cache|--balance|--tensor-split)
      die "$1 was removed with the per-node Signal topology; rerun without it"
      ;;
    --gtt-gib)
      need_arg "$1" "${2:-}"
      GTT_GIB="$2"
      shift
      ;;
    --kv-cache)
      need_arg "$1" "${2:-}"
      KV_CACHE_TYPE="$2"
      shift
      ;;
    --skip-foundation)
      RUN_FOUNDATION=0
      ;;
    --skip-rocm)
      INSTALL_ROCM=0
      ;;
    --skip-memory)
      CONFIGURE_MEMORY=0
      ;;
    --skip-build)
      BUILD_LLAMA_CPP=0
      ;;
    --skip-model)
      DOWNLOAD_MODEL=0
      ;;
    --no-webui)
      INSTALL_WEBUI=0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1"
      ;;
  esac
  shift
done

[ "$EUID" -eq 0 ] || die "run this installer with sudo"
command -v apt-get >/dev/null 2>&1 || die "this installer requires Ubuntu or another apt-based system"
command -v systemctl >/dev/null 2>&1 || die "this installer requires systemd"

case "$NODE_ROLE" in
  server|controller|head|a) NODE_ROLE=server ;;
  peer|worker|b) NODE_ROLE=peer ;;
  *) die "--role must be server or peer" ;;
esac

# =============================================================================
# 2. MODEL AND MEMORY PLAN
# =============================================================================
resolve_quant() {
  # Signal ships single-file Agention Precision tiers. Exact byte totals and
  # sha256 sums come from the repository tree; resident figures are Signal's
  # published VRAM estimates with the n-gram table served from disk.
  case "${QUANT^^}" in
    Q4|AP-Q4_K_XL)
      QUANT=Q4
      MODEL_QUANT=AP-Q4_K_XL
      MODEL_EXPECTED_BYTES=101142769984
      MODEL_SHA256="427a7a10dd5a98d77c71be62a89d14e7408fc61a84c6efe889393852282cd3c6"
      MODEL_RESIDENT_ESTIMATE_GIB=67
      ;;
    Q5|AP-Q5_K_M)
      QUANT=Q5
      MODEL_QUANT=AP-Q5_K_M
      MODEL_EXPECTED_BYTES=111209099392
      MODEL_SHA256="8aa1262598ed6e85aa8c748b7912e8c30cd7a172fc04777864a6bd6163565667"
      MODEL_RESIDENT_ESTIMATE_GIB=77
      ;;
    *)
      die "--quant must be Q4 or Q5 (Signal Agention Precision tiers)"
      ;;
  esac
  MODEL_DIR="$MODEL_ROOT/$MODEL_QUANT"
  MODEL_FILE="$MODEL_DIR/Signal-3.8-Flash-Next-$MODEL_QUANT.gguf"
  MMPROJ_FILE="$MODEL_ROOT/mmproj-F16.gguf"
  MTP_FILE="$MODEL_ROOT/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf"
  MODEL_ALIAS="qwen3.8-flash-next-${QUANT,,}"
  MODEL_ARTIFACT_GIB="$(
    awk -v bytes="$MODEL_EXPECTED_BYTES" \
      'BEGIN { printf "%.3f", bytes / 1073741824 }'
  )"
}

estimate_kv_memory() {
  local bytes_per_element
  case "$KV_CACHE_TYPE" in
    f16|bf16) bytes_per_element=2 ;;
    q8_0|q5_0|q5_1|q4_0|q4_1|iq4_nl)
      # Conservative allowance for block scales and alignment overhead.
      bytes_per_element=1.125
      ;;
    *) bytes_per_element=2 ;;
  esac

  # 12 QSA layers, 2 KV heads, head_dim 256, K+V. Quantized layouts include
  # scale/block overhead, so q4/q5 are conservatively budgeted like q8 here.
  KV_MEMORY_ESTIMATE_GIB="$(
    awk \
      -v slots="$PARALLEL_SLOTS" \
      -v context="$CONTEXT_PER_SLOT" \
      -v bytes="$bytes_per_element" \
      'BEGIN {
        gib = slots * context * 12 * 2 * 256 * 2 * bytes / 1073741824;
        print int(gib) + (gib > int(gib) ? 1 : 0);
      }'
  )"
}

compute_memory_plan() {
  # Both nodes load the complete model into their own GTT window. The plan
  # is identical on both nodes: resident weights + KV + MTP head + projector + activations,
  # leaving the remainder of the GTT window for ComfyUI.
  estimate_kv_memory
  NODE_MEMORY_ESTIMATE_GIB="$(
    awk \
      -v resident="$MODEL_RESIDENT_ESTIMATE_GIB" \
      -v kv="$KV_MEMORY_ESTIMATE_GIB" \
      -v mtp="$MTP_MEMORY_ESTIMATE_GIB" \
      -v projector="$MMPROJ_MEMORY_ESTIMATE_GIB" \
      -v buffer="$ACTIVATION_BUFFER_ESTIMATE_GIB" \
      'BEGIN { printf "%.1f", resident + kv + mtp + projector + buffer }'
  )"
  NODE_HEADROOM_GIB="$(
    awk -v limit="$GTT_GIB" -v used="$NODE_MEMORY_ESTIMATE_GIB" \
      'BEGIN { printf "%.1f", limit - used }'
  )"

  if awk -v value="$NODE_HEADROOM_GIB" 'BEGIN { exit !(value < 0) }'; then
    die "$MODEL_QUANT with a ${CONTEXT_K} Ki slot estimates ${NODE_MEMORY_ESTIMATE_GIB} GiB per node, above the ${GTT_GIB} GiB GTT limit; lower --context, use --quant Q4, or raise --gtt-gib"
  fi
  if awk -v value="$NODE_HEADROOM_GIB" -v minimum="$MIN_COMFYUI_HEADROOM_GIB" \
      'BEGIN { exit !(value < minimum) }'; then
    warn "ComfyUI headroom is ${NODE_HEADROOM_GIB} GiB, below the requested ${MIN_COMFYUI_HEADROOM_GIB} GiB"
    note_action "ComfyUI shares $NODE_HEADROOM_GIB GiB with Signal on each node; validate your heaviest workflow before production."
  fi
}

resolve_quant

[ -n "$TARGET_USER" ] || die "could not determine the desktop account; pass --user"
[[ "$GTT_GIB" =~ ^[0-9]+$ ]] || die "--gtt-gib must be a whole number"
[[ "$ACTIVATION_BUFFER_ESTIMATE_GIB" =~ ^[0-9]+$ ]] \
  || die "ACTIVATION_BUFFER_ESTIMATE_GIB must be a whole number"
[[ "$MIN_COMFYUI_HEADROOM_GIB" =~ ^[0-9]+$ ]] \
  || die "MIN_COMFYUI_HEADROOM_GIB must be a whole number"
[[ "$LLAMA_PORT" =~ ^[0-9]+$ ]] || die "LLAMA_PORT must be numeric"
[[ "$MTP_DRAFT_N_MAX" =~ ^[0-9]+$ ]] \
  && [ "$MTP_DRAFT_N_MAX" -ge 1 ] \
  && [ "$MTP_DRAFT_N_MAX" -le 8 ] \
  || die "--draft-n-max must be between 1 and 8"
[[ "$SIGNAL_TEMPERATURE" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || die "SIGNAL_TEMPERATURE must be numeric"
[[ "$SIGNAL_TOP_P" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || die "SIGNAL_TOP_P must be numeric"
[[ "$SIGNAL_TOP_K" =~ ^[0-9]+$ ]] || die "SIGNAL_TOP_K must be a whole number"
[[ "$SIGNAL_MIN_P" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || die "SIGNAL_MIN_P must be numeric"
[[ "$PARALLEL_SLOTS" =~ ^[0-9]+$ ]] \
  && [ "$PARALLEL_SLOTS" -ge 1 ] \
  && [ "$PARALLEL_SLOTS" -le 32 ] \
  || die "--parallel must be between 1 and 32"
if [ -z "$CONTEXT_K" ]; then
  if [ -n "$LEGACY_CONTEXT_PER_SLOT" ]; then
    [[ "$LEGACY_CONTEXT_PER_SLOT" =~ ^[0-9]+$ ]] \
      || die "CONTEXT_PER_SLOT must be numeric"
    [ $((LEGACY_CONTEXT_PER_SLOT % 1024)) -eq 0 ] \
      || die "CONTEXT_PER_SLOT must be a whole multiple of 1024 tokens"
    CONTEXT_K=$((LEGACY_CONTEXT_PER_SLOT / 1024))
  else
    CONTEXT_K=512
  fi
fi
[[ "$CONTEXT_K" =~ ^[0-9]+$ ]] || die "--context must be a whole Ki-token value"
[ "$CONTEXT_K" -ge 1 ] && [ "$CONTEXT_K" -le "$MAX_CONTEXT_K" ] \
  || die "--context must be between 1 and $MAX_CONTEXT_K Ki-tokens"
CONTEXT_PER_SLOT=$((CONTEXT_K * 1024))
if [ "$CONTEXT_K" -gt "$NATIVE_CONTEXT_K" ]; then
  CONTEXT_SCALING="yarn"
  YARN_ROPE_SCALE="$(
    awk -v context="$CONTEXT_PER_SLOT" -v native="$NATIVE_CONTEXT_PER_SLOT" \
      'BEGIN { printf "%.9g", context / native }'
  )"
  YARN_MODEL_CONTEXT_OVERRIDE="qwen4exp.context_length=int:$CONTEXT_PER_SLOT"
  YARN_SERVER_ARGS="--override-kv $YARN_MODEL_CONTEXT_OVERRIDE --rope-scaling yarn --rope-scale $YARN_ROPE_SCALE --yarn-orig-ctx $NATIVE_CONTEXT_PER_SLOT"
  note_action "YaRN extends the native ${NATIVE_CONTEXT_K} Ki context; validate long-context quality before production use."
fi
case "$KV_CACHE_TYPE" in
  f16|q8_0) ;;
  q4_0|q4_1|iq4_nl|q5_0|q5_1)
    warn "Signal guidance keeps the KV cache at q8_0 or f16; 4-bit value caches" \
      && warn "can make long reasoning traces degenerate. Proceeding with $KV_CACHE_TYPE."
    ;;
  *) die "unsupported KV cache type: $KV_CACHE_TYPE" ;;
esac

compute_memory_plan

for path in \
    "$MODEL_ROOT" \
    "$LLAMA_SRC" \
    "$LLAMA_BUILD" \
    "$LLAMA_HOME" \
    "$HF_TOOLS_VENV" \
    "$OPENWEBUI_DATA" \
    "$CONFIG_ROOT"; do
  [[ "$path" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "unsafe path: $path"
  case "$path" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var)
      die "refusing broad system path: $path"
      ;;
  esac
done
[ "$LLAMA_SRC" != "$LLAMA_BUILD" ] || die "LLAMA_SRC and LLAMA_BUILD must differ"

if [ "$RUN_FOUNDATION" = "1" ]; then
  [ -f "$SCRIPT_DIR/setup-environment.sh" ] \
    || die "setup-environment.sh must be beside $SCRIPT_NAME"

  foundation_args=(--role "$NODE_ROLE" --user "$TARGET_USER" --headless-boot)
  if [ -n "$TARGET_PASSWORD_FILE" ]; then
    foundation_args+=(--password-file "$TARGET_PASSWORD_FILE")
  fi

  log "Installing the shared cluster foundation"
  bash "$SCRIPT_DIR/setup-environment.sh" "${foundation_args[@]}"
fi

[ -r /etc/default/usb4-cluster ] \
  || die "/etc/default/usb4-cluster is missing; run setup-environment.sh first"
# shellcheck disable=SC1091
. /etc/default/usb4-cluster

[ "${CLUSTER_ROLE:-}" = "$NODE_ROLE" ] \
  || die "USB4 role '${CLUSTER_ROLE:-unset}' does not match requested role '$NODE_ROLE'"
[ -n "${CLUSTER_LOCAL_IP:-}" ] && [ -n "${CLUSTER_PEER_IP:-}" ] \
  || die "USB4 addresses are missing from /etc/default/usb4-cluster"
[ -n "${CLUSTER_SERVER_IP:-}" ] \
|| die "controller USB4 address is missing from /etc/default/usb4-cluster"
ROUTER_PEER_IP="${ROUTER_PEER_IP:-$CLUSTER_PEER_IP}"
[[ "$ROUTER_PEER_IP" =~ ^([0-9]{1,3}[.]){3}[0-9]{1,3}$|[A-Za-z0-9._-]+$ ]] \
  || die "invalid --peer-host: $ROUTER_PEER_IP"

log "Selected Signal serving configuration"
echo "  model:                    Signal-3.8-Flash-Next $MODEL_QUANT"
echo "  parallel slots:           $PARALLEL_SLOTS per node"
echo "  context per slot:         ${CONTEXT_K} Ki ($CONTEXT_PER_SLOT tokens)"
if [ "$CONTEXT_SCALING" = "yarn" ]; then
  echo "  context scaling:          YaRN ${YARN_ROPE_SCALE}x from ${NATIVE_CONTEXT_PER_SLOT} tokens"
  echo "  context override:         $YARN_MODEL_CONTEXT_OVERRIDE"
else
  echo "  context scaling:          native"
fi
echo "  exact artifact:           $MODEL_ARTIFACT_GIB GiB"
echo "  resident estimate:        $MODEL_RESIDENT_ESTIMATE_GIB GiB (n-gram table on disk)"
echo "  KV cache:                 $KV_CACHE_TYPE ($KV_MEMORY_ESTIMATE_GIB GiB estimate)"
echo "  MTP draft head:           Q8_0, n max $MTP_DRAFT_N_MAX ($MTP_MEMORY_ESTIMATE_GIB GiB)"
echo "  vision projector:         $MMPROJ_MEMORY_ESTIMATE_GIB GiB weight estimate"
echo "  sampling defaults:        temp $SIGNAL_TEMPERATURE top-p $SIGNAL_TOP_P top-k $SIGNAL_TOP_K min-p $SIGNAL_MIN_P"
echo "  estimated node use:       $NODE_MEMORY_ESTIMATE_GIB GiB"
echo "  estimated ComfyUI space:  $NODE_HEADROOM_GIB GiB of the $GTT_GIB GiB GTT window"
echo "  router peer target:       $ROUTER_PEER_IP:$LLAMA_PORT"
echo "  artifact source:          $MODEL_SIZE_SOURCE"

# =============================================================================
# 3. FOUNDATION AND BUILD PREREQUISITES
# =============================================================================
export DEBIAN_FRONTEND=noninteractive
log "Installing build and service prerequisites"
apt-get update -y
apt-get install -y \
  build-essential ca-certificates cmake curl git gnupg jq libcurl4-openssl-dev \
  libssl-dev netcat-openbsd ninja-build openssl python3 python3-pip \
  python3-venv rsync sudo ufw unzip

ensure_llama_user() {
  if ! getent group "$LLAMA_USER" >/dev/null 2>&1; then
    groupadd --system "$LLAMA_USER"
  fi
  if ! id "$LLAMA_USER" >/dev/null 2>&1; then
    useradd \
      --system \
      --gid "$LLAMA_USER" \
      --home-dir "$LLAMA_HOME" \
      --create-home \
      --shell /usr/sbin/nologin \
      "$LLAMA_USER"
  fi
  usermod -aG render,video "$LLAMA_USER"
  install -d -m 0755 -o "$LLAMA_USER" -g "$LLAMA_USER" "$LLAMA_HOME"
  ok "service account '$LLAMA_USER' is ready"
}

ensure_llama_user

# =============================================================================
# 4. ROCm AND GPU MEMORY CONFIGURATION
# =============================================================================
install_rocm() {
  [ "$INSTALL_ROCM" = "1" ] || return 0

  log "Installing ROCm $ROCM_VERSION for $ROCM_GFX"

  local ubuntu_version
  local repo_ready=0
  local key_dir
  local package_regex
  local dev_package_regex

  ubuntu_version="$(. /etc/os-release; echo "${VERSION_ID:-26.04}")"
  if [ -z "$ROCM_REPO_URL" ]; then
    ROCM_REPO_URL="https://stable.repo.amd.com/rocm/core/packages/ubuntu$(tr -d '.' <<<"$ubuntu_version")/"
  fi

  curl -fsSL --max-time 30 -o /dev/null "${ROCM_REPO_URL}dists/stable/Release" \
    || die "AMD does not publish the requested ROCm repository at $ROCM_REPO_URL"
  repo_ready=1

  install -d -m 0755 /etc/apt/keyrings
  key_dir="$(mktemp -d)"
  if curl -fsSL --max-time 60 "$ROCM_GPG_URL" \
      | gpg --batch --dearmor -o "$key_dir/amdrocm.gpg" \
      && gpg --batch --show-keys "$key_dir/amdrocm.gpg" >/dev/null 2>&1; then
    install -m 0644 "$key_dir/amdrocm.gpg" /etc/apt/keyrings/amdrocm.gpg
  else
    rm -rf "$key_dir"
    die "could not install the ROCm signing key"
  fi
  rm -rf "$key_dir"

  if [ "$repo_ready" = "1" ]; then
    cat > /etc/apt/sources.list.d/amdrocm-stable.sources <<ROCMSOURCE
# Managed by $SCRIPT_NAME
X-Repo-Id: amdrocm-stable
Types: deb
URIs: $ROCM_REPO_URL
Suites: stable
Components: main
Architectures: amd64
Signed-By: /etc/apt/keyrings/amdrocm.gpg
Enabled: yes
ROCMSOURCE
  fi

  for legacy_repo in /etc/apt/sources.list.d/rocm.list /etc/apt/sources.list.d/amdgpu.list; do
    if [ -f "$legacy_repo" ]; then
      mv "$legacy_repo" "$legacy_repo.disabled-by-$SCRIPT_NAME"
    fi
  done

  apt-get update -y

  if [ -z "$ROCM_PKG" ]; then
    package_regex="${ROCM_APT_VERSION//./\\.}"
    ROCM_PKG="$(apt-cache pkgnames amdrocm 2>/dev/null \
      | grep -E "^amdrocm${package_regex}-${ROCM_GFX}$" \
      | sort -V \
      | tail -n1 || true)"
  fi
  [ -n "$ROCM_PKG" ] \
    || die "no exact ROCm $ROCM_APT_VERSION package for $ROCM_GFX is available"

  if [ -z "$ROCM_DEV_PKG" ]; then
    dev_package_regex="${ROCM_APT_VERSION//./\\.}"
    ROCM_DEV_PKG="$(apt-cache pkgnames amdrocm-core-dev 2>/dev/null \
      | grep -E "^amdrocm-core-dev${dev_package_regex}-${ROCM_GFX}$" \
      | sort -V \
      | tail -n1 || true)"
  fi
  [ -n "$ROCM_DEV_PKG" ] \
    || die "no ROCm $ROCM_APT_VERSION development package for $ROCM_GFX is available; HIP CMake support is required"

  apt-get install -y "$ROCM_PKG" "$ROCM_DEV_PKG"
  ok "installed $ROCM_PKG and HIP development package $ROCM_DEV_PKG"

  cat > /etc/profile.d/rocm.sh <<'PROFILE'
if [ -d /opt/rocm/bin ]; then
  case ":$PATH:" in
    *":/opt/rocm/bin:"*) ;;
    *) PATH="$PATH:/opt/rocm/bin"; export PATH ;;
  esac
fi
PROFILE
  chmod 0644 /etc/profile.d/rocm.sh

  : > /etc/ld.so.conf.d/rocm.conf
  for library_dir in /opt/rocm/lib /opt/rocm/lib64; do
    [ -d "$library_dir" ] && echo "$library_dir" >> /etc/ld.so.conf.d/rocm.conf
  done
  ldconfig
  export PATH="$PATH:/opt/rocm/bin"

  local rocminfo_bin=""
  command -v rocminfo >/dev/null 2>&1 && rocminfo_bin="$(command -v rocminfo)"
  [ -n "$rocminfo_bin" ] || [ ! -x /opt/rocm/bin/rocminfo ] || rocminfo_bin=/opt/rocm/bin/rocminfo
  if [ -n "$rocminfo_bin" ] && "$rocminfo_bin" 2>/dev/null | grep "$ROCM_GFX" >/dev/null; then
    ok "ROCm detects $ROCM_GFX"
  else
    warn "ROCm does not report $ROCM_GFX yet; recheck after reboot"
    REBOOT_REQUIRED=1
  fi
}

configure_ttm() {
  [ "$CONFIGURE_MEMORY" = "1" ] || return 0

  log "Configuring $GTT_GIB GiB of GPU-addressable TTM/GTT memory"

  local mem_kib
  local mem_gib
  local target_pages
  local current_pages
  local ttm_venv=/opt/amd-debug-tools
  local configured=0

  mem_kib="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
  mem_gib=$((mem_kib / 1024 / 1024))
  [ "$GTT_GIB" -lt "$mem_gib" ] \
    || die "GTT_GIB=$GTT_GIB leaves no memory for Linux (detected about $mem_gib GiB)"

  target_pages=$((GTT_GIB * 262144))
  current_pages="$(cat /sys/module/ttm/parameters/pages_limit 2>/dev/null || echo 0)"

  if python3 -m venv "$ttm_venv" \
      && "$ttm_venv/bin/pip" install --quiet --upgrade pip \
      && "$ttm_venv/bin/pip" install --quiet amd-debug-tools \
      && [ -x "$ttm_venv/bin/amd-ttm" ]; then
    printf 'n\n' | "$ttm_venv/bin/amd-ttm" --set "$GTT_GIB" >/dev/null 2>&1 || true
    if grep -q "pages_limit" /etc/modprobe.d/ttm.conf 2>/dev/null; then
      configured=1
      ln -sfn "$ttm_venv/bin/amd-ttm" /usr/local/bin/amd-ttm
      ok "TTM configured with AMD's amd-ttm helper"
    fi
  fi

  if [ "$configured" != "1" ]; then
    cat > /etc/modprobe.d/ttm.conf <<TTM
# Managed by $SCRIPT_NAME
options ttm pages_limit=$target_pages
TTM
    ok "TTM configured directly in /etc/modprobe.d/ttm.conf"
  fi

  update-initramfs -u >/dev/null 2>&1 || warn "update-initramfs returned non-zero"

  if [ "$current_pages" != "$target_pages" ]; then
    REBOOT_REQUIRED=1
    note_action "Reboot this node to activate the $GTT_GIB GiB TTM/GTT limit."
  else
    ok "the live TTM/GTT limit is already $GTT_GIB GiB"
  fi

  note_action "BIOS: use the smallest UMA/dedicated VRAM setting and keep IOMMU enabled."
  note_action "BIOS: enable Above 4G Decoding."
}

install_rocm
configure_ttm

# =============================================================================
# 5. LLAMA.CPP BUILD
# =============================================================================
# Vendored source patches applied to the llama.cpp checkout; see
# patches/README.md for what each one does and why. Patches target a specific
# historical commit, so a floating LLAMA_CPP_COMMIT (the default: main) may
# not accept them. Each patch is checked individually: it is applied when it
# applies cleanly, otherwise it is skipped with a loud warning. RPC-serving
# patches are always skipped because this topology no longer runs
# ggml-rpc-server. build_llama_cpp resets the checkout before calling this.
apply_llama_patches() {
  local patch_dir="$SCRIPT_DIR/patches"
  [ -d "$patch_dir" ] || return 0

  local patch
  for patch in "$patch_dir"/*.patch; do
    [ -e "$patch" ] || continue
    case "$(basename "$patch")" in
      *rpc-cache*)
        ok "skipped $(basename "$patch") (RPC serving is not used)"
        continue
        ;;
    esac
    if git -C "$LLAMA_SRC" apply --check "$patch" >/dev/null 2>&1; then
      git -C "$LLAMA_SRC" apply "$patch" \
        || die "$(basename "$patch") passed --check but failed to apply"
      ok "applied $(basename "$patch")"
    elif [ "$LLAMA_CPP_COMMIT" = "main" ] \
        || ! [[ "$LLAMA_CPP_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
      warn "$(basename "$patch") does not apply to $LLAMA_CPP_COMMIT; skipped"
      note_action "Verify the upstream issue behind $(basename "$patch") before trusting a build without it."
    else
      die "$(basename "$patch") does not apply to pinned llama.cpp commit $LLAMA_CPP_COMMIT; refresh the patch"
    fi
  done
}

require_llama_options() {
  # Signal's recipe needs draft-MTP, and the 512 Ki slot needs YaRN plumbing.
  # Fail early with the exact missing option instead of at service start.
  local llama_help
  llama_help="$(/usr/local/bin/llama-server --help 2>&1)" \
    || die "could not run llama-server --help"

  local option
  local missing=0
  for option in \
      --ctx-size --override-kv --rope-scaling --rope-scale --yarn-orig-ctx \
      --spec-type --model-draft --spec-draft-n-max \
      --no-spec-draft-backend-sampling \
      --temp --top-p --top-k --min-p --kv-unified-per-slot; do
    grep -F -- "$option" <<<"$llama_help" >/dev/null \
      || { warn "installed llama-server lacks option: $option"; missing=1; }
  done
  [ "$missing" -eq 0 ] \
    || die "this llama.cpp build cannot run the Signal MTP recipe; set --llama-tag/--llama-commit to a newer mainline build with --spec-type draft-mtp support"
  grep -F -- "draft-mtp" <<<"$llama_help" >/dev/null \
    || die "this llama.cpp build does not list draft-mtp spec types"
  ok "llama-server supports the Signal draft-MTP and YaRN options"
}

build_llama_cpp() {
  [ "$BUILD_LLAMA_CPP" = "1" ] || return 0

  log "Building llama.cpp $LLAMA_CPP_TAG ($LLAMA_CPP_COMMIT) for $ROCM_GFX with HIP"

  if [ -d "$LLAMA_SRC/.git" ]; then
    git -C "$LLAMA_SRC" fetch --tags --prune origin
    git -C "$LLAMA_SRC" fetch origin "$LLAMA_CPP_COMMIT" 2>/dev/null \
      || git -C "$LLAMA_SRC" remote update --prune || true
  elif [ -e "$LLAMA_SRC" ]; then
    die "$LLAMA_SRC exists but is not a llama.cpp checkout"
  else
    git clone "$LLAMA_CPP_REPO" "$LLAMA_SRC"
  fi

  local checkout_ref="$LLAMA_CPP_COMMIT"
  if [ "$checkout_ref" = "main" ] \
      && ! git -C "$LLAMA_SRC" rev-parse --verify "$checkout_ref^{commit}" >/dev/null 2>&1; then
    checkout_ref="$(git -C "$LLAMA_SRC" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    [ -n "$checkout_ref" ] \
      || die "llama.cpp has no 'main' ref and its remote default branch could not be resolved"
    ok "resolved default llama.cpp ref to $checkout_ref"
  fi

  git -C "$LLAMA_SRC" switch --discard-changes --detach "$checkout_ref"
  local actual_commit
  actual_commit="$(git -C "$LLAMA_SRC" rev-parse HEAD)"
  if [[ "$LLAMA_CPP_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    [ "$actual_commit" = "$LLAMA_CPP_COMMIT" ] \
      || die "llama.cpp checkout is $actual_commit instead of $LLAMA_CPP_COMMIT"
  fi

  # Discard any changes from a previous run's patches before reapplying, so
  # patch content can change across script versions without leaving the
  # checkout in a stale, partially-patched state.
  git -C "$LLAMA_SRC" reset --hard "$actual_commit"
  apply_llama_patches

  unset GGML_CUDA_ENABLE_UNIFIED_MEMORY
  local hipconfig_bin
  hipconfig_bin="$(command -v hipconfig 2>/dev/null || true)"
  [ -n "$hipconfig_bin" ] || [ ! -x /opt/rocm/bin/hipconfig ] || hipconfig_bin=/opt/rocm/bin/hipconfig
  [ -n "$hipconfig_bin" ] || die "hipconfig is unavailable after ROCm installation"

  local rocm_root
  local hip_path
  local hip_clang_path
  local hip_compiler
  local hip_lang_config=""
  local search_root
  local candidate
  local cmake_prefix_path
  local required_dev_pkg

  required_dev_pkg="${ROCM_DEV_PKG:-amdrocm-core-dev${ROCM_APT_VERSION}-${ROCM_GFX}}"
  rocm_root="$("$hipconfig_bin" -R 2>/dev/null || true)"
  [ -n "$rocm_root" ] && [ -d "$rocm_root" ] \
    || die "hipconfig did not return a usable ROCm root"
  hip_path="$("$hipconfig_bin" -p 2>/dev/null || true)"
  [ -n "$hip_path" ] || hip_path="$rocm_root"
  hip_clang_path="$("$hipconfig_bin" -l 2>/dev/null || true)"
  hip_compiler="$hip_clang_path/clang"
  [ -x "$hip_compiler" ] || [ ! -x "$rocm_root/llvm/bin/clang" ] \
    || hip_compiler="$rocm_root/llvm/bin/clang"
  [ -x "$hip_compiler" ] || die "HIP clang compiler is unavailable under $rocm_root"

  for search_root in "$rocm_root" /opt/rocm; do
    [ -d "$search_root" ] || continue
    while IFS= read -r candidate; do
      [ -f "$candidate" ] || continue
      hip_lang_config="$candidate"
      break 2
    done < <(find "$search_root" -type f -path '*/cmake/hip-lang/hip-lang-config.cmake' 2>/dev/null | sort -V)
  done
  [ -n "$hip_lang_config" ] \
    || die "HIP CMake package is missing; install $required_dev_pkg so hip-lang-config.cmake is available under $rocm_root"

  cmake_prefix_path="$rocm_root;$rocm_root/lib/cmake;$rocm_root/lib64/cmake"

  HIPCXX="$hip_compiler" \
  HIP_PATH="$hip_path" \
  ROCM_PATH="$rocm_root" \
  CMAKE_PREFIX_PATH="$cmake_prefix_path" \
  cmake -S "$LLAMA_SRC" -B "$LLAMA_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_HIP_COMPILER="$hip_compiler" \
    -DCMAKE_HIP_COMPILER_ROCM_ROOT="$rocm_root" \
    -DGGML_HIP=ON \
    -DGGML_RPC=OFF \
    -DGPU_TARGETS="$ROCM_GFX"
  cmake --build "$LLAMA_BUILD" --config Release -j "$(nproc)"

  # Remove the obsolete dynamically loaded backend left by earlier RPC builds.
  rm -f "$LLAMA_BUILD"/bin/libggml-rpc.so*
  [ -x "$LLAMA_BUILD/bin/llama-server" ] || die "llama-server was not built"

  ln -sfn "$LLAMA_BUILD/bin/llama-server" /usr/local/bin/llama-server
  ok "llama.cpp llama-server installed from commit $actual_commit"
}

build_llama_cpp
require_llama_options

# =============================================================================
# 6. SHARED MODEL STORE AND MODEL DOWNLOAD
# =============================================================================
configure_model_store() {
  if [ "$NODE_ROLE" = "server" ]; then
    log "Exporting the shared model store read-only to $CLUSTER_PEER_IP over USB4"
    ufw allow in on "$CLUSTER_IFACE" from "$CLUSTER_PEER_IP" \
      to "$CLUSTER_LOCAL_IP" port 2049 proto tcp >/dev/null
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    yes | ufw --force enable >/dev/null 2>&1 || true
    systemctl enable ufw.service >/dev/null 2>&1 || true
    ufw reload >/dev/null 2>&1 || true

    apt-get install -y nfs-kernel-server
    install -d -m 0755 "$MODEL_ROOT"
    install -d -m 0755 /etc/exports.d
    cat > /etc/exports.d/qwen3d8-models.exports <<EXPORTS
# Managed by $SCRIPT_NAME; the peer reads model artifacts from the controller.
$MODEL_ROOT $CLUSTER_PEER_IP/32(ro,sync,no_subtree_check,root_squash)
EXPORTS
    chmod 0644 /etc/exports.d/qwen3d8-models.exports
    systemctl enable nfs-server.service >/dev/null 2>&1 || true
    systemctl restart nfs-server.service >/dev/null 2>&1 \
      || systemctl start nfs-server.service >/dev/null 2>&1
    exportfs -rav
    systemctl is-active --quiet nfs-server.service \
      || die "nfs-server is not active"
    ok "$MODEL_ROOT exported read-only to $CLUSTER_PEER_IP"
    return
  fi

  log "Mounting the controller model store from $CLUSTER_SERVER_IP over USB4"
  apt-get install -y nfs-common
  install -d -m 0755 "$(dirname "$MODEL_ROOT")"
  mountpoint -q "$MODEL_ROOT" 2>/dev/null || install -d -m 0755 "$MODEL_ROOT"

  sed -i '\%^# >>> qwen3d8 shared model store%,\%^# <<< qwen3d8 shared model store%d' /etc/fstab
  sed -i "\\#[[:space:]]${MODEL_ROOT}[[:space:]]#d" /etc/fstab
  cat >> /etc/fstab <<FSTAB
# >>> qwen3d8 shared model store (managed by $SCRIPT_NAME) >>>
$CLUSTER_SERVER_IP:$MODEL_ROOT $MODEL_ROOT nfs4 ro,_netdev,noatime,nofail,nconnect=4,x-systemd.automount,x-systemd.mount-timeout=60 0 0
# <<< qwen3d8 shared model store <<<
FSTAB
  systemctl daemon-reload >/dev/null 2>&1 || true

  if ! mountpoint -q "$MODEL_ROOT" \
      && find "$MODEL_ROOT" -mindepth 1 -type f -print -quit | grep -q .; then
    warn "Existing local files under $MODEL_ROOT will be hidden by the shared mount and continue using disk space"
    note_action "Local files hidden beneath the model mount still use disk space. To reclaim it later, stop the model service, stop and unmount the model-root automount, remove only confirmed duplicate files, then restart the automount and model service."
  fi

  timeout 60 mount "$MODEL_ROOT" >/dev/null 2>&1 \
    || die "could not mount the shared model store from $CLUSTER_SERVER_IP; start the controller model setup first"
  local mount_source mount_type mount_options
  read -r mount_source mount_type mount_options < <(
    findmnt -T "$MODEL_ROOT" -n -o SOURCE,FSTYPE,OPTIONS
  )
  [[ "$mount_source" == "$CLUSTER_SERVER_IP:$MODEL_ROOT" ]] \
    || die "$MODEL_ROOT is not mounted from the controller (source: $mount_source)"
  [ "$mount_type" = "nfs4" ] \
    || die "$MODEL_ROOT has unexpected filesystem type: $mount_type"
  [[ ",$mount_options," == *,ro,* ]] \
    || die "$MODEL_ROOT must be mounted read-only"
  ok "$MODEL_ROOT mounted read-only from $CLUSTER_SERVER_IP"
}

configure_model_store

check_free_space() {
  local path="$1"
  local required_bytes="$2"
  local label="$3"
  local available

  install -d -m 0755 "$path"
  available="$(df -B1 --output=avail "$path" | tail -n1 | tr -d ' ')"
  if [ "$available" -lt "$required_bytes" ]; then
    die "$label needs at least $((required_bytes / 1024 / 1024 / 1024)) GiB free at $path"
  fi
  ok "$label disk has $((available / 1024 / 1024 / 1024)) GiB free"
}

verify_artifact() {
  # sha256 of a 100 GiB file takes minutes; stamp verified artifacts so
  # reruns only re-check the size until the file changes.
  local file="$1"
  local expected_bytes="$2"
  local expected_sha="$3"
  local label="$4"
  local stamp="${file}.sha256.ok"
  local actual_bytes

  [ -f "$file" ] || die "$label is missing: $file"
  actual_bytes="$(stat -c '%s' "$file")"
  [ "$actual_bytes" -eq "$expected_bytes" ] \
    || die "$label size is $actual_bytes bytes; expected $expected_bytes"

  if [ -s "$stamp" ] \
      && [ "$(cat "$stamp")" = "$expected_sha" ]; then
    ok "$label already verified: $(basename "$file")"
    return 0
  fi

  log "Computing $label checksum (large file, one time)"
  printf '%s  %s\n' "$expected_sha" "$file" | sha256sum --status -c - \
    || die "$label checksum does not match: $file"
  if [ "$NODE_ROLE" = "server" ]; then
    printf '%s\n' "$expected_sha" > "$stamp"
  fi
  ok "$label verified: $(basename "$file") ($((actual_bytes / 1073741824)) GiB)"
}

download_model() {
  [ "$DOWNLOAD_MODEL" = "1" ] || return 0

  if [ "$NODE_ROLE" = "peer" ]; then
    log "Using the controller's shared Signal model artifacts; no peer download is needed"
    verify_artifact "$MODEL_FILE" "$MODEL_EXPECTED_BYTES" "$MODEL_SHA256" \
      "$MODEL_QUANT model"
    verify_artifact "$MMPROJ_FILE" "$MMPROJ_EXPECTED_BYTES" "$MMPROJ_SHA256" \
      "vision projector"
    verify_artifact "$MTP_FILE" "$MTP_EXPECTED_BYTES" "$MTP_SHA256" \
      "MTP draft head"
    return
  fi

  log "Downloading Signal-3.8-Flash-Next $MODEL_QUANT, projector, and MTP head"

  local reserve_bytes=$((25 * 1024 * 1024 * 1024))
  local remaining_bytes=0

  install -d -m 2775 -o "$LLAMA_USER" -g "$LLAMA_USER" "$MODEL_ROOT"
  install -d -m 2775 -o "$LLAMA_USER" -g "$LLAMA_USER" "$MODEL_DIR"
  install -d -m 2775 -o "$LLAMA_USER" -g "$LLAMA_USER" "$MODEL_ROOT/mtp"

  if [ ! -f "$MODEL_FILE" ]; then
    remaining_bytes=$((MODEL_EXPECTED_BYTES))
  fi
  if [ ! -f "$MMPROJ_FILE" ] \
      || [ "$(stat -c '%s' "$MMPROJ_FILE")" -ne "$MMPROJ_EXPECTED_BYTES" ]; then
    remaining_bytes=$((remaining_bytes + MMPROJ_EXPECTED_BYTES))
  fi
  if [ ! -f "$MTP_FILE" ] \
      || [ "$(stat -c '%s' "$MTP_FILE")" -ne "$MTP_EXPECTED_BYTES" ]; then
    remaining_bytes=$((remaining_bytes + MTP_EXPECTED_BYTES))
  fi
  check_free_space "$MODEL_ROOT" "$((remaining_bytes + reserve_bytes))" \
    "$QUANT model set"

  if [ ! -x "$HF_TOOLS_VENV/bin/hf" ]; then
    python3 -m venv "$HF_TOOLS_VENV"
    "$HF_TOOLS_VENV/bin/pip" install --quiet --upgrade pip
    "$HF_TOOLS_VENV/bin/pip" install --quiet "huggingface_hub[cli]"
  fi

  sudo -u "$LLAMA_USER" -H env \
    HF_HOME="$LLAMA_HOME/huggingface" \
    HF_TOKEN="${HF_TOKEN:-}" \
    "$HF_TOOLS_VENV/bin/hf" download "$MODEL_REPO" \
      --revision "$MODEL_REVISION" \
      --include "$MODEL_QUANT/*" \
      --include "${MMPROJ_FILE##*/}" \
      --local-dir "$MODEL_ROOT"

  sudo -u "$LLAMA_USER" -H env \
    HF_HOME="$LLAMA_HOME/huggingface" \
    HF_TOKEN="${HF_TOKEN:-}" \
    "$HF_TOOLS_VENV/bin/hf" download "$MTP_REPO" \
      --include "*.gguf" \
      --local-dir "$MODEL_ROOT/mtp"

  chown -R "$LLAMA_USER:$LLAMA_USER" "$MODEL_ROOT"
  chmod 0755 "$MODEL_ROOT" "$MODEL_DIR" "$MODEL_ROOT/mtp"
  chmod 0644 "$MODEL_FILE" "$MMPROJ_FILE" "$MTP_FILE"

  verify_artifact "$MODEL_FILE" "$MODEL_EXPECTED_BYTES" "$MODEL_SHA256" \
    "$MODEL_QUANT model"
  verify_artifact "$MMPROJ_FILE" "$MMPROJ_EXPECTED_BYTES" "$MMPROJ_SHA256" \
    "vision projector"
  verify_artifact "$MTP_FILE" "$MTP_EXPECTED_BYTES" "$MTP_SHA256" \
    "MTP draft head"
}

download_model

# =============================================================================
# 7. RUNTIME HELPERS AND STATUS
# =============================================================================
install_runtime_helpers() {
  install -d -m 0755 "$CONFIG_ROOT"

  cat > "$CONFIG_ROOT/cluster.env" <<ENV
NODE_ROLE=$NODE_ROLE
CLUSTER_LOCAL_IP=$CLUSTER_LOCAL_IP
CLUSTER_PEER_IP=$CLUSTER_PEER_IP
LLAMA_PORT=$LLAMA_PORT
ROUTER_PEER_IP=$ROUTER_PEER_IP
MODEL_REPO=$MODEL_REPO
MODEL_REVISION=$MODEL_REVISION
MODEL_FILE=$MODEL_FILE
MODEL_EXPECTED_BYTES=$MODEL_EXPECTED_BYTES
MODEL_SHA256=$MODEL_SHA256
MMPROJ_FILE=$MMPROJ_FILE
MMPROJ_EXPECTED_BYTES=$MMPROJ_EXPECTED_BYTES
MMPROJ_MEMORY_ESTIMATE_GIB=$MMPROJ_MEMORY_ESTIMATE_GIB
MTP_FILE=$MTP_FILE
MTP_EXPECTED_BYTES=$MTP_EXPECTED_BYTES
MTP_SHA256=$MTP_SHA256
MTP_MEMORY_ESTIMATE_GIB=$MTP_MEMORY_ESTIMATE_GIB
MTP_DRAFT_N_MAX=$MTP_DRAFT_N_MAX
MODEL_ARTIFACT_GIB=$MODEL_ARTIFACT_GIB
MODEL_QUANT=$MODEL_QUANT
MODEL_ALIAS=$MODEL_ALIAS
MODEL_RESIDENT_ESTIMATE_GIB=$MODEL_RESIDENT_ESTIMATE_GIB
KV_MEMORY_ESTIMATE_GIB=$KV_MEMORY_ESTIMATE_GIB
NODE_MEMORY_ESTIMATE_GIB=$NODE_MEMORY_ESTIMATE_GIB
NODE_HEADROOM_GIB=$NODE_HEADROOM_GIB
PARALLEL_SLOTS=$PARALLEL_SLOTS
CONTEXT_K=$CONTEXT_K
CONTEXT_PER_SLOT=$CONTEXT_PER_SLOT
NATIVE_CONTEXT_PER_SLOT=$NATIVE_CONTEXT_PER_SLOT
CONTEXT_SCALING=$CONTEXT_SCALING
YARN_ROPE_SCALE=$YARN_ROPE_SCALE
YARN_MODEL_CONTEXT_OVERRIDE=$YARN_MODEL_CONTEXT_OVERRIDE
KV_CACHE_TYPE=$KV_CACHE_TYPE
SIGNAL_TEMPERATURE=$SIGNAL_TEMPERATURE
SIGNAL_MIN_P=$SIGNAL_MIN_P
MODEL_SIZE_SOURCE=$MODEL_SIZE_SOURCE
ENV
  chmod 0644 "$CONFIG_ROOT/cluster.env"

  cat > /usr/local/bin/qwen3d8-status <<'STATUS'
#!/usr/bin/env bash
set -uo pipefail

[ -r /etc/qwen3d8/cluster.env ] && . /etc/qwen3d8/cluster.env

echo "role: ${NODE_ROLE:-unknown}"
echo "model: ${MODEL_QUANT:-unknown} (Signal ${MODEL_REPO:-?} @ ${MODEL_REVISION:-?})"
echo "slots: ${PARALLEL_SLOTS:-?} per node"
echo "KV cache: ${KV_CACHE_TYPE:-unknown}"
echo "context: ${CONTEXT_K:-?} Ki per slot (${CONTEXT_PER_SLOT:-?} tokens; ${CONTEXT_SCALING:-native})"
if [ "${CONTEXT_SCALING:-native}" = "yarn" ]; then
  echo "YaRN: ${YARN_ROPE_SCALE:-?}x from ${NATIVE_CONTEXT_PER_SLOT:-262144} tokens"
fi
echo "MTP draft head: ${MTP_FILE:-unknown} (n max ${MTP_DRAFT_N_MAX:-?})"
echo "estimated node use: ${NODE_MEMORY_ESTIMATE_GIB:-?} GiB; ComfyUI space ${NODE_HEADROOM_GIB:-?} GiB"
echo "local/peer: ${CLUSTER_LOCAL_IP:-?} / ${CLUSTER_PEER_IP:-?}"
echo

systemctl status qwen3d8-server.service --no-pager -n 8 || true
echo "-- local llama-server --"
curl -fsS --max-time 5 "http://127.0.0.1:${LLAMA_PORT:-8081}/health" || true
echo
echo "-- peer llama-server (${ROUTER_PEER_IP:-?}) --"
curl -fsS --max-time 5 "http://${ROUTER_PEER_IP:-127.0.0.1}:${LLAMA_PORT:-8081}/health" || true
echo
if [ "${NODE_ROLE:-}" != "peer" ]; then
  systemctl status nginx.service --no-pager -n 5 || true
  docker ps --filter name=open-webui 2>/dev/null || true
  echo "-- router /v1/models --"
  curl -fsS --max-time 5 "http://127.0.0.1:${NGINX_PORT:-80}/v1/models" || true
  echo
fi
STATUS
chmod 0755 /usr/local/bin/qwen3d8-status
}

install_runtime_helpers

# =============================================================================
# 8. LOCAL INFERENCE SERVICE (EVERY NODE)
# =============================================================================
install_inference_service() {
  log "Installing the local Signal $QUANT llama-server service"

  [ -f "$MODEL_FILE" ] || die "model is missing: $MODEL_FILE; rerun without --skip-model"
  [ -f "$MMPROJ_FILE" ] || die "vision projector is missing: $MMPROJ_FILE; rerun without --skip-model"
  [ -f "$MTP_FILE" ] || die "MTP draft head is missing: $MTP_FILE; rerun without --skip-model"
  sudo -u "$LLAMA_USER" test -r "$MODEL_FILE" \
    || die "model is not readable by $LLAMA_USER: $MODEL_FILE"
  sudo -u "$LLAMA_USER" test -r "$MMPROJ_FILE" \
    || die "vision projector is not readable by $LLAMA_USER: $MMPROJ_FILE"
  sudo -u "$LLAMA_USER" test -r "$MTP_FILE" \
    || die "MTP draft head is not readable by $LLAMA_USER: $MTP_FILE"

  if [ "$REBOOT_REQUIRED" = "1" ]; then
    # A stale server holding the GTT window makes the new TTM limit
    # meaningless and would OOM the next start.
    systemctl disable --now qwen3d8-server.service >/dev/null 2>&1 || true
  fi

  cat > /etc/systemd/system/qwen3d8-server.service <<UNIT
[Unit]
Description=Signal-3.8-Flash-Next $QUANT llama-server (node-local, MTP)
After=network-online.target
Wants=network-online.target
RequiresMountsFor=$MODEL_ROOT
StartLimitIntervalSec=600
StartLimitBurst=2

[Service]
Type=simple
User=$LLAMA_USER
Group=$LLAMA_USER
SupplementaryGroups=render video
Environment=HOME=$LLAMA_HOME
Environment=MALLOC_ARENA_MAX=2
UnsetEnvironment=GGML_CUDA_ENABLE_UNIFIED_MEMORY
WorkingDirectory=$MODEL_ROOT
ExecStart=/usr/bin/env -u GGML_CUDA_ENABLE_UNIFIED_MEMORY \\
  /usr/local/bin/llama-server \\
  --model $MODEL_FILE \\
  --alias $MODEL_ALIAS \\
  --device ROCm0 \\
  --gpu-layers all \\
  --fit off \\
  --parallel $PARALLEL_SLOTS \\
  --ctx-size $CONTEXT_PER_SLOT $YARN_SERVER_ARGS \\
  --cache-type-k $KV_CACHE_TYPE \\
  --cache-type-v $KV_CACHE_TYPE \\
  --load-mode mmap \\
  --lazy-mode on \\
  --cache-ram 0 \\
  --batch-size 1024 \\
  --ubatch-size 128 \\
  --flash-attn on \\
  --mmproj $MMPROJ_FILE \\
  --mmproj-device ROCm0 \\
  --spec-type draft-mtp \\
  --model-draft $MTP_FILE \\
  --spec-draft-n-max $MTP_DRAFT_N_MAX \\
  --no-spec-draft-backend-sampling \\
  --temp $SIGNAL_TEMPERATURE \\
  --top-p $SIGNAL_TOP_P \\
  --top-k $SIGNAL_TOP_K \\
  --min-p $SIGNAL_MIN_P \\
  --jinja \\
  --reasoning on \\
  --host 0.0.0.0 \\
  --port $LLAMA_PORT
Restart=on-failure
RestartSec=30
TimeoutStartSec=infinity
OOMPolicy=stop
LimitMEMLOCK=infinity
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  # Retire the RPC-era units and helper from earlier cluster versions.
  systemctl disable --now qwen3d8-rpc.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/qwen3d8-rpc.service
  rm -f /usr/local/bin/qwen3d8-wait-rpc
  systemctl daemon-reload >/dev/null 2>&1 || true

  ensure_boot_unit qwen3d8-server.service
  if [ "$REBOOT_REQUIRED" = "1" ]; then
    warn "local llama-server is enabled and will start after reboot"
  else
    ok "local llama-server enabled; startup is deferred until firewall setup completes"
  fi
}

install_inference_service

# =============================================================================
# 10. OPEN WEBUI AND NGINX
# =============================================================================
install_open_webui() {
  [ "$NODE_ROLE" = "server" ] || return 0
  [ "$INSTALL_WEBUI" = "1" ] || return 0

  log "Installing Open WebUI and Nginx"

  apt-get install -y docker.io nginx
  ensure_boot_unit docker.service
  systemctl start docker.service

  install -d -m 0755 "$CONFIG_ROOT"
  install -d -m 0755 "$OPENWEBUI_DATA"
  if [ ! -s "$OPENWEBUI_SECRET_FILE" ]; then
    openssl rand -hex 32 > "$OPENWEBUI_SECRET_FILE"
    chmod 0600 "$OPENWEBUI_SECRET_FILE"
  fi
  local webui_secret
  webui_secret="$(cat "$OPENWEBUI_SECRET_FILE")"

  docker pull "$OPENWEBUI_IMAGE"
  docker rm -f "$OPENWEBUI_CONTAINER" >/dev/null 2>&1 || true
  docker run -d \
    --name "$OPENWEBUI_CONTAINER" \
    --restart always \
    -p "127.0.0.1:${WEBUI_HOST_PORT}:8080" \
    --add-host=host.docker.internal:host-gateway \
    -v "$OPENWEBUI_DATA:/app/backend/data" \
    -e "WEBUI_SECRET_KEY=$webui_secret" \
    -e "ENABLE_OLLAMA_API=False" \
    -e "ENABLE_OPENAI_API=True" \
    -e "OPENAI_API_BASE_URLS=http://host.docker.internal:${NGINX_PORT}/v1" \
    -e "OPENAI_API_KEYS=EMPTY" \
    -e "DEFAULT_MODELS=$MODEL_ALIAS" \
    "$OPENWEBUI_IMAGE"

  docker inspect \
    --format '{{index .RepoDigests 0}}' "$OPENWEBUI_IMAGE" \
    > "$CONFIG_ROOT/openwebui-image.digest" 2>/dev/null || true
  ok "Open WebUI container started with restart=always"

  # Session-aware router: both node llama-servers appear as one OpenAI
  # endpoint. Each client session is placed on a node that is not already
  # serving a request and stays there while it is active, keyed by
  # X-Session-Id when the client sends one and by its TCP connection
  # otherwise, so concurrent sessions from one workstation land on
  # different nodes. A stopped session that resumes later is placed on an
  # available node instead of assuming its previous node is free. When the
  # Lua module is unavailable the router falls back to a static
  # consistent hash on client address.
  local router_lua=0
  dpkg -s libnginx-mod-http-lua >/dev/null 2>&1 \
    || apt-get install -y libnginx-mod-http-lua >/dev/null 2>&1 || true
  dpkg -s libnginx-mod-http-lua >/dev/null 2>&1 && router_lua=1

  if [ "$router_lua" = "1" ]; then
    cat > /etc/nginx/sites-available/qwen3d8 <<NGINX
lua_shared_dict qwen3d8_affinity 128k;

upstream qwen3d8_node_local {
    server 127.0.0.1:$LLAMA_PORT max_fails=3 fail_timeout=15s;
}

upstream qwen3d8_node_peer {
    server $ROUTER_PEER_IP:$LLAMA_PORT max_fails=3 fail_timeout=15s;
}

server {
    listen $NGINX_PORT default_server;
    listen [::]:$NGINX_PORT default_server;
    server_name _;

    client_max_body_size 100m;

    set \$qwen3d8_upstream qwen3d8_node_local;

    location /v1/ {
        access_by_lua_block {
            local shm = ngx.shared.qwen3d8_affinity
            local SESSION_TTL = 600
            local ADDR_TTL = 3600
            local INFLIGHT_TTL = 1800
            local NODES = {
                { name = "local", upstream = "qwen3d8_node_local",
                  host = "127.0.0.1", port = $LLAMA_PORT },
                { name = "peer", upstream = "qwen3d8_node_peer",
                  host = "$ROUTER_PEER_IP", port = $LLAMA_PORT },
            }

            local function inflight(name)
                return shm:get("inflight:" .. name) or 0
            end

            local function alive(node)
                local sock = ngx.socket.tcp()
                sock:settimeouts(200, 200, 200)
                local ok = sock:connect(node.host, node.port)
                if ok then sock:close() end
                return ok and true or false
            end

            local candidates = {}
            for _, node in ipairs(NODES) do
                if alive(node) then candidates[#candidates + 1] = node end
            end
            if #candidates == 0 then candidates = NODES end

            local sid = ngx.var.http_x_session_id
            local key
            if sid and sid ~= "" then
                key = "sid:" .. sid
            else
                key = "conn:" .. ngx.var.remote_addr .. ":" .. ngx.var.remote_port
            end

            local home = shm:get("addr:" .. ngx.var.remote_addr)
            local chosen
            local sticky = shm:get(key)
            for _, node in ipairs(candidates) do
                if node.name == sticky then chosen = node break end
            end
            if not chosen then
                for _, node in ipairs(candidates) do
                    if node.name == home and inflight(node.name) == 0 then
                        chosen = node break
                    end
                end
            end
            if not chosen then
                chosen = candidates[1]
                for _, node in ipairs(candidates) do
                    local load = inflight(node.name)
                    local best = inflight(chosen.name)
                    local tie_off_home = load == best and chosen.name == home
                        and node.name ~= home and load > 0
                    if load < best or tie_off_home then
                        chosen = node
                    end
                end
            end

            shm:set(key, chosen.name, SESSION_TTL)
            shm:set("addr:" .. ngx.var.remote_addr, chosen.name, ADDR_TTL)
            shm:incr("inflight:" .. chosen.name, 1, 0, INFLIGHT_TTL)
            ngx.ctx.qwen3d8_node = chosen.name
            ngx.var.qwen3d8_upstream = chosen.upstream
        }

        log_by_lua_block {
            local node = ngx.ctx.qwen3d8_node
            if node then
                local left = ngx.shared.qwen3d8_affinity:incr("inflight:" .. node, -1)
                if left and left < 0 then
                    ngx.shared.qwen3d8_affinity:set("inflight:" .. node, 0)
                end
            end
        }

        proxy_pass http://\$qwen3d8_upstream\$uri\$is_args\$args;
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_next_upstream error timeout http_502 http_503 http_504;
    }

    location / {
        proxy_pass http://127.0.0.1:$WEBUI_HOST_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
NGINX
    rm -f /etc/nginx/sites-enabled/default
    ln -sfn /etc/nginx/sites-available/qwen3d8 /etc/nginx/sites-enabled/qwen3d8
    if ! nginx -t >/dev/null 2>&1; then
      warn "Nginx Lua session router failed validation; falling back to consistent-hash routing"
      router_lua=0
    fi
  fi

  if [ "$router_lua" != "1" ]; then
    cat > /etc/nginx/sites-available/qwen3d8 <<NGINX
map \$http_x_session_id\$remote_addr \$qwen3d8_route_key {
    default \$http_x_session_id\$remote_addr;
}

upstream qwen3d8_nodes {
    hash \$qwen3d8_route_key consistent;
    server 127.0.0.1:$LLAMA_PORT max_fails=3 fail_timeout=15s;
    server $ROUTER_PEER_IP:$LLAMA_PORT max_fails=3 fail_timeout=15s;
}

server {
    listen $NGINX_PORT default_server;
    listen [::]:$NGINX_PORT default_server;
    server_name _;

    client_max_body_size 100m;

    location /v1/ {
        proxy_pass http://qwen3d8_nodes/v1/;
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_next_upstream error timeout http_502 http_503 http_504;
    }

    location / {
        proxy_pass http://127.0.0.1:$WEBUI_HOST_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
NGINX
    rm -f /etc/nginx/sites-enabled/default
    ln -sfn /etc/nginx/sites-available/qwen3d8 /etc/nginx/sites-enabled/qwen3d8
  fi

  nginx -t
  ensure_boot_unit nginx.service
  systemctl restart nginx.service

  local net
  for net in $LAN_NETS; do
    ufw allow from "$net" to any port "$NGINX_PORT" proto tcp >/dev/null
  done
  yes | ufw enable >/dev/null 2>&1 || true
  grep -q '^ENABLED=yes' /etc/ufw/ufw.conf \
    || die "UFW is not configured to restore at boot"

  ok "Open WebUI is available through Nginx on port $NGINX_PORT"
}

install_open_webui

# =============================================================================
# 11. FIREWALL AND SUMMARY
# =============================================================================
configure_runtime_firewall() {
  log "Finalizing persistent runtime firewall rules"

  ufw allow OpenSSH >/dev/null 2>&1 || ufw allow 22/tcp >/dev/null 2>&1 || true

  # Legacy RPC rule from pre-Signal installs.
  ufw --force delete in on "$CLUSTER_IFACE" from "$CLUSTER_PEER_IP" \
    to "$CLUSTER_LOCAL_IP" port 50053 proto tcp >/dev/null 2>&1 || true

  if [ "$NODE_ROLE" = "peer" ]; then
    # Accept model traffic from the controller router over the private link.
    ufw allow in on "$CLUSTER_IFACE" from "$CLUSTER_PEER_IP" \
      to "$CLUSTER_LOCAL_IP" port "$LLAMA_PORT" proto tcp >/dev/null
  else
    local net
    if [ "$INSTALL_WEBUI" = "1" ]; then
      for net in $LAN_NETS; do
        ufw allow from "$net" to any port "$NGINX_PORT" proto tcp >/dev/null
      done
      # Open WebUI reaches the shared /v1 endpoint through Nginx.
      ufw allow in on docker0 to any port "$NGINX_PORT" proto tcp >/dev/null
    else
      for net in $LAN_NETS; do
        ufw allow from "$net" to any port "$LLAMA_PORT" proto tcp >/dev/null
      done
    fi
  fi

  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  yes | ufw enable >/dev/null 2>&1 || true
  systemctl enable ufw.service >/dev/null 2>&1 || true
  ufw reload >/dev/null 2>&1 || true

  grep -q '^ENABLED=yes' /etc/ufw/ufw.conf \
    || die "UFW is not configured to restore at boot"
  ufw status verbose | grep '^Status: active' >/dev/null \
    || die "UFW is not active"
  ok "UFW is active, default-deny, and persistent"
}

configure_runtime_firewall

if [ "$REBOOT_REQUIRED" != "1" ]; then
  # Always restart, not just start: a rerun can follow a fresh llama-server
  # build (patches, a bumped LLAMA_CPP_COMMIT, or changed flags), and an
  # already-running service must reload to actually use the new binary.
  systemctl restart --no-block qwen3d8-server.service >/dev/null 2>&1 || true
  ok "local llama-server (re)started; it serves $MODEL_ALIAS on port $LLAMA_PORT"
fi

echo
echo "${GRN}${BOLD}Signal $QUANT installation complete on $(hostname -s)${RST}"
echo "  role:          $NODE_ROLE"
echo "  model:         Signal-3.8-Flash-Next $MODEL_QUANT"
echo "  revision:      $MODEL_REVISION"
echo "  slots:         $PARALLEL_SLOTS local slot"
echo "  KV cache:      $KV_CACHE_TYPE"
echo "  context:       ${CONTEXT_K} Ki per slot ($CONTEXT_PER_SLOT tokens; $CONTEXT_SCALING)"
if [ "$CONTEXT_SCALING" = "yarn" ]; then
  echo "  YaRN scale:    ${YARN_ROPE_SCALE}x from $NATIVE_CONTEXT_PER_SLOT tokens"
fi
echo "  MTP:           $MTP_FILE (n max $MTP_DRAFT_N_MAX)"
echo "  model file:    $MODEL_FILE"
echo "  ROCm target:   $ROCM_VERSION / $ROCM_GFX"
echo "  llama.cpp:     $LLAMA_CPP_TAG ($LLAMA_CPP_COMMIT)"
echo "  USB4:          $CLUSTER_LOCAL_IP <-> $CLUSTER_PEER_IP (router, NFS, telemetry)"
echo "  node API:      http://127.0.0.1:$LLAMA_PORT/v1"
echo "  est. ComfyUI:  $NODE_HEADROOM_GIB GiB free of the $GTT_GIB GiB GTT window"
if [ "$NODE_ROLE" = "server" ]; then
  [ "$INSTALL_WEBUI" = "1" ] \
    && echo "  LAN UI/API:    http://$(hostname -s):$NGINX_PORT (routes both nodes)" \
    || echo "  LAN API:       http://$(hostname -s):$LLAMA_PORT/v1 (this node only)"
fi
echo "  status:        sudo qwen3d8-status"

if [ "$REBOOT_REQUIRED" = "1" ]; then
  echo
  echo "${YLW}${BOLD}Reboot required${RST}"
  echo "  Reboot this node before evaluating service startup."
fi

if [ "${#ACTIONS[@]}" -gt 0 ]; then
  echo
  echo "${YLW}${BOLD}Action required${RST}"
  for action in "${ACTIONS[@]}"; do
    echo "${YLW}  *${RST} $action"
  done
fi
