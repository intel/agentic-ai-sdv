# stack-common.sh — shared EdgeMart helpers (sourced by deploy.sh and install.sh).
# shellcheck shell=bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

# Not executable on its own.
#
# Everything here assumes a real-user context: deploy.sh runs directly as the
# invoking user, and root install.sh reaches these helpers only through
# `as_real_user ... deploy.sh <subcommand>`, so $HOME is always the real user's.
#
# The demo is now a single Node/Express process + SQLite (no Docker/Postgres/
# compose/MQTT), so this file only owns: the Hermes API-server env, the gateway
# lifecycle, the EdgeMart .env, and MCP registration.

# Resolve the demo project root once, independent of the caller's CWD.
STACK_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

GATEWAY_PORT="${GATEWAY_PORT:-3001}"
HERMES_ENV="${HERMES_ENV:-$HOME/.hermes/.env}"
HERMES_CONFIG="${HERMES_CONFIG:-$HOME/.hermes/config.yaml}"

# Logging shim: install.sh defines richer log_* functions; when this file is
# sourced standalone by deploy.sh they are absent, so provide plain fallbacks.
if ! declare -F log_info >/dev/null 2>&1; then
    log_info()  { printf '==> %s\n' "$*"; }
    log_warn()  { printf 'WARN: %s\n' "$*" >&2; }
    log_error() { printf 'ERROR: %s\n' "$*" >&2; }
fi

# Generate a random secret for unattended setup on the mandated isolated test
# host. Hex output is safe in .env values and URLs. Arg = number of bytes.
_gen_secret() {
    local bytes="${1:-24}"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    else
        LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c "$((bytes * 2))" || true
        echo
    fi
}

stack_root() {
    cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd
}

# container_runtime — the CLI used to build/run the demo image. Prefers docker
# (which may be a podman-docker shim) and falls back to podman. Same convention
# the inference stack uses. Echoes the binary name; returns 1 if none found.
container_runtime() {
    if [[ -n "${EDGEMART_CONTAINER_RUNTIME:-}" ]]; then
        echo "$EDGEMART_CONTAINER_RUNTIME"; return 0
    fi
    if command -v docker >/dev/null 2>&1; then echo docker; return 0; fi
    if command -v podman >/dev/null 2>&1; then echo podman; return 0; fi
    return 1
}

# Truthy when REBUILD_DEMO or INSTALL_DEMO_REBUILD requests a forced restart.
demo_rebuild_requested() {
    local v="${REBUILD_DEMO:-${INSTALL_DEMO_REBUILD:-}}"
    case "$v" in
        [yY]|[yY][eE][sS]|1|[tT][rR][uU][eE]) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Hermes API server env (~/.hermes/.env) — enables the gateway HTTP API that
# everything here polls on $GATEWAY_PORT, and owns the shared API_SERVER_KEY.
# ---------------------------------------------------------------------------
_set_hermes_env_var() {  # <key> <value>
    if grep -qE "^$1=" "$HERMES_ENV" 2>/dev/null; then
        local replacement
        replacement="$(printf '%s' "$2" | sed 's/[\\&#]/\\&/g')"
        grep -qxF "$1=$2" "$HERMES_ENV" || { sed -i "s#^$1=.*#$1=$replacement#" "$HERMES_ENV"; HERMES_ENV_CHANGED=1; }
    else
        printf '%s=%s\n' "$1" "$2" >>"$HERMES_ENV"; HERMES_ENV_CHANGED=1
    fi
}

ensure_hermes_env() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        log_info "[dry-run] would ensure an API_SERVER_KEY (generating one if absent) and configure the API server in $HERMES_ENV"
        return 0
    fi
    HERMES_ENV_CHANGED=0
    mkdir -p "$(dirname "$HERMES_ENV")"
    local key=""
    if [[ -f "$HERMES_ENV" ]]; then
        key="$(sed -n 's/^API_SERVER_KEY=//p' "$HERMES_ENV" | head -n1)"
    fi
    if [[ -z "$key" ]]; then
        # Operator supplied no key — generate a random one for this isolated test
        # host so unattended `./install.sh` works out of the box. Pre-set your own
        # API_SERVER_KEY in $HERMES_ENV before setup to override.
        key="$(_gen_secret 24)"
        _set_hermes_env_var API_SERVER_KEY "$key"
        log_warn "No API_SERVER_KEY found — generated a random Hermes gateway key into $HERMES_ENV (plaintext, loopback-only test host)."
    fi
    _set_hermes_env_var API_SERVER_ENABLED true
    _set_hermes_env_var API_SERVER_HOST 127.0.0.1
    _set_hermes_env_var API_SERVER_PORT "$GATEWAY_PORT"
    if [[ "$HERMES_ENV_CHANGED" -eq 1 ]]; then
        log_info "Updated Hermes API server config in $HERMES_ENV"
        MCP_SERVERS_CHANGED=1
    fi
}

# ---------------------------------------------------------------------------
# EdgeMart .env — the server + register-mcp-servers.sh both read it.
# ---------------------------------------------------------------------------
_set_demo_env_var() {  # <key> <value>
    local env_file="$STACK_ROOT_DIR/.env"
    if grep -qE "^$1=" "$env_file" 2>/dev/null; then
        local replacement
        replacement="$(printf '%s' "$2" | sed 's/[\\&#]/\\&/g')"
        grep -qxF "$1=$2" "$env_file" || sed -i "s#^$1=.*#$1=$replacement#" "$env_file"
    else
        printf '%s=%s\n' "$1" "$2" >>"$env_file"
    fi
}

ensure_demo_env() {
    local env_file="$STACK_ROOT_DIR/.env" first_time=0
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        log_info "[dry-run] would sync the Hermes key + gateway URL into $env_file"
        return 0
    fi
    ensure_hermes_env || return 1
    if [[ ! -f "$env_file" ]]; then
        first_time=1
        touch "$env_file"
    fi
    # Server port + gateway URL (loopback). PORT defaults to 3000 if unset.
    grep -q '^PORT=' "$env_file" 2>/dev/null || _set_demo_env_var PORT 3000
    _set_demo_env_var HERMES_GATEWAY_URL "http://127.0.0.1:${GATEWAY_PORT}"
    # ~/.hermes/.env owns API_SERVER_KEY; keep EdgeMart in sync on every run.
    local key
    key="$(sed -n 's/^API_SERVER_KEY=//p' "$HERMES_ENV" | head -n1)"
    _set_demo_env_var HERMES_API_KEY "$key"
    if [[ "$first_time" -eq 1 ]]; then
        log_info "Created EdgeMart environment at $env_file"
    else
        log_info "EdgeMart environment already present — reusing $env_file"
    fi
}

# ---------------------------------------------------------------------------
# Hermes gateway lifecycle (tmux-hosted `hermes gateway run` on $GATEWAY_PORT).
# ---------------------------------------------------------------------------
gateway_ready() {
    curl -fsS --max-time 3 "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1
}

# gateway_up — (re)start the gateway. Restarts when MCP_SERVERS_CHANGED=1 (new
# config to pick up); otherwise reuses a healthy gateway.
gateway_up() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        log_info "[dry-run] would start Hermes gateway on port $GATEWAY_PORT"
        return 0
    fi
    if [[ "${MCP_SERVERS_CHANGED:-0}" -eq 1 ]]; then
        log_info "Hermes config changed — restarting gateway to pick it up"
    elif gateway_ready; then
        log_info "Hermes gateway already healthy on port $GATEWAY_PORT — reusing it"
        return 0
    fi
    command -v tmux >/dev/null 2>&1 || { log_error "tmux is required to keep the Hermes gateway running."; return 1; }
    hermes gateway stop >/dev/null 2>&1 || true
    tmux kill-session -t hermes 2>/dev/null || true
    sleep 1
    # The gateway's HTTP client talks to the model (model.base_url), MCP servers
    # and the EdgeMart server on loopback. `bash -lc` re-sources login profiles,
    # so on hosts with a corporate http_proxy those localhost calls would be sent
    # through the proxy and come back empty/non-JSON — Hermes then fails with
    # "Expecting value: line 1 column 1 (char 0)". Always whitelist loopback in
    # no_proxy for the gateway session.
    local _gw_loopback="localhost,127.0.0.1,::1"
    local _gw_no_proxy="${no_proxy:+${no_proxy},}${_gw_loopback}"
    local _gw_NO_PROXY="${NO_PROXY:+${NO_PROXY},}${_gw_loopback}"
    tmux new-session -d -s hermes \
        "bash -lc 'export PATH=\"${REAL_HOME:-$HOME}/.local/bin:\$PATH\"; export no_proxy=\"${_gw_no_proxy}\" NO_PROXY=\"${_gw_NO_PROXY}\"; exec hermes gateway run'"
    local elapsed=0
    while [[ "$elapsed" -lt 30 ]]; do
        gateway_ready && { log_info "Hermes gateway is healthy on port $GATEWAY_PORT"; return 0; }
        sleep 2
        elapsed=$((elapsed + 2))
    done
    log_error "Hermes gateway did not become healthy on port $GATEWAY_PORT"
    return 1
}

gateway_stop() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        log_info "[dry-run] would stop Hermes gateway"
        return 0
    fi
    hermes gateway stop >/dev/null 2>&1 || true
    tmux kill-session -t hermes 2>/dev/null || true
    log_info "Hermes gateway stopped"
}

# ---------------------------------------------------------------------------
# MCP registration + gateway reload — the shared helper both deploy.sh and
# install.sh's agent stage call. register-mcp-servers.sh owns the tool/db
# defaults and signals via exit code whether anything changed:
#   0 = changed (restart gateway)   3 = no change (ensure running)   other = error
# ---------------------------------------------------------------------------
mcp_register_and_reload() {
    local dry_flag="" rc=0
    [[ "${DRY_RUN:-0}" == "1" ]] && dry_flag="--dry-run"
    HERMES_CONFIG="$HERMES_CONFIG" \
        bash "$STACK_ROOT_DIR/register-mcp-servers.sh" ${dry_flag:+$dry_flag} || rc=$?
    case "$rc" in
        0) MCP_SERVERS_CHANGED=1; gateway_up ;;
        3) gateway_up ;;
        *) log_error "MCP registration failed (exit $rc)"; return "$rc" ;;
    esac
}
