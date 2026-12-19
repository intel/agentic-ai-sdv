#!/bin/bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

# OpenVINO Model Server (Intel GPU) — serve a PRE-CONVERTED OpenVINO IR model
# with docker.io/openvino/model_server. OVMS counterpart of start.sh.
#
# Unlike the vLLM path, weights are NOT quantized at load time: OVMS_MODEL_ID
# points at an already-INT4/INT8 OpenVINO IR repo (e.g. from the Hugging Face
# OpenVINO/ collection), so there is no online-quant memory spike — the class of
# big model that OOMs on vLLM's single-GPU online quantization can load here.
#
# The IR is pulled ONCE into a persistent repository cache, then served offline.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"

IMAGE="${OVMS_IMAGE:-docker.io/openvino/model_server:2026.5.0-gpu}"
CONTAINER_NAME="${OVMS_CONTAINER_NAME:-ovms}"
HOST_PORT="${OVMS_PORT:-8000}"

# Container/port cleanup helpers shared with the vLLM scripts (handles the
# rootless vs rootful Podman split that causes "bind: address already in use").
# vllm-common.sh keys off CONTAINER_NAME / HOST_PORT, so export them first.
export CONTAINER_NAME HOST_PORT
# shellcheck source=vllm-common.sh
. "$DIR/vllm-common.sh"

# ./start-ovms.sh --force  → also kill a leaked runtime listener still holding the port.
# ./start-ovms.sh --pull-only → pull the IR into the cache (if missing) then exit,
#   without touching the container or port. Used by deploy-ovms.sh's "pull" subcommand.
FORCE_CLEANUP=0
PULL_ONLY=0
for arg in "$@"; do
  case "$arg" in
    -f|--force) FORCE_CLEANUP=1 ;;
    --pull-only) PULL_ONLY=1 ;;
    -h|--help)
      echo "Usage: ./start-ovms.sh [--force] [--pull-only]"
      echo "  --force      free a stuck port $HOST_PORT before starting"
      echo "  --pull-only  pull the OpenVINO IR into the cache, then exit (no serve)"
      echo "Tuning is via env vars — see README.md 'OpenVINO Model Server (OVMS)'."
      exit 0 ;;
    *) echo "Unknown option: $arg (try --help)" >&2; exit 2 ;;
  esac
done

# Pre-converted OpenVINO IR source. MUST be an IR repo (contains openvino_model.xml
# /.bin + tokenizer). Default is the 35B MoE; override, e.g.:
#   OVMS_MODEL_ID=OpenVINO/Qwen2.5-7B-Instruct-int4-ov ./start-ovms.sh
OVMS_MODEL_ID="${OVMS_MODEL_ID:-OpenVINO/Qwen3.6-35B-A3B-int4-ov}"
# Served model name (the "model" field clients send). Defaults to the repo's last
# path segment, matching how start.sh derives --served-model-name.
OVMS_MODEL_NAME="${OVMS_MODEL_NAME:-$(basename "$OVMS_MODEL_ID")}"
OVMS_TARGET_DEVICE="${OVMS_TARGET_DEVICE:-GPU}"
OVMS_TASK="${OVMS_TASK:-text_generation}"

# Optional text_generation tuning — passed straight to OVMS when set (unset =
# OVMS default). tool/reasoning parsers enable OpenAI tool-calling / reasoning
# for models that support them (e.g. Qwen3: qwen3coder / qwen3).
OVMS_TOOL_PARSER="${OVMS_TOOL_PARSER:-}"
OVMS_REASONING_PARSER="${OVMS_REASONING_PARSER:-}"
# When true/1/yes, pass --enable_tool_guided_generation true (requires a tool
# parser). Helps smaller models (e.g. Phi-4-mini) emit parseable tool calls
# instead of free-text "I'll call …" replies Hermes cannot execute.
OVMS_ENABLE_TOOL_GUIDED_GENERATION="${OVMS_ENABLE_TOOL_GUIDED_GENERATION:-}"
OVMS_MAX_NUM_BATCHED_TOKENS="${OVMS_MAX_NUM_BATCHED_TOKENS:-}"
OVMS_MAX_NUM_SEQS="${OVMS_MAX_NUM_SEQS:-}"
OVMS_CACHE_SIZE="${OVMS_CACHE_SIZE:-}"

# WSL-only GPU fix. Under WSL the Intel GPU driver caps a SINGLE memory-object
# allocation at 1 GB; OVMS LLM/VLM inference needs larger buffers (e.g. 2 GB) and
# aborts with "exceed_allocatable_mem_size" at the first request. The OpenVINO
# hint GPU_ENABLE_LARGE_ALLOCATIONS lifts that cap. Bare metal's cap is high, so
# this is injected ONLY on WSL and never changes the bare-metal command.
#   auto (default) -> inject {"GPU_ENABLE_LARGE_ALLOCATIONS":true} when WSL + GPU
#   1/true/yes/on  -> always inject
#   0/off/no       -> never inject
# If you pass your own --plugin_config via OVMS_EXTRA_ARGS, set this to 0 and add
# the hint yourself (we won't inject a second --plugin_config).
OVMS_GPU_LARGE_ALLOCATIONS="${OVMS_GPU_LARGE_ALLOCATIONS:-auto}"

# Model repository cache (OVMS analog of HF_MODEL_CACHE_ROOT). `ovms --pull`
# downloads to <repo>/<source_model> (keeping the HF org prefix, e.g.
# OpenVINO/Qwen2.5-7B-Instruct-int4-ov) and writes the generated MediaPipe
# serving graph (graph.pbtxt) alongside the IR there.
OVMS_MODEL_REPO_ROOT="${OVMS_MODEL_REPO_ROOT:-$HOME/models/ovms}"
MODEL_REPO_DIR="$OVMS_MODEL_REPO_ROOT/$OVMS_MODEL_ID"
MODEL_IN_CONTAINER="/models/$OVMS_MODEL_ID"

echo "==> Ensure OVMS image is available: $IMAGE"
if [ -f "$DIR/openvino-model-server.tar" ]; then
  echo "    Loading from local tarball openvino-model-server.tar"
  docker load -i "$DIR/openvino-model-server.tar"
elif ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "    No tarball and image not local; pulling from registry..."
  if ! docker pull "$IMAGE"; then
    echo "ERROR: Could not pull '$IMAGE' from the registry."
    echo "If this host is offline, provide the image instead:"
    echo "  place openvino-model-server.tar in $DIR, or: docker load -i <your-export.tar>"
    exit 1
  fi
fi
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "ERROR: Container image not found locally after load/pull: $IMAGE"
  echo "Place openvino-model-server.tar in $DIR and run again, or: docker load -i <your-export.tar>"
  exit 1
fi

echo "==> OpenVINO IR model repository: $MODEL_REPO_DIR"
mkdir -p "$OVMS_MODEL_REPO_ROOT"

# Pull needs write access to the repository root and model directory.
if [ ! -w "$OVMS_MODEL_REPO_ROOT" ]; then
  echo "ERROR: Model repository root is not writable: $OVMS_MODEL_REPO_ROOT"
  echo "Hint: set a writable path, for example:"
  echo "  OVMS_MODEL_REPO_ROOT=$HOME/models/ovms ./start-ovms.sh"
  exit 1
fi
if [ -e "$MODEL_REPO_DIR" ] && [ ! -w "$MODEL_REPO_DIR" ]; then
  echo "ERROR: Model repo dir is not writable: $MODEL_REPO_DIR"
  echo "This usually happens when an earlier run created root-owned files."
  echo "Fix options:"
  echo "  1) Use a new writable repo root:"
  echo "     OVMS_MODEL_REPO_ROOT=$HOME/models/ovms ./start-ovms.sh"
  echo "  2) Or repair ownership on the old repo path, then retry."
  exit 1
fi
resolve_docker_network_opts

# "Pulled once" guard: consider the model cached when the OpenVINO IR weights are
# on disk. (OVMS (re)generates the serving graph.pbtxt itself at serve time from
# --source_model + --task, so its presence is not required here.)
model_cached() {
  [ -d "$MODEL_REPO_DIR" ] || return 1
  # Any OpenVINO IR .xml at the model root or a version subdir. Covers single-file
  # models (openvino_model.xml) and multimodal splits (openvino_language_model.xml
  # plus vision embeddings, as in the Qwen3.6 MoE VLM).
  compgen -G "$MODEL_REPO_DIR"/openvino_*.xml >/dev/null 2>&1 && return 0
  compgen -G "$MODEL_REPO_DIR"/*/openvino_*.xml >/dev/null 2>&1 && return 0
  return 1
}

# Container user + device group, runtime-aware so the container can BOTH write to
# the bind-mounted repo AND reach /dev/dri:
#   * rootless Podman: container UID 0 maps to the host user that owns the mount,
#     so run as 0:0 and keep host groups (render) via keep-groups. Running as the
#     literal host uid here would map to an unprivileged subuid -> "Permission denied".
#   * rootful Docker: run as the real host uid:gid (owns the mount) and add the
#     render GID explicitly. Matches the proven manual `docker run` invocation.
if docker info --format '{{.Host.Security.Rootless}}' 2>/dev/null | grep -q true; then
  OVMS_RUN_USER="0:0"
  OVMS_GROUP_OPTS=(--group-add keep-groups)
else
  OVMS_RUN_USER="$(id -u):$(id -g)"
  _render_gid="$(stat -c '%g' /dev/dri/render* 2>/dev/null | head -n 1)"
  OVMS_GROUP_OPTS=()
  [ -n "$_render_gid" ] && OVMS_GROUP_OPTS=(--group-add "$_render_gid")
fi

if model_cached; then
  echo "    IR present, skipping pull."
else
  echo "    Not cached yet. Pulling pre-converted OpenVINO IR (first run only)..."
  echo "    Source: $OVMS_MODEL_ID  ->  $MODEL_REPO_DIR"
  # `ovms --pull` downloads the model repo into <model_repository_path>/<source_model>.
  # For an already-converted *-ov repo this is a plain download (no conversion runs).
  docker run --rm --pull=never \
    "${DOCKER_NETWORK_OPTS[@]}" \
    --user "$OVMS_RUN_USER" \
    -v "$OVMS_MODEL_REPO_ROOT:/models:rw" \
    -e HF_TOKEN \
    -e HUGGING_FACE_HUB_TOKEN="${HF_TOKEN:-}" \
    "$IMAGE" \
    --pull \
    --source_model "$OVMS_MODEL_ID" \
    --model_repository_path /models \
    --task "$OVMS_TASK" \
    --target_device "$OVMS_TARGET_DEVICE"
  if ! model_cached; then
    echo "ERROR: pull finished but no OpenVINO IR (openvino_*.xml) found under $MODEL_REPO_DIR"
    echo "  Confirm OVMS_MODEL_ID is a pre-converted OpenVINO IR repo (a *-ov repo)."
    exit 1
  fi
  touch "$MODEL_REPO_DIR/.pull-complete"
  echo "    Pull complete."
fi

# --pull-only: cache is ready; stop here without touching the container or port.
if [ "$PULL_ONLY" = 1 ]; then
  echo "==> Pull-only: IR is cached at $MODEL_REPO_DIR (not serving)."
  exit 0
fi

echo "==> Start container ($IMAGE) with $MODEL_IN_CONTAINER"
echo "    Device: OpenVINO target=${OVMS_TARGET_DEVICE}, task=${OVMS_TASK}, model=${OVMS_MODEL_NAME}"
echo "==> Preflight: clear old '$CONTAINER_NAME' and free port $HOST_PORT"
remove_vllm_container || true
if ! wait_for_port_free; then
  report_port_holder
  if [ "$FORCE_CLEANUP" = 1 ] && kill_port_holder && wait_for_port_free; then
    echo "    port $HOST_PORT freed (forced)"
  else
    echo ""
    echo "ERROR: port $HOST_PORT is occupied; the container would fail to bind."
    echo "Fix options:"
    echo "  1) Free it:          ./stop-ovms.sh --force     (or: sudo ./stop-ovms.sh --force)"
    echo "  2) Use another port: OVMS_PORT=8101 ./start-ovms.sh"
    echo "  3) Retry with force: ./start-ovms.sh --force"
    exit 1
  fi
fi

# GPU passthrough. Bare metal: /dev/dri. WSL2: compute is /dev/dxg + /usr/lib/wsl
# (libdxcore); /dev/dri is optional and often absent on fresh WSL — do NOT require
# it or `docker run --device /dev/dri` fails with "stat /dev/dri: no such file".
# Disable WSL GPU mapping with OVMS_WSL_GPU=0 if it misbehaves.
DEVICE_OPTS=()
WSL_GPU_OPTS=()
if [ "$OVMS_TARGET_DEVICE" != "CPU" ]; then
  _is_wsl=0
  grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null && _is_wsl=1
  if [ -e /dev/dri ]; then
    DEVICE_OPTS+=(--device /dev/dri)
  elif [ "$_is_wsl" -eq 0 ]; then
    echo "ERROR: /dev/dri is missing; OVMS GPU target needs an Intel DRM device" >&2
    exit 1
  fi
  if [ "${OVMS_WSL_GPU:-auto}" != "0" ] && [ "$_is_wsl" -eq 1 ] && [ -e /dev/dxg ]; then
    DEVICE_OPTS+=(--device /dev/dxg)
    if [ -d /usr/lib/wsl ]; then
      WSL_GPU_OPTS=(-v /usr/lib/wsl:/usr/lib/wsl:ro -e LD_LIBRARY_PATH=/usr/lib/wsl/lib)
      if [ -e /dev/dri ]; then
        echo "    WSL detected: mapping /dev/dxg + /dev/dri + /usr/lib/wsl for Intel GPU compute"
      else
        echo "    WSL detected: mapping /dev/dxg + /usr/lib/wsl (no /dev/dri — OK on this host)"
      fi
    fi
  elif [ "$_is_wsl" -eq 1 ] && [ ! -e /dev/dxg ]; then
    echo "ERROR: WSL GPU requested but /dev/dxg is missing; update Windows Intel Graphics driver and run: wsl --update && wsl --shutdown" >&2
    exit 1
  fi
fi

# Optional text_generation args, only added when the knob is set.
GEN_ARGS=()
[ -n "$OVMS_TOOL_PARSER" ]          && GEN_ARGS+=(--tool_parser "$OVMS_TOOL_PARSER")
[ -n "$OVMS_REASONING_PARSER" ]     && GEN_ARGS+=(--reasoning_parser "$OVMS_REASONING_PARSER")
case "${OVMS_ENABLE_TOOL_GUIDED_GENERATION,,}" in
  1|true|yes|on)
    if [ -z "$OVMS_TOOL_PARSER" ]; then
      echo "ERROR: OVMS_ENABLE_TOOL_GUIDED_GENERATION requires OVMS_TOOL_PARSER" >&2
      exit 1
    fi
    GEN_ARGS+=(--enable_tool_guided_generation true)
    ;;
esac
[ -n "$OVMS_MAX_NUM_BATCHED_TOKENS" ] && GEN_ARGS+=(--max_num_batched_tokens "$OVMS_MAX_NUM_BATCHED_TOKENS")
[ -n "$OVMS_MAX_NUM_SEQS" ]         && GEN_ARGS+=(--max_num_seqs "$OVMS_MAX_NUM_SEQS")
[ -n "$OVMS_CACHE_SIZE" ]           && GEN_ARGS+=(--cache_size "$OVMS_CACHE_SIZE")

# WSL-only: lift the 1 GB single-allocation cap (see OVMS_GPU_LARGE_ALLOCATIONS).
# Gated so the bare-metal serve command is byte-for-byte unchanged.
_inject_large_alloc=0
case "${OVMS_GPU_LARGE_ALLOCATIONS,,}" in
  1|true|yes|on) _inject_large_alloc=1 ;;
  auto)
    if [ "$OVMS_TARGET_DEVICE" != "CPU" ] \
       && grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
      _inject_large_alloc=1
    fi ;;
esac
if [ "$_inject_large_alloc" = 1 ]; then
  if printf '%s' "${OVMS_EXTRA_ARGS:-}" | grep -q -- '--plugin_config'; then
    echo "    WSL: OVMS_EXTRA_ARGS already sets --plugin_config; NOT injecting GPU_ENABLE_LARGE_ALLOCATIONS (add it there yourself)"
  else
    GEN_ARGS+=(--plugin_config '{"GPU_ENABLE_LARGE_ALLOCATIONS":true}')
    echo "    WSL: injecting --plugin_config {\"GPU_ENABLE_LARGE_ALLOCATIONS\":true} (lifts the WSL iGPU 1 GB single-alloc cap)"
  fi
fi

# Restart policy: bare metal keeps unless-stopped. Under WSL, a segfaulting
# model (e.g. multimodal VLM under Hermes load) previously crash-looped and
# each WSL process dump was 3–4 GB — 8 restarts filled ~28 GB. Cap restarts on
# WSL so one bad model can't balloon the disk. Detection is false on bare metal.
OVMS_RESTART_POLICY="unless-stopped"
if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
  OVMS_RESTART_POLICY="on-failure:2"
  echo "    WSL detected: using --restart $OVMS_RESTART_POLICY (caps crash-loop dumps)"
fi

# Serve directly from the model repo with --source_model + --task (the proven
# single-command form): OVMS builds the pipeline graph in memory and serves it.
# Mount :rw because OVMS may (re)write graph.pbtxt in the model dir at startup.
echo "==> Running docker command (expanded):"
set -x
docker run -d --name "$CONTAINER_NAME" --restart "$OVMS_RESTART_POLICY" \
  --pull=never \
  "${DOCKER_NETWORK_OPTS[@]}" \
  --user "$OVMS_RUN_USER" \
  "${OVMS_GROUP_OPTS[@]}" \
  "${DEVICE_OPTS[@]}" \
  "${WSL_GPU_OPTS[@]}" \
  -p "127.0.0.1:${HOST_PORT}:8000" \
  -v "$OVMS_MODEL_REPO_ROOT:/models:rw" \
  "$IMAGE" \
  --source_model "$OVMS_MODEL_ID" \
  --model_repository_path /models \
  --task "$OVMS_TASK" \
  --rest_port 8000 \
  --target_device "$OVMS_TARGET_DEVICE" \
  "${GEN_ARGS[@]}" \
  ${OVMS_EXTRA_ARGS:-}
set +x

# Catch the common "docker run succeeded, container died seconds later" case
# (bad flag, unsupported model, device init failure) instead of leaving the user
# to discover it later.
sleep 5
started_state="$(container_state user "$CONTAINER_NAME")"
if [ "$started_state" != running ] && [ "$started_state" != created ]; then
  echo ""
  echo "ERROR: '$CONTAINER_NAME' is not running (state: $started_state). Last log lines:"
  docker logs --tail 30 "$CONTAINER_NAME" 2>&1 | sed 's/^/    /' || true
  exit 1
fi

echo ""
echo "Done. $CONTAINER_NAME is starting (OpenAI-compatible API on port $HOST_PORT)."
echo "Model load takes a while on first serve; the API is not ready until the model reports AVAILABLE."
echo "Logs:  docker logs -f $CONTAINER_NAME"
echo "Ready: no_proxy=127.0.0.1 curl -s http://127.0.0.1:${HOST_PORT}/v1/config   # served name shown here"
echo "Chat:  no_proxy=127.0.0.1 curl -s http://127.0.0.1:${HOST_PORT}/v3/chat/completions \\"
echo "         -H 'Content-Type: application/json' \\"
echo "         -d '{\"model\":\"${OVMS_MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":64}'"
