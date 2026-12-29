#!/usr/bin/env bash

# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

# Bridge between the Hermes gateway and the EdgeMart MCP server. Hermes spawns
# this script over stdio; it execs the MCP server INSIDE the running EdgeMart
# container, so the agent's tools read the same SQLite DB the web server writes.
#
# The container runtime + name are injected by register-mcp-servers.sh when the
# server is registered (persisted into ~/.hermes/config.yaml as this process's
# env). Defaults keep it working if run by hand.
set -euo pipefail

RUNTIME="${EDGEMART_CONTAINER_RUNTIME:-docker}"
CONTAINER="${EDGEMART_CONTAINER_NAME:-edgemart}"

exec "$RUNTIME" exec -i "$CONTAINER" node server/mcp-server.js
