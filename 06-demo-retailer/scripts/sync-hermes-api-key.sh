#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

# Sync the Hermes gateway API key + URL into the EdgeMart .env. Standalone
# helper; the normal flow (deploy.sh up / install.sh) does this via
# lib/stack-common.sh's ensure_demo_env. Source of truth: ~/.hermes/.env.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERMES_ENV="${HERMES_ENV:-$HOME/.hermes/.env}"
DEMO_ENV="${DEMO_ENV:-$ROOT/.env}"
GATEWAY_PORT="${GATEWAY_PORT:-3001}"
ENV_CHANGED=0

if [[ ! -f "$HERMES_ENV" ]]; then
  echo "Missing $HERMES_ENV — create it and supply your own API_SERVER_KEY before syncing." >&2
  exit 1
fi

key="$(sed -n 's/^API_SERVER_KEY=//p' "$HERMES_ENV" | head -n1)"
if [[ -z "$key" ]]; then
  echo "API_SERVER_KEY is not set in $HERMES_ENV" >&2
  exit 1
fi

set_demo_env() {
  local name="$1" value="$2"
  if grep -qE "^${name}=" "$DEMO_ENV" 2>/dev/null; then
    grep -qxF "$name=$value" "$DEMO_ENV" && return 0
    local replacement
    replacement="$(printf '%s' "$value" | sed 's/[\\&#]/\\&/g')"
    sed -i "s#^${name}=.*#$name=$replacement#" "$DEMO_ENV"
  else
    printf '%s=%s\n' "$name" "$value" >>"$DEMO_ENV"
  fi
  ENV_CHANGED=1
}

touch "$DEMO_ENV"
set_demo_env HERMES_API_KEY "$key"
set_demo_env HERMES_GATEWAY_URL "http://127.0.0.1:${GATEWAY_PORT}"

if [[ "$ENV_CHANGED" -eq 1 ]]; then
  echo "Updated $DEMO_ENV from Hermes configuration."
else
  echo "EdgeMart environment already matches Hermes configuration."
fi
