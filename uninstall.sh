#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

#
# uninstall.sh — tear down everything install.sh brings up, for a clean retest
# on an experimental host.
#
# The repo only ships PARTIAL teardown (install.sh demo down/reset and
# 01-host-installer/host-reset-installed.sh, which is host-layer only). This
# script removes the full APP layer in one shot, and can optionally reset the
# host layer too (--host).
#
# Removes (app layer):
#   - EdgeMart containers (pos-*) + compose volumes
#   - inference model containers (vLLM / OVMS / SGLang / llama.cpp), by the
#     model handles declared in 02-local-inferencing/deploy*.conf
#   - built images (edgemart-backend/-frontend) and, unless --keep-images, all
#     other unused images + volumes (podman/docker system prune)
#   - Hermes: ~/.hermes (config, .env, pinned hermes-agent checkout),
#     ~/.local/bin/hermes, and the 'hermes' tmux gateway session
#   - model caches: ~/models/huggingface, ~/models/ovms, ~/models/llamacpp
#     (unless --keep-models)
#   - repo-local state: 06-demo-retailer/.env, logs/
#
# With --host it then runs 01-host-installer/host-reset-installed.sh (sudo).
#
# Usage:
#   ./uninstall.sh [--dry-run] [--yes] [--keep-models] [--keep-images] [--host]
#
set -euo pipefail

DRY_RUN=0
ASSUME_YES=0
KEEP_MODELS=0
KEEP_IMAGES=0
DO_HOST=0

usage() {
    cat <<'EOF'
uninstall.sh — tear down the AI Agentic SDV stack (app layer; optionally host)

USAGE
  ./uninstall.sh [options]

OPTIONS
  -n, --dry-run     Print what would be removed; change nothing
  -y, --yes         Do not prompt for confirmation
      --keep-models Keep model caches under ~/models (avoids the big re-download)
      --keep-images Keep container images (only remove containers + volumes)
      --host        Also reset the host layer (intel-omix, podman, packages) via
                    01-host-installer/host-reset-installed.sh (needs sudo)
  -h, --help        Show this help and exit

Removes the EdgeMart stack, inference containers, Hermes (~/.hermes + binary +
tmux gateway), model caches, built/unused images, and repo-local state.
Model cache roots honor HF_MODEL_CACHE_ROOT / OVMS_MODEL_REPO_ROOT if exported.
EOF
}

for arg in "$@"; do
    case "$arg" in
        -n|--dry-run) DRY_RUN=1 ;;
        -y|--yes) ASSUME_YES=1 ;;
        --keep-models) KEEP_MODELS=1 ;;
        --keep-images) KEEP_IMAGES=1 ;;
        --host) DO_HOST=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "uninstall.sh: unknown option: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Resolve the real user even under sudo, so we target THAT user's rootless
# podman store and ~/.hermes (mirrors install.sh's handling).
if [[ "$EUID" -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
    REAL_USER="$SUDO_USER"
    REAL_HOME="$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)"
    REAL_HOME="${REAL_HOME:-$HOME}"
else
    REAL_USER="$(id -un)"
    REAL_HOME="$HOME"
fi

# Model cache roots (match 02-local-inferencing/start*.sh defaults).
HF_CACHE="${HF_MODEL_CACHE_ROOT:-$REAL_HOME/models/huggingface}"
OVMS_CACHE="${OVMS_MODEL_REPO_ROOT:-$REAL_HOME/models/ovms}"
LLAMACPP_CACHE="${LLAMACPP_MODEL_CACHE_ROOT:-$REAL_HOME/models/llamacpp}"

say()  { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }

# Container CLI: prefer podman (rootless), fall back to docker.
CLI="podman"
command -v podman >/dev/null 2>&1 || CLI="docker"

# Run a command as the real user (drop root when invoked via sudo).
as_user() {
    if [[ "$EUID" -eq 0 && "$REAL_USER" != root ]]; then
        sudo -u "$REAL_USER" -H "$@"
    else
        "$@"
    fi
}
ucli() { as_user "$CLI" "$@"; }

u_rm_rf() {
    local p="$1"
    [[ -e "$p" || -L "$p" ]] || { note "skip (absent): $p"; return 0; }
    if [[ "$DRY_RUN" -eq 1 ]]; then printf '[dry-run] rm -rf %s\n' "$p"; return 0; fi
    as_user rm -rf -- "$p"
    note "removed: $p"
}

# --- confirmation ----------------------------------------------------------
say "Target user: $REAL_USER   container CLI: $CLI"
if [[ "$DRY_RUN" -eq 1 ]]; then
    say "DRY RUN — nothing will be changed."
elif [[ "$ASSUME_YES" -ne 1 ]]; then
    echo "This will REMOVE the AI Agentic SDV app layer (containers, images, volumes,"
    echo "Hermes, and ${KEEP_MODELS:+NOT }model caches) for user '$REAL_USER'."
    [[ "$DO_HOST" -eq 1 ]] && echo "It will ALSO reset the host layer (intel-omix, podman, packages)."
    read -r -p "Proceed? [y/N] " ans
    case "$ans" in y|Y|yes|YES) ;; *) echo "Aborted."; exit 1 ;; esac
fi

# --- 1. stop the Hermes gateway -------------------------------------------
say "Stopping the Hermes gateway (tmux session 'hermes')"
if [[ "$DRY_RUN" -eq 1 ]]; then
    note "[dry-run] hermes gateway stop; tmux kill-session -t hermes"
else
    as_user hermes gateway stop >/dev/null 2>&1 || true
    as_user tmux kill-session -t hermes >/dev/null 2>&1 || true
fi

# --- 2. remove containers --------------------------------------------------
# EdgeMart compose containers + every inference model handle from the confs.
container_names() {
    printf '%s\n' pos-postgres pos-backend pos-frontend pos-mqtt pos-qmmd
    local conf f
    for conf in deploy.conf deploy-ovms.conf deploy-sglang.conf deploy-llamacpp.conf; do
        f="$REPO_ROOT/02-local-inferencing/$conf"
        [[ -f "$f" ]] && awk '$1 == "model" { print $2 }' "$f"
    done
}
mapfile -t NAMES < <(container_names | awk 'NF' | sort -u)
say "Removing containers (${#NAMES[@]}): ${NAMES[*]}"
if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] %s rm -f %s\n' "$CLI" "${NAMES[*]}"
else
    ucli rm -f "${NAMES[@]}" >/dev/null 2>&1 || true
    # sudo-created containers (e.g. privileged port 80) may live in root's store.
    [[ "$EUID" -eq 0 ]] && { "$CLI" rm -f "${NAMES[@]}" >/dev/null 2>&1 || true; }
fi

# --- 3. prune images / volumes --------------------------------------------
if [[ "$KEEP_IMAGES" -eq 1 ]]; then
    say "Pruning stopped containers + unused volumes (keeping images)"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        note "[dry-run] $CLI container prune -f; $CLI volume prune -f"
    else
        ucli container prune -f >/dev/null 2>&1 || true
        ucli volume prune -f    >/dev/null 2>&1 || true
        [[ "$EUID" -eq 0 ]] && { "$CLI" container prune -f >/dev/null 2>&1 || true; "$CLI" volume prune -f >/dev/null 2>&1 || true; }
    fi
else
    say "Pruning all unused containers, images, and volumes"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        note "[dry-run] $CLI system prune -af --volumes"
    else
        ucli system prune -af --volumes >/dev/null 2>&1 || true
        [[ "$EUID" -eq 0 ]] && { "$CLI" system prune -af --volumes >/dev/null 2>&1 || true; }
    fi
fi

# --- 4. remove Hermes ------------------------------------------------------
say "Removing Hermes install and config"
u_rm_rf "$REAL_HOME/.hermes"
u_rm_rf "$REAL_HOME/.local/bin/hermes"

# --- 5. remove model caches ------------------------------------------------
if [[ "$KEEP_MODELS" -eq 1 ]]; then
    say "Keeping model caches (--keep-models)"
else
    say "Removing model caches"
    u_rm_rf "$HF_CACHE"
    u_rm_rf "$OVMS_CACHE"
    u_rm_rf "$LLAMACPP_CACHE"
    # Drop ~/models if it is now empty.
    if [[ "$DRY_RUN" -ne 1 ]]; then
        as_user rmdir "$REAL_HOME/models" >/dev/null 2>&1 || true
    fi
fi

# --- 6. repo-local state ---------------------------------------------------
say "Removing repo-local state"
u_rm_rf "$REPO_ROOT/06-demo-retailer/.env"
u_rm_rf "$REPO_ROOT/logs"

# --- 7. optional host-layer reset -----------------------------------------
if [[ "$DO_HOST" -eq 1 ]]; then
    HOST_RESET="$REPO_ROOT/01-host-installer/host-reset-installed.sh"
    if [[ -x "$HOST_RESET" || -f "$HOST_RESET" ]]; then
        say "Resetting host layer via host-reset-installed.sh (sudo)"
        host_args=(); [[ "$DRY_RUN" -eq 1 ]] && host_args+=(--dry-run)
        if [[ "$EUID" -eq 0 ]]; then
            bash "$HOST_RESET" "${host_args[@]}"
        else
            sudo bash "$HOST_RESET" "${host_args[@]}"
        fi
    else
        echo "uninstall.sh: --host requested but $HOST_RESET not found" >&2
    fi
fi

say "Done."
if [[ "$DRY_RUN" -eq 1 ]]; then
    note "This was a dry run. Re-run without --dry-run to apply."
else
    note "Retest with:  ./install.sh doctor  &&  ./install.sh"
fi
