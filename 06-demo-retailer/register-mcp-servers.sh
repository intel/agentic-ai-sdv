#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

#
# register-mcp-servers.sh — register/enable/reconcile the EdgeMart sales MCP
# server with the Hermes gateway (persisted into ~/.hermes/config.yaml).
#
# The demo runs as a single container; the MCP server lives inside it. Hermes
# spawns the bridge script (server/mcp-stdio.sh), which execs the MCP server
# into the running container over stdio. So the registered command is the
# bridge, not node — no host Node.js required.
#
# Exit codes (so install.sh/deploy.sh can decide whether to restart the gateway):
#   0  a change was made (gateway restart needed)
#   3  no change (already registered and up to date)
#   other  error
#
# Config via environment (all optional except hermes/yq/jq on PATH):
#   HERMES_CONFIG                ~/.hermes/config.yaml
#   MCP_STDIO_SH                 <dir>/server/mcp-stdio.sh
#   EDGEMART_CONTAINER_NAME      container name the bridge execs into (default edgemart)
#   EDGEMART_CONTAINER_RUNTIME   docker|podman (default: auto-detect)
#
# Flags:
#   -n, --dry-run   print what would happen; change nothing (exits 3)

set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

HERMES_CONFIG="${HERMES_CONFIG:-$HOME/.hermes/config.yaml}"
MCP_STDIO_SH="${MCP_STDIO_SH:-$DEMO_DIR/server/mcp-stdio.sh}"
MCP_CONFIG_SH="${MCP_CONFIG_SH:-$DEMO_DIR/mcp-config.sh}"
CONTAINER_NAME="${EDGEMART_CONTAINER_NAME:-edgemart}"

DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        -n|--dry-run) DRY_RUN=1 ;;
        *) echo "register-mcp-servers.sh: unknown arg: $arg" >&2; exit 2 ;;
    esac
done

log_info()  { echo "[register-mcp] $*"; }
log_error() { echo "[register-mcp] ERROR: $*" >&2; }

# Detect the container runtime the bridge should use (docker, possibly a
# podman-docker shim, else podman).
detect_runtime() {
    if [[ -n "${EDGEMART_CONTAINER_RUNTIME:-}" ]]; then echo "$EDGEMART_CONTAINER_RUNTIME"; return 0; fi
    if command -v docker >/dev/null 2>&1; then echo docker; return 0; fi
    if command -v podman >/dev/null 2>&1; then echo podman; return 0; fi
    return 1
}

CHANGED=0

if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] would register/enable the edgemart-sales MCP server (container exec bridge)"
    exit 3
fi

command -v hermes >/dev/null 2>&1 || { log_error "hermes not on PATH — cannot register MCP servers"; exit 1; }
if ! command -v yq >/dev/null 2>&1; then
    log_error "yq not on PATH — re-run: ./install.sh agent setup   (or: sudo apt install yq)"
    exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
    log_error "jq not on PATH — install with: sudo apt install jq"
    exit 1
fi

runtime="$(detect_runtime)" || { log_error "no container runtime found — install docker or podman"; exit 1; }
bash_bin="$(command -v bash)"

if ! "$runtime" inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null | grep -qx true; then
    log_info "note: container '$CONTAINER_NAME' is not running yet — MCP tools will work once './deploy.sh up' has started it"
fi

# hermes_mcp_add <name> <cmd> <script> <env-kv...> — pipefail-safe registration.
# `yes Y | hermes ...` under pipefail would report failure once hermes exits and
# `yes` gets SIGPIPE, so toggle pipefail off just for this pipeline.
hermes_mcp_add() {
    local name="$1" cmd="$2" script="$3"; shift 3
    set +o pipefail
    yes Y | hermes mcp add "$name" --env "$@" --command "$cmd" --args "$script" >/dev/null 2>&1
    local rc=$?
    set -o pipefail
    return "$rc"
}

# register_one <name> <cmd> <script> <env-kv...> — reconcile one MCP server.
register_one() {
    local name="$1" cmd="$2" script="$3"; shift 3
    if hermes mcp list 2>/dev/null | grep -q "$name"; then
        if "$MCP_CONFIG_SH" enable "$HERMES_CONFIG" "$name"; then
            log_info "Enabled existing MCP server '$name'"
            CHANGED=1
        fi
        if "$MCP_CONFIG_SH" sync "$HERMES_CONFIG" "$name" "$cmd" "$script" "$@"; then
            log_info "MCP server '$name' re-pointed at $script"
            CHANGED=1
        else
            log_info "MCP server '$name' already registered and up to date — skipping"
        fi
    else
        if hermes_mcp_add "$name" "$cmd" "$script" "$@"; then
            log_info "Registered MCP server '$name'"
            CHANGED=1
        else
            log_error "Failed to register MCP server '$name'"
            return 1
        fi
    fi
}

register_one "edgemart-sales" "$bash_bin" "$MCP_STDIO_SH" \
    "EDGEMART_CONTAINER_RUNTIME=$runtime" "EDGEMART_CONTAINER_NAME=$CONTAINER_NAME" || exit 1

if [[ "$CHANGED" -eq 1 ]]; then
    exit 0
fi
exit 3
