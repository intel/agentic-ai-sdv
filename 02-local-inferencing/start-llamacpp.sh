#!/bin/bash
# llama.cpp llama-server (Vulkan or OpenVINO) — serve a single GGUF from Hugging Face.
# Parallel stack to start.sh (vLLM) and start-ovms.sh (OVMS).
#
# Weights are downloaded ONCE into LLAMACPP_MODEL_CACHE_ROOT, then served offline.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"

# Backend: 'vulkan' or 'openvino'. Selects the GGML acceleration path and the
# matching pinned llama.cpp server image (both built from llama.cpp b11960 /
# v0.8.0; the openvino image bundles OpenVINO 2026.4.1):
#   vulkan   → ghcr.io/ggml-org/llama.cpp:server-vulkan-b11960   (Vulkan device detection)
#   openvino → ghcr.io/ggml-org/llama.cpp:server-openvino-b11960 (OpenVINO backend; no Vulkan)
# Default: vulkan on bare metal; openvino on WSL — WSL containers typically see
# "Available devices: (none)" for Vulkan even with /dev/dxg, while the OpenVINO
# backend works with the same dxg + /usr/lib/wsl recipe as OVMS. Override with
# LLAMACPP_BACKEND=vulkan (or openvino) explicitly.
if [ -z "${LLAMACPP_BACKEND:-}" ]; then
  if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
    LLAMACPP_BACKEND=openvino
  else
    LLAMACPP_BACKEND=vulkan
  fi
fi
case "$LLAMACPP_BACKEND" in
  vulkan)   _default_image="ghcr.io/ggml-org/llama.cpp:server-vulkan-b11960" ;;
  openvino) _default_image="ghcr.io/ggml-org/llama.cpp:server-openvino-b11960" ;;
  *) echo "ERROR: LLAMACPP_BACKEND must be 'vulkan' or 'openvino' (got '$LLAMACPP_BACKEND')" >&2; exit 2 ;;
esac
IMAGE="${LLAMACPP_IMAGE:-$_default_image}"
CONTAINER_NAME="${LLAMACPP_CONTAINER_NAME:-llamacpp}"
HOST_PORT="${LLAMACPP_PORT:-8200}"
CONTAINER_PORT="${LLAMACPP_CONTAINER_PORT:-8080}"

export CONTAINER_NAME HOST_PORT
# shellcheck source=vllm-common.sh
. "$DIR/vllm-common.sh"

FORCE_CLEANUP=0
PULL_ONLY=0
for arg in "$@"; do
  case "$arg" in
    -f|--force) FORCE_CLEANUP=1 ;;
    --pull-only) PULL_ONLY=1 ;;
    -h|--help)
      echo "Usage: ./start-llamacpp.sh [--force] [--pull-only]"
      echo "  --force      free a stuck port $HOST_PORT before starting"
      echo "  --pull-only  download GGUF into the cache, then exit (no serve)"
      echo "Tuning is via env vars — see README.md 'llama.cpp (GGUF alternative)'."
      exit 0 ;;
    *) echo "Unknown option: $arg (try --help)" >&2; exit 2 ;;
  esac
done

HF_MODEL_ID="${HF_MODEL_ID:-bartowski/Qwen2.5-7B-Instruct-GGUF}"
GGUF_FILE="${GGUF_FILE:-${HF_GGUF_FILE:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}}"
LLAMACPP_MODEL_NAME="${LLAMACPP_MODEL_NAME:-$(basename "$GGUF_FILE" .gguf)}"
LLAMACPP_CTX="${LLAMACPP_CTX:-8192}"
LLAMACPP_N_GPU_LAYERS="${LLAMACPP_N_GPU_LAYERS:-999}"
LLAMACPP_MODEL_CACHE_ROOT="${LLAMACPP_MODEL_CACHE_ROOT:-${HF_MODEL_CACHE_ROOT:-$HOME/models/llamacpp}}"
# Optional override: a container image with an `hf` CLI, used ONLY when host has no
# hf/huggingface-cli/curl path. Do NOT default to llm-scaler-vllm — that image is
# multi-GB and unrelated to llama.cpp (was pulling it just to download a GGUF).
LLAMACPP_HF_IMAGE="${LLAMACPP_HF_IMAGE:-}"

# --- Multi-GPU knobs (all overridable per model in deploy-llamacpp.conf) -----
# LLAMACPP_GPU_AUTO      1 = auto-detect devices/split when not pinned below.
# LLAMACPP_DEVICES       'auto' = detector; or comma list e.g. Vulkan0,Vulkan1.
# LLAMACPP_SPLIT_MODE    'auto' = none for 1 GPU, layer for 2+; or none/layer/row/tensor.
# LLAMACPP_TENSOR_SPLIT  'auto' = equal split across devices; or explicit e.g. 1,1.
# LLAMACPP_MAIN_GPU      main GPU index (passed only when set to a non-default).
# LLAMACPP_SKIP_GPU_DETECT 1 = never run the detector (use explicit env only).
LLAMACPP_GPU_AUTO="${LLAMACPP_GPU_AUTO:-1}"
LLAMACPP_DEVICES="${LLAMACPP_DEVICES:-auto}"
LLAMACPP_SPLIT_MODE="${LLAMACPP_SPLIT_MODE:-auto}"
LLAMACPP_TENSOR_SPLIT="${LLAMACPP_TENSOR_SPLIT:-auto}"
LLAMACPP_MAIN_GPU="${LLAMACPP_MAIN_GPU:-0}"
LLAMACPP_SKIP_GPU_DETECT="${LLAMACPP_SKIP_GPU_DETECT:-0}"

MODEL_DIR_BASENAME="${HF_MODEL_ID##*/}"
CACHE_DIR="$LLAMACPP_MODEL_CACHE_ROOT/$MODEL_DIR_BASENAME"
MODEL_GGUF_CONTAINER="/models/$MODEL_DIR_BASENAME/$GGUF_FILE"
TARGET_ON_HOST="$CACHE_DIR/$GGUF_FILE"

ensure_llamacpp_image() {
  echo "==> Ensure llama.cpp image is available: $IMAGE"
  if [ -f "$DIR/llama-cpp-vulkan.tar" ]; then
    echo "    Loading from local tarball llama-cpp-vulkan.tar"
    docker load -i "$DIR/llama-cpp-vulkan.tar"
  elif ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "    No tarball and image not local; pulling from registry..."
    if ! docker pull "$IMAGE"; then
      echo "ERROR: Could not pull '$IMAGE' from the registry."
      echo "If this host is offline, provide the image instead:"
      echo "  place llama-cpp-vulkan.tar in $DIR, or: docker load -i <your-export.tar>"
      exit 1
    fi
  fi
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "ERROR: Container image not found locally after load/pull: $IMAGE"
    echo "Place llama-cpp-vulkan.tar in $DIR and run again, or: docker load -i <your-export.tar>"
    exit 1
  fi
}

model_cached() {
  [ -f "$TARGET_ON_HOST" ]
}

download_gguf() {
  mkdir -p "$CACHE_DIR"
  if [ ! -w "$LLAMACPP_MODEL_CACHE_ROOT" ]; then
    echo "ERROR: Model cache root is not writable: $LLAMACPP_MODEL_CACHE_ROOT"
    exit 1
  fi
  resolve_docker_network_opts

  # Prefer lightweight host tools. Never pull llm-scaler just to fetch a GGUF.
  if command -v hf >/dev/null 2>&1; then
    echo "    Downloading via host 'hf' CLI..."
    HF_TOKEN="${HF_TOKEN:-}" hf download "$HF_MODEL_ID" "$GGUF_FILE" \
      --local-dir "$CACHE_DIR"
  elif command -v huggingface-cli >/dev/null 2>&1; then
    echo "    Downloading via host 'huggingface-cli'..."
    HF_TOKEN="${HF_TOKEN:-}" huggingface-cli download "$HF_MODEL_ID" "$GGUF_FILE" \
      --local-dir "$CACHE_DIR"
  elif python3 -c 'import huggingface_hub' >/dev/null 2>&1; then
    echo "    Downloading via python huggingface_hub..."
    HF_MODEL_ID="$HF_MODEL_ID" GGUF_FILE="$GGUF_FILE" CACHE_DIR="$CACHE_DIR" \
      HF_TOKEN="${HF_TOKEN:-}" python3 - <<'PY'
from huggingface_hub import hf_hub_download
import os
hf_hub_download(
    repo_id=os.environ["HF_MODEL_ID"],
    filename=os.environ["GGUF_FILE"],
    local_dir=os.environ["CACHE_DIR"],
    token=os.environ.get("HF_TOKEN") or None,
)
PY
  elif command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1; then
    # Direct resolve URL — works for public repos; pass HF_TOKEN for gated ones.
    local url="https://huggingface.co/${HF_MODEL_ID}/resolve/main/${GGUF_FILE}"
    local tmp="$TARGET_ON_HOST.partial"
    echo "    Downloading via HTTP: $url"
    if command -v curl >/dev/null 2>&1; then
      local curl_auth=()
      [ -n "${HF_TOKEN:-}" ] && curl_auth=(-H "Authorization: Bearer ${HF_TOKEN}")
      curl -fL --retry 3 --retry-delay 2 "${curl_auth[@]}" -o "$tmp" "$url"
    else
      local wget_auth=()
      [ -n "${HF_TOKEN:-}" ] && wget_auth=(--header="Authorization: Bearer ${HF_TOKEN}")
      wget -O "$tmp" "${wget_auth[@]}" "$url"
    fi
    mv -f "$tmp" "$TARGET_ON_HOST"
  elif [ -n "$LLAMACPP_HF_IMAGE" ]; then
    echo "    Downloading via container HF CLI ($LLAMACPP_HF_IMAGE)..."
    if ! docker image inspect "$LLAMACPP_HF_IMAGE" >/dev/null 2>&1; then
      echo "    Pulling HF helper image: $LLAMACPP_HF_IMAGE"
      docker pull "$LLAMACPP_HF_IMAGE" || {
        echo "ERROR: could not pull LLAMACPP_HF_IMAGE=$LLAMACPP_HF_IMAGE"
        exit 1
      }
    fi
    docker run --rm --pull=never \
      "${DOCKER_NETWORK_OPTS[@]}" \
      -v "$LLAMACPP_MODEL_CACHE_ROOT:/models" \
      -e HF_TOKEN \
      -e HUGGING_FACE_HUB_TOKEN="${HF_TOKEN:-}" \
      --entrypoint hf \
      "$LLAMACPP_HF_IMAGE" download "$HF_MODEL_ID" "$GGUF_FILE" \
      --local-dir "/models/$MODEL_DIR_BASENAME"
  else
    echo "ERROR: no GGUF downloader available."
    echo "  Install one of: 'hf' (huggingface_hub), curl, or wget;"
    echo "  or set LLAMACPP_HF_IMAGE to an image that provides the 'hf' CLI."
    echo "  Do not use llm-scaler-vllm for this — it is unrelated and multi-GB."
    exit 1
  fi
  if ! model_cached; then
    echo "ERROR: download finished but GGUF not found: $TARGET_ON_HOST"
    exit 1
  fi
  touch "$CACHE_DIR/.download-complete"
}

ensure_llamacpp_image

echo "==> GGUF model cache: $CACHE_DIR"
echo "    HF repo: $HF_MODEL_ID"
echo "    File:    $GGUF_FILE"

if model_cached; then
  echo "    Cache present, skipping download."
else
  echo "    Not cached yet. Downloading from Hugging Face (first run only)..."
  download_gguf
  echo "    Download complete."
fi

if [ "$PULL_ONLY" = 1 ]; then
  echo "==> Pull-only: GGUF cached at $TARGET_ON_HOST (not serving)."
  exit 0
fi

if [ "$LLAMACPP_BACKEND" = vulkan ] && [ "${LLAMACPP_SKIP_VULKAN_CHECK:-0}" != "1" ]; then
  "$DIR/check_vulkan_gpu.sh" || exit 1
fi

# Container user + render group (same pattern as start-ovms.sh).
if docker info --format '{{.Host.Security.Rootless}}' 2>/dev/null | grep -q true; then
  LLAMACPP_RUN_USER="0:0"
  LLAMACPP_GROUP_OPTS=(--group-add keep-groups)
else
  LLAMACPP_RUN_USER="$(id -u):$(id -g)"
  _render_gid="$(stat -c '%g' /dev/dri/render* 2>/dev/null | head -n 1)"
  LLAMACPP_GROUP_OPTS=()
  [ -n "$_render_gid" ] && LLAMACPP_GROUP_OPTS=(--group-add "$_render_gid")
fi

echo "==> Preflight: clear old '$CONTAINER_NAME' and free port $HOST_PORT"
remove_vllm_container || true
if ! wait_for_port_free; then
  report_port_holder
  if [ "$FORCE_CLEANUP" = 1 ] && kill_port_holder && wait_for_port_free; then
    echo "    port $HOST_PORT freed (forced)"
  else
    echo ""
    echo "ERROR: port $HOST_PORT is occupied."
    echo "  ./stop-llamacpp.sh --force   or   LLAMACPP_PORT=8201 ./start-llamacpp.sh --force"
    exit 1
  fi
fi

resolve_docker_network_opts

# --- Resolve GPU device list + split mode ------------------------------------
# Vulkan backend only: resolve explicit Vulkan device names + split mode. The
# OpenVINO backend has no Vulkan device table, so it serves without --device /
# --split-mode / --tensor-split (device selection is OpenVINO's own, via /dev/dri).
RESOLVED_DEVICES=""
RESOLVED_COUNT=1
SPLIT_MODE="none"
TENSOR_SPLIT=""
if [ "$LLAMACPP_BACKEND" != vulkan ]; then
  echo "==> Backend '$LLAMACPP_BACKEND': skipping Vulkan device detection (OpenVINO selects devices via /dev/dri)."
elif [ "$LLAMACPP_DEVICES" != "auto" ] && [ -n "$LLAMACPP_DEVICES" ]; then
  RESOLVED_DEVICES="$LLAMACPP_DEVICES"
  RESOLVED_COUNT="$(awk -F, '{print NF}' <<<"$RESOLVED_DEVICES")"
  echo "==> GPU devices pinned by config: $RESOLVED_DEVICES ($RESOLVED_COUNT)"
elif [ "$LLAMACPP_GPU_AUTO" = "1" ] && [ "$LLAMACPP_SKIP_GPU_DETECT" != "1" ]; then
  echo "==> Auto-detecting Vulkan GPUs (LLAMACPP_DEVICES=auto)..."
  if _detect_out="$(LLAMACPP_IMAGE="$IMAGE" "$DIR/detect_llamacpp_gpus.sh")"; then
    RESOLVED_DEVICES="$(sed -n 's/^LLAMACPP_RESOLVED_DEVICES=//p' <<<"$_detect_out")"
    RESOLVED_COUNT="$(sed -n 's/^LLAMACPP_RESOLVED_COUNT=//p' <<<"$_detect_out")"
  else
    echo "ERROR: GPU auto-detection failed (Vulkan saw no devices)."
    echo "  Pin devices:  LLAMACPP_DEVICES=Vulkan0"
    echo "  Or skip:      LLAMACPP_GPU_AUTO=0"
    if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
      echo "  On WSL, prefer the OpenVINO backend instead of Vulkan:"
      echo "    LLAMACPP_BACKEND=openvino ./deploy-llamacpp.sh up <name>"
    fi
    exit 1
  fi
else
  echo "==> GPU auto-detect disabled; using llama-server defaults (single GPU)."
fi
[ -z "$RESOLVED_COUNT" ] && RESOLVED_COUNT=1

# Split mode / tensor split are Vulkan-only (the OpenVINO backend keeps the
# none/"" defaults set above and passes no GPU-split flags to llama-server).
if [ "$LLAMACPP_BACKEND" = vulkan ]; then
  # Split mode: auto -> layer for 2+ devices, none for 1.
  if [ "$LLAMACPP_SPLIT_MODE" = "auto" ]; then
    if [ "$RESOLVED_COUNT" -ge 2 ]; then SPLIT_MODE="layer"; else SPLIT_MODE="none"; fi
  else
    SPLIT_MODE="$LLAMACPP_SPLIT_MODE"
  fi

  # Tensor split: auto -> equal 1,1,... across devices (only meaningful for 2+).
  if [ "$LLAMACPP_TENSOR_SPLIT" = "auto" ]; then
    if [ "$RESOLVED_COUNT" -ge 2 ]; then
      TENSOR_SPLIT="$(yes 1 2>/dev/null | head -n "$RESOLVED_COUNT" | paste -sd, -)"
    else
      TENSOR_SPLIT=""
    fi
  else
    TENSOR_SPLIT="$LLAMACPP_TENSOR_SPLIT"
  fi
fi

SERVER_ARGS=(
  -m "$MODEL_GGUF_CONTAINER"
  --host 0.0.0.0
  --port "$CONTAINER_PORT"
  -c "$LLAMACPP_CTX"
  -ngl "$LLAMACPP_N_GPU_LAYERS"
  --alias "$LLAMACPP_MODEL_NAME"
)
# GPU-split flags are Vulkan-only; the OpenVINO backend passes none of them.
if [ "$LLAMACPP_BACKEND" = vulkan ]; then
  [ -n "$RESOLVED_DEVICES" ] && SERVER_ARGS+=(--device "$RESOLVED_DEVICES")
  # Emit --split-mode when it is meaningful: multi-GPU, or an explicit choice, or
  # a single pinned device (matches the documented single-GPU 'none' form).
  if [ "$RESOLVED_COUNT" -ge 2 ] || [ "$LLAMACPP_SPLIT_MODE" != "auto" ] || [ -n "$RESOLVED_DEVICES" ]; then
    SERVER_ARGS+=(--split-mode "$SPLIT_MODE")
  fi
  [ -n "$TENSOR_SPLIT" ] && SERVER_ARGS+=(--tensor-split "$TENSOR_SPLIT")
  [ "$LLAMACPP_MAIN_GPU" != "0" ] && SERVER_ARGS+=(--main-gpu "$LLAMACPP_MAIN_GPU")
fi

ENV_ARGS=()
[ -n "${VK_ICD_FILENAMES:-}" ] && ENV_ARGS+=(-e "VK_ICD_FILENAMES=$VK_ICD_FILENAMES")
[ -n "${GGML_VK_VISIBLE_DEVICES:-}" ] && ENV_ARGS+=(-e "GGML_VK_VISIBLE_DEVICES=$GGML_VK_VISIBLE_DEVICES")

# Device + WSL GPU (same policy as start-ovms.sh): map /dev/dri only if present;
# under WSL2 map /dev/dxg + /usr/lib/wsl. Fresh WSL often has dxg without dri —
# requiring /dev/dri breaks docker run. Opt out with LLAMACPP_WSL_GPU=0.
DEVICE_OPTS=()
WSL_GPU_OPTS=()
_is_wsl=0
grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null && _is_wsl=1
if [ -e /dev/dri ]; then
  DEVICE_OPTS+=(--device /dev/dri)
elif [ "$_is_wsl" -eq 0 ]; then
  echo "ERROR: /dev/dri is missing; llama.cpp GPU needs an Intel DRM device" >&2
  exit 1
fi
if [ "${LLAMACPP_WSL_GPU:-auto}" != "0" ] && [ "$_is_wsl" -eq 1 ] && [ -e /dev/dxg ]; then
  DEVICE_OPTS+=(--device /dev/dxg)
  if [ -d /usr/lib/wsl ]; then
    WSL_GPU_OPTS=(-v /usr/lib/wsl:/usr/lib/wsl:ro -e LD_LIBRARY_PATH=/usr/lib/wsl/lib)
    echo "    WSL detected: mapping /dev/dxg + /usr/lib/wsl for GPU"
  fi
fi

# Cap crash-loop dumps on WSL (same rationale as start-ovms.sh); bare metal keeps
# unless-stopped.
LLAMACPP_RESTART_POLICY="unless-stopped"
if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
  LLAMACPP_RESTART_POLICY="on-failure:2"
  echo "    WSL detected: using --restart $LLAMACPP_RESTART_POLICY"
fi

echo "==> Start container ($IMAGE)"
echo "    Backend: $LLAMACPP_BACKEND"
echo "    Served name: $LLAMACPP_MODEL_NAME"
echo "    GPU layers (-ngl): $LLAMACPP_N_GPU_LAYERS, context: $LLAMACPP_CTX"
if [ "$LLAMACPP_BACKEND" = vulkan ]; then
  echo "    GPU: devices=${RESOLVED_DEVICES:-default} split=${SPLIT_MODE} tensor-split=${TENSOR_SPLIT:-none} (count=${RESOLVED_COUNT})"
fi

set -x
docker run -d --name "$CONTAINER_NAME" --restart "$LLAMACPP_RESTART_POLICY" \
  --pull=never \
  "${DOCKER_NETWORK_OPTS[@]}" \
  --user "$LLAMACPP_RUN_USER" \
  "${LLAMACPP_GROUP_OPTS[@]}" \
  "${DEVICE_OPTS[@]}" \
  "${WSL_GPU_OPTS[@]}" \
  "${ENV_ARGS[@]}" \
  -p "127.0.0.1:${HOST_PORT}:${CONTAINER_PORT}" \
  -v "$LLAMACPP_MODEL_CACHE_ROOT:/models:ro" \
  "$IMAGE" \
  "${SERVER_ARGS[@]}" \
  ${LLAMACPP_EXTRA_ARGS:-}
set +x

sleep 5
started_state="$(container_state user "$CONTAINER_NAME")"
if [ "$started_state" != running ] && [ "$started_state" != created ]; then
  echo ""
  echo "ERROR: '$CONTAINER_NAME' is not running (state: $started_state). Last log lines:"
  docker logs --tail 40 "$CONTAINER_NAME" 2>&1 | sed 's/^/    /' || true
  exit 1
fi

echo ""
echo "Done. $CONTAINER_NAME is starting (OpenAI-compatible API on port $HOST_PORT)."
echo "Logs:  docker logs -f $CONTAINER_NAME"
echo "Ready: ./deploy-llamacpp.sh status   # wait for ready(200)"
echo "Chat:  no_proxy=127.0.0.1 curl -s http://127.0.0.1:${HOST_PORT}/v1/chat/completions \\"
echo "         -H 'Content-Type: application/json' \\"
echo "         -d '{\"model\":\"${LLAMACPP_MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":64}'"
