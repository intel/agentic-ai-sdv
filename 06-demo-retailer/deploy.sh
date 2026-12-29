#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

# deploy.sh — EdgeMart demo lifecycle (a single all-in-one container +
# ephemeral SQLite).
#
# No compose, no Postgres, no MQTT: one image runs the Express web server as its
# main process, and the sales MCP server runs in the same container (Hermes
# reaches it via `<runtime> exec`). Every `up` recreates the container from a
# clean, re-seeded DB, so repeated runs on the same host never collide with
# stale state. Root install.sh demo up/down delegates here; the CLI shape is
# kept stable (up/down/status/logs/mcp/gateway) because install.sh depends on it.
#
# Usage:
#   ./deploy.sh                     show status + usage
#   ./deploy.sh up [ARGS]           prep .env + build image + (re)create container + register MCP
#   ./deploy.sh down                stop + remove the container
#   ./deploy.sh status              container + health
#   ./deploy.sh logs                follow container logs
#   ./deploy.sh mcp                 register EdgeMart MCP tools + reload gateway
#   ./deploy.sh gateway <up|stop|status>  manage the Hermes gateway
#
# Environment:
#   REBUILD_DEMO=Y               Force image rebuild even when one exists
#   INSTALL_DEMO_REBUILD=1       Alias for REBUILD_DEMO
#   EDGEMART_IMAGE               Image tag (default edgemart:local)
#   EDGEMART_CONTAINER_NAME      Container name (default edgemart)
#   EDGEMART_CONTAINER_RUNTIME   Force docker|podman (default: auto-detect)
#   PORT                         Server port (default 3000; also read from .env)
#   DRY_RUN=1                    Preview actions (used by root install.sh -n)
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/stack-common.sh
source "$DIR/lib/stack-common.sh"

IMAGE="${EDGEMART_IMAGE:-edgemart:local}"
CONTAINER="${EDGEMART_CONTAINER_NAME:-edgemart}"

_log_dry() {
    [[ "${DRY_RUN:-0}" == "1" ]] || return 1
    echo "==> [dry-run] $*"
    return 0
}

RUNTIME=""
_runtime() {
    [[ -n "$RUNTIME" ]] && { echo "$RUNTIME"; return 0; }
    RUNTIME="$(container_runtime)" || { log_error "no container runtime found — install docker or podman"; return 1; }
    echo "$RUNTIME"
}

_server_port() {
    local port
    port="$(sed -n 's/^PORT=//p' "$DIR/.env" 2>/dev/null | head -n1)"
    echo "${PORT:-${port:-3000}}"
}

_container_running() {
    local rt; rt="$(_runtime)" || return 1
    [[ "$("$rt" inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" == "true" ]]
}

_server_healthy() {
    local port; port="$(_server_port)"
    [[ "$(no_proxy=127.0.0.1,localhost curl -fsS --max-time 3 -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:${port}/api/health" 2>/dev/null || echo 000)" == "200" ]]
}

_image_exists() {
    local rt; rt="$(_runtime)" || return 1
    "$rt" image inspect "$IMAGE" >/dev/null 2>&1
}

_build_image() {
    local rt; rt="$(_runtime)"
    local args=(build -t "$IMAGE")
    # Forward any host proxy into the build (npm/apt need it); scoped to build.
    [[ -n "${HTTP_PROXY:-${http_proxy:-}}" ]]   && args+=(--build-arg "HTTP_PROXY=${HTTP_PROXY:-$http_proxy}")
    [[ -n "${HTTPS_PROXY:-${https_proxy:-}}" ]] && args+=(--build-arg "HTTPS_PROXY=${HTTPS_PROXY:-$https_proxy}")
    [[ -n "${NO_PROXY:-${no_proxy:-}}" ]]       && args+=(--build-arg "NO_PROXY=${NO_PROXY:-$no_proxy}")
    args+=("$DIR")
    log_info "Building EdgeMart image ($IMAGE) with $rt ..."
    ( cd "$DIR" && "$rt" "${args[@]}" )
}

cmd_up() {
    if _log_dry "would prep .env, build the image, (re)create the container and register MCP tools"; then
        return 0
    fi

    ensure_demo_env

    if demo_rebuild_requested || ! _image_exists; then
        _build_image || return 1
    else
        log_info "Image $IMAGE present — reusing it (set REBUILD_DEMO=Y to rebuild)"
    fi

    local rt; rt="$(_runtime)" || return 1
    local port key gw
    port="$(_server_port)"
    key="$(sed -n 's/^HERMES_API_KEY=//p' "$DIR/.env" 2>/dev/null | head -n1)"
    gw="$(sed -n 's/^HERMES_GATEWAY_URL=//p' "$DIR/.env" 2>/dev/null | head -n1)"
    gw="${gw:-http://127.0.0.1:${GATEWAY_PORT}}"

    # Recreate from scratch every time — the point of the container is a clean,
    # conflict-free run on a host that has run the demo before.
    log_info "Recreating container '$CONTAINER' (ephemeral, re-seeded DB) ..."
    "$rt" rm -f "$CONTAINER" >/dev/null 2>&1 || true
    # Host networking (no bridge/port-publish): matches the loopback-only posture
    # and avoids WSL nft bridge failures; reaches the gateway on 127.0.0.1.
    "$rt" run -d --name "$CONTAINER" --network host \
        -e PORT="$port" -e HOST=127.0.0.1 \
        -e HERMES_API_KEY="$key" -e HERMES_GATEWAY_URL="$gw" \
        "$IMAGE" >/dev/null

    local elapsed=0
    while [[ "$elapsed" -lt 20 ]]; do
        _server_healthy && { log_info "EdgeMart container healthy (http://127.0.0.1:${port})"; break; }
        _container_running || { log_error "container exited during startup — see: $rt logs $CONTAINER"; return 1; }
        sleep 1; elapsed=$((elapsed + 1))
    done
    if ! _server_healthy; then
        log_error "EdgeMart server did not become healthy — see: $rt logs $CONTAINER"
        return 1
    fi

    # Container is up, so the gateway can exec the MCP server into it.
    mcp_register_and_reload || echo "==> WARN: MCP registration/gateway reload failed — the POS UI still works" >&2
}

cmd_down() {
    if _log_dry "would stop and remove the EdgeMart container"; then
        return 0
    fi
    local rt; rt="$(_runtime)" || return 0
    if "$rt" inspect "$CONTAINER" >/dev/null 2>&1; then
        log_info "Removing container '$CONTAINER'"
        "$rt" rm -f "$CONTAINER" >/dev/null 2>&1 || true
    else
        log_info "EdgeMart container not present"
    fi
}

cmd_status() {
    local port; port="$(_server_port)"
    echo "==> EdgeMart container status:"
    if _container_running; then
        echo "    container: running ($CONTAINER)"
    else
        echo "    container: not running ($CONTAINER)"
    fi
    if _server_healthy; then
        echo "    health:    healthy (http://127.0.0.1:${port}/api/health)"
    else
        echo "    health:    not healthy (HTTP $(no_proxy=127.0.0.1,localhost curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/api/health" 2>/dev/null || echo 000))" >&2
    fi
}

cmd_logs() {
    local rt; rt="$(_runtime)" || return 1
    "$rt" logs -f "$CONTAINER"
}

# mcp — register EdgeMart MCP tools + (re)load the gateway. Needs the container
# running so the gateway can exec into it.
cmd_mcp() {
    ensure_demo_env
    _container_running || log_warn "EdgeMart container is not running — MCP tools will fail until './deploy.sh up'"
    mcp_register_and_reload
}

cmd_gateway() {
    local action="${1:-status}"
    case "$action" in
        up) gateway_up ;;
        stop) gateway_stop ;;
        status)
            if gateway_ready; then
                echo "==> Hermes gateway: healthy (port ${GATEWAY_PORT})"
            else
                echo "==> Hermes gateway: not reachable on port ${GATEWAY_PORT}" >&2
                return 1
            fi
            ;;
        *) echo "Unknown gateway action: $action (up|stop|status)" >&2; return 2 ;;
    esac
}

usage() {
    cat <<EOF
deploy.sh — EdgeMart demo (all-in-one container + SQLite)

Usage:
  ./deploy.sh                   show status + usage
  ./deploy.sh up [ARGS]         prep .env + build image + (re)create container + register MCP
  ./deploy.sh down              stop + remove the container
  ./deploy.sh status            container + health
  ./deploy.sh logs              follow container logs
  ./deploy.sh mcp               register EdgeMart MCP tools + reload gateway
  ./deploy.sh gateway <up|stop|status>   manage the Hermes gateway

Environment:
  REBUILD_DEMO=Y               Force image rebuild
  EDGEMART_IMAGE               Image tag (default edgemart:local)
  EDGEMART_CONTAINER_NAME      Container name (default edgemart)
  EDGEMART_CONTAINER_RUNTIME   Force docker|podman (default: auto-detect)
  PORT                         Server port (default 3000)

From repo root: ./install.sh demo up  (also runs agent/MCP/gateway setup)
EOF
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
    ""|help|-h|--help)
        usage
        echo
        cmd_status || true
        ;;
    up) cmd_up "$@" ;;
    down) cmd_down "$@" ;;
    status) cmd_status ;;
    logs) cmd_logs "$@" ;;
    mcp) cmd_mcp ;;
    gateway) cmd_gateway "$@" ;;
    *) echo "Unknown command: $sub (try ./deploy.sh --help)" >&2; exit 2 ;;
esac
