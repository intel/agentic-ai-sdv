<!-- Copyright (C) 2026 Intel Corporation / SPDX-License-Identifier: MIT -->

# EdgeMart — minimal POS + agent demo

A deliberately small demo that shows the harness end to end: a point-of-sale web
app, a chatbot wired to the **Hermes agent gateway**, and an **MCP server** that
lets the agent pull live sales data. It runs as **one container** with a SQLite
file inside it — no Angular, no compose, no Postgres, no MQTT. Every `up`
recreates the container from a clean, re-seeded database, so repeated runs on the
same host never collide with stale state.

## The three pieces

1. **Web server** — the container's main process (`server/server.js`). Serves
   the POS UI (`public/`), a small REST API (`/api/products`, `/api/categories`,
   `/api/checkout`, `/api/sales/summary`), and a streaming **chat proxy**
   (`/api/chat`) that forwards to the Hermes gateway with `HERMES_API_KEY`.
   Loopback-only (host networking), default port **3000**.
2. **Sales MCP server** (`server/mcp-server.js`) — runs **inside the same
   container**. Hermes spawns the bridge `server/mcp-stdio.sh`, which
   `<runtime> exec`s the MCP server over stdio. Tools: `list_categories`,
   `search_products`, `get_product_details`, `get_sales_summary` (use `days=0`
   for today), `get_sales_by_date`, `get_top_customers`, `run_query`
   (SELECT-only), `get_schema`.
3. **Hermes gateway** — the agent runtime (tmux session on port **3001**).
   `deploy.sh` registers the MCP bridge with it and keeps it running.

The web server and the MCP server share the **same SQLite file** inside the
container (`/app/server/data/edgemart.db`), so the agent sees exactly what the
POS writes. It is created and seeded on container start: 8 categories, 20
products, a few customers, and ~30 days of synthesized transactions (so the
agent has sales to query immediately). POS checkouts append more. Because the DB
lives in the container, it is **ephemeral** — a fresh `up` starts clean.

```mermaid
flowchart LR
  subgraph host [host]
    browser["POS UI"]
    gw["Hermes gateway :3001"]
    bridge["mcp-stdio.sh"]
  end
  subgraph edgemart [edgemart container]
    server["Express server :3000"]
    mcp["sales MCP server"]
    db[("SQLite (ephemeral)")]
    server --> db
    mcp --> db
  end
  browser -->|"/api/* and /api/chat (SSE)"| server
  server -->|"/v1/chat/completions"| gw
  gw --> bridge -->|"runtime exec -i"| mcp
```

## Run it

From the repo root (sets up the agent + model + gateway + this demo):

```bash
./install.sh demo setup
```

Or just this stage (assumes a running Hermes agent):

```bash
cd 06-demo-retailer
./deploy.sh up          # prep .env, build image, (re)create container, register MCP
```

Then open http://127.0.0.1:3000 and ask the chat panel things like
_"what were total sales today?"_ or _"top 3 products this month"_.

### deploy.sh commands

| Command | Does |
|---|---|
| `./deploy.sh up` | prep `.env`, build the image, recreate the container, register the MCP bridge + reload the gateway |
| `./deploy.sh down` | stop + remove the container |
| `./deploy.sh status` | container + health |
| `./deploy.sh logs` | follow container logs |
| `./deploy.sh mcp` | (re)register the MCP bridge + reload the gateway |
| `./deploy.sh gateway <up\|stop\|status>` | manage the Hermes gateway |

`REBUILD_DEMO=Y ./deploy.sh up` forces an image rebuild. The container runtime
is auto-detected (docker, incl. a podman-docker shim, else podman); override
with `EDGEMART_CONTAINER_RUNTIME`.

## Configuration

`.env` (created/updated by `deploy.sh up`) and the environment:

| Var | Default | Purpose |
|---|---|---|
| `PORT` | `3000` | web server port |
| `HERMES_GATEWAY_URL` | `http://127.0.0.1:3001` | Hermes gateway base URL |
| `HERMES_API_KEY` | (from `~/.hermes/.env`) | bearer token for the gateway |
| `EDGEMART_IMAGE` | `edgemart:local` | image tag |
| `EDGEMART_CONTAINER_NAME` | `edgemart` | container name |
| `EDGEMART_CONTAINER_RUNTIME` | auto | force `docker` or `podman` |

## Requirements

A **container runtime** (rootless podman or docker) on the host, plus `hermes`,
`yq`, and `jq` for MCP registration. Node.js is **not** required on the host to
run the demo — it runs inside the image. (Node is only needed if you run the
unit tests on the host.)

## Test

Inside the running container:

```bash
docker exec edgemart npm --prefix server test   # or: podman exec ...
```

Or on the host (needs Node.js >= 18):

```bash
cd server && npm install && npm test   # DB seed, checkout, MCP tools, /api/health
```
