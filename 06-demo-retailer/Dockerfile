# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: MIT

# All-in-one EdgeMart demo image: the Express web server is the main process;
# the sales MCP server runs in the same container (Hermes reaches it via
# `<runtime> exec -i edgemart node server/mcp-server.js`). SQLite lives inside
# the container, so every fresh `run` starts from a clean, re-seeded DB.

FROM node:20-slim
WORKDIR /app

# Scoped proxy for the npm step so corporate-proxy hosts can build; NOT
# persisted to the runtime env (ARGs vanish after the RUN), which keeps the
# server's loopback calls proxy-free.
ARG HTTP_PROXY=
ARG HTTPS_PROXY=
ARG NO_PROXY=

# better-sqlite3 ships prebuilt binaries for linux x64/arm64 on current Node, so
# no compiler toolchain is needed here. If you target a platform without a
# prebuilt, add:  RUN apt-get update && apt-get install -y python3 make g++
COPY server/package.json server/package-lock.json* ./server/
RUN cd server \
 && http_proxy="$HTTP_PROXY" https_proxy="$HTTPS_PROXY" no_proxy="$NO_PROXY" \
    npm install --omit=dev --no-audit --no-fund

COPY server/ ./server/
COPY public/ ./public/

ENV NODE_ENV=production \
    PORT=3000 \
    HOST=127.0.0.1 \
    SQLITE_DB=/app/server/data/edgemart.db

EXPOSE 3000
CMD ["node", "server/server.js"]
