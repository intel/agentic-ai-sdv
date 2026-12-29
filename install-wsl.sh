#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

#
# install-wsl.sh — one-shot bootstrap for running this stack under WSL2 (Windows).
#
# WSL differs from a bare-metal Intel host in two ways, both handled here:
#   1. No GPU host install. WSL uses Microsoft's kernel and the *Windows* Intel
#      GPU driver, so the bare-metal GPU/kernel/bootloader stack in
#      01-host-installer does not apply (and must not be installed). We force
#      INSTALL_SKIP_HOST=1.
#   2. Userspace deps still needed. INSTALL_SKIP_HOST=1 also skips the apt
#      PACKAGES sync, but the agent/demo stages still need podman, podman-docker,
#      podman-compose, yq, jq, tmux, slirp4netns, ... We install exactly those via
#      the installer's AGENT_INSTALL_APT_ONLY=1 mode, which runs only
#      `apt-get install PACKAGES` (no GPU/kernel/bootloader steps) — WSL-safe and
#      keeps the dependency list in one place instead of duplicating it here.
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
#   ./install-wsl.sh --model phi4-mini-int8   # lighter text-only fallback (very low-RAM laptops)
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

# --- Userspace deps: apt-only sync (no GPU/kernel steps) --------------------
# Installs the PACKAGES the agent/demo stages need (podman, podman-docker,
# podman-compose, yq, jq, tmux, ...). The AGENT_INSTALL_APT_ONLY=1 branch of the
# host installer is explicitly limited to `apt-get install PACKAGES` + a couple
# of apparmor tweaks; it does none of the Intel GPU / kernel / bootloader work,
# so it is safe on WSL. Skip with WSL_SKIP_APT=1 if you've installed deps yourself.
OMIX="$SCRIPT_DIR/01-host-installer/agent-install-omix.sh"
if [ "${WSL_SKIP_APT:-0}" = "1" ]; then
    warn "WSL_SKIP_APT=1 — skipping userspace dependency install"
elif [ -f "$OMIX" ]; then
    log "Installing userspace dependencies (apt-only, no GPU/kernel steps)"
    sudo env AGENT_INSTALL_APT_ONLY=1 bash "$OMIX"
else
    warn "Could not find $OMIX — falling back to a minimal engine install"
    sudo apt-get update && sudo apt-get install -y podman podman-docker
fi

# --- Podman netavark on WSL: disable nft firewall driver ---------------------
# EdgeMart compose creates a bridge network; netavark then runs `nft` to apply
# a ruleset. WSL kernels often reject that ("nft did not return successfully")
# even when nftables is installed. Loopback-published ports (127.0.0.1:5432 etc.)
# do not need container firewall rules, so firewall_driver=none is the WSL-safe
# default. Skip with WSL_PODMAN_FIREWALL=keep.
configure_wsl_podman_firewall() {
    if [ "${WSL_PODMAN_FIREWALL:-none}" = "keep" ]; then
        warn "WSL_PODMAN_FIREWALL=keep — not touching containers.conf"
        return 0
    fi
    local conf_dir="${XDG_CONFIG_HOME:-$HOME/.config}/containers"
    local conf="$conf_dir/containers.conf"
    mkdir -p "$conf_dir"
    if [ -f "$conf" ] && grep -qE '^[[:space:]]*firewall_driver[[:space:]]*=' "$conf"; then
        log "Podman containers.conf already sets firewall_driver — leaving as-is ($conf)"
        return 0
    fi
    if [ -f "$conf" ] && grep -qE '^[[:space:]]*\[network\]' "$conf"; then
        # Insert under existing [network] section.
        sed -i '/^[[:space:]]*\[network\]/a firewall_driver = "none"' "$conf"
    else
        printf '\n[network]\nfirewall_driver = "none"\n' >>"$conf"
    fi
    log "Podman: set firewall_driver=none in $conf (WSL nft ruleset workaround)"
}
configure_wsl_podman_firewall

# --- Run the normal installer, host stage skipped ---------------------------
log "Running: INSTALL_SKIP_HOST=1 ./install.sh $*"
exec env INSTALL_SKIP_HOST=1 ./install.sh "$@"
