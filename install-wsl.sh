#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

#
# install-wsl.sh — one-shot bootstrap for running this stack under WSL2 (Windows).
#
# WSL differs from a bare-metal Intel host in two ways, both handled here:
#   1. No host install. WSL uses Microsoft's kernel and the *Windows* Intel GPU
#      driver, so the bare-metal GPU stack in 01-host-installer does not apply
#      (and must not be installed). We force INSTALL_SKIP_HOST=1.
#   2. A container engine is needed. We install rootless podman (+ the
#      podman-docker shim so the `docker` CLI the stack calls resolves to podman)
#      if no engine is present.
#
# GPU passthrough itself is automatic: start-ovms.sh detects WSL and maps
# /dev/dxg + the Windows driver runtime (/usr/lib/wsl) into the container.
#
# This is a thin, WSL-only convenience wrapper. It does NOT change install.sh
# and has zero effect on bare-metal Linux (which should keep using ./install.sh).
#
# Usage:
#   ./install-wsl.sh [install.sh args...]
# e.g.
#   ./install-wsl.sh                 # host-less install + GPU + Hermes (+ EdgeMart)
#   ./install-wsl.sh --model qwen3.5-4b-int4
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

log() { printf '\033[1;34m[install-wsl]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[install-wsl]\033[0m %s\n' "$*" >&2; }

# --- Sanity: are we actually on WSL? ----------------------------------------
if ! grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
    warn "This does not look like WSL (no 'microsoft' in kernel release)."
    warn "On bare-metal Linux use ./install.sh instead. Continuing anyway in 3s..."
    sleep 3
fi

# --- Container engine: install podman (+docker shim) only if missing --------
if command -v docker >/dev/null 2>&1; then
    log "Container engine already present: $(command -v docker)"
elif command -v podman >/dev/null 2>&1; then
    warn "podman is present but the 'docker' CLI is not — installing podman-docker shim"
    sudo apt-get update && sudo apt-get install -y podman-docker
else
    log "No container engine found — installing podman + podman-docker"
    sudo apt-get update && sudo apt-get install -y podman podman-docker
fi

# --- Run the normal installer, host stage skipped ---------------------------
log "Running: INSTALL_SKIP_HOST=1 ./install.sh $*"
exec env INSTALL_SKIP_HOST=1 ./install.sh "$@"
