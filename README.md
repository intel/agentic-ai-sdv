# Local models and Hermes on an Intel GPU

Serve an open LLM **locally on an Intel GPU** and talk to it through an agent — no cloud
provider, no API keys. This repo gets you from a bare Intel machine to:

1. **A local model server** — an open model running on your Intel GPU (Arc Pro, Battlemage,
   etc.), exposed as an OpenAI-compatible API on `localhost`.
2. **An agent on top of it** — vanilla [Hermes](https://github.com/nousresearch/hermes-agent)
   pointed at that local endpoint, so you can chat and let it call tools, all against your own
   hardware.

Everything else here — a benchmark harness and a sample point-of-sale app (EdgeMart) — is
optional and builds on those two pieces. Use as much or as little of the stack as you want; one
orchestrator (**`install.sh`**) ties it together, but each part also runs standalone.

> [!NOTE]
> **Run this on an isolated test machine.** Local inference, the Hermes gateway, and the sample
> app all listen on unauthenticated plaintext HTTP on `127.0.0.1`. Host setup installs system
> packages and persistently disables the Mosquitto AppArmor profile. Use a disposable VM or
> dedicated demo host with synthetic data, not a shared or production system, and review
> agent-generated responses before acting on them. Local inference alone does not guarantee
> security, privacy, or correctness.

## Hardware requirements

The model runs on an **Intel GPU** — an **integrated Core Ultra Arc iGPU is enough**, a discrete
Arc card is not required. On an iGPU the model weights and KV cache live in **shared system RAM**,
so RAM is effectively your VRAM and is the main thing that gates which model you can run.

There are **two supported profiles**. Same stack (OVMS + Hermes); different defaults because the
**platform**, not preference, decides what fits:

| | Bare-metal Linux (full agent) | WSL2 on a daily laptop (full agent) | Recommended (quality upgrade) |
|---|---|---|---|
| GPU | Core Ultra Arc **iGPU**, Xe2 or newer (Lunar Lake / Arrow Lake / Panther Lake) | Same class iGPU via **Windows** driver + WSL `/dev/dxg` | Memory-rich iGPU, or discrete Arc B-series / Arc Pro (~24 GB VRAM) |
| System RAM | **32 GB** | **32 GB** host (raise the WSL VM cap via `.wslconfig` — WSL defaults to ~50% of host RAM) | **48-64 GB** |
| Free disk | ~15 GB | ~20 GB+ (leave headroom; WSL crash dumps can be multi-GB) | ~40 GB |
| Default model | **`qwen3.5-4b-int4`** (~2.5 GB INT4 VLM, 262K ctx) — Hermes tools + EdgeMart vision | **`qwen3.5-4b-int4`** — *same VLM as bare metal* (Hermes tools + EdgeMart vision) | **`qwen3.6-35b-a3b-int4`** (~20 GB MoE) |
| How to run | `./install.sh` / `./install.sh agent setup` | `./install-wsl.sh` | `--model qwen3.6-35b-a3b-int4` on a memory-rich host |

**WSL runs the same Qwen VLM as bare metal.** Hermes requires a **≥64K** context window, and
**`qwen3.5-4b-int4`** (262K ctx, ~2.5 GB INT4 VLM) is the smallest OVMS model that clears that
floor *and* supports the full agent path (tool calling + EdgeMart multimodal/table vision). The
one thing that used to break on **WSL** was the virtualized GPU (`/dev/dxg`): its Intel-GPU driver
caps a **single** memory-object allocation at **1 GB**, so OVMS's ~2 GB inference buffer aborted
the first request with `exceed_allocatable_mem_size` (sometimes dumping multi-GB crash files).
The fix is one OpenVINO hint — **`GPU_ENABLE_LARGE_ALLOCATIONS`** — which `start-ovms.sh` now sets
**automatically under WSL** (bare metal is byte-for-byte unchanged). With that, WSL serves the
identical VLM stack: chat, tool calling, MCP, **and** EdgeMart vision. Two WSL-only setup notes:
raise the WSL VM memory in `.wslconfig` (it defaults to ~50% of host RAM, which can be tight), and
keep an eye on `.wslconfig` for crash-dump growth. **`phi4-mini-int8`** remains available as a
lighter text-only fallback (`--model phi4-mini-int8`) for very low-RAM laptops.

OS/driver baseline: Ubuntu 24.04 LTS (26.04 recommended) on bare metal with `/dev/dri` + Podman
(from `host setup`); on WSL use a current Windows Intel Graphics driver + WSL2 (see
[Running on WSL2](#running-on-wsl2-windows)). **Meteor Lake** (Core Ultra Series 1, older Xe-LPG
iGPU) may boot but is **unvalidated**; `--vllm` / `--sglang` are alternative backends (not
WSL-adapted).

## Quick start

Run everything as your **normal user**; the installer asks for `sudo` only when it needs to
install system packages.

```bash
git clone <this-repo-url>
cd intel-agentic-ai-harness
chmod +x install.sh

./install.sh               # one command: host prep + local model + Hermes (+ EdgeMart demo)
hermes                     # start chatting against your local model
```

That's it — one command takes a bare Intel box all the way to a model on your own GPU with Hermes
on top. It prompts for `sudo` during host prep, and **after the first GPU driver install it asks
you to reboot and re-run `./install.sh`** (idempotent — it picks up where it left off). On a host
whose GPU stack is already prepared, the single run goes straight through.

<details>
<summary>Prefer to run it stage by stage (or skip the EdgeMart demo)?</summary>

```bash
./install.sh doctor        # read-only: docker/podman, GPU, Hermes pin
./install.sh host setup    # one-time host prep (Intel GPU stack + podman) + installs Hermes; prompts for sudo
# reboot recommended after the first GPU driver install, then:
./install.sh agent setup   # pull + serve the default model + wire up Hermes — no EdgeMart demo
```

`agent setup` is the model-plus-Hermes core on its own; bare `./install.sh` just layers the
EdgeMart demo on top of it.
</details>

> [!NOTE]
> **Two secrets are auto-generated on first setup.** Starting the Hermes gateway needs a gateway
> API key (`API_SERVER_KEY` in `~/.hermes/.env`), and the bundled MCP registration needs a Postgres
> password (`DB_PASSWORD` in `06-demo-retailer/.env`). On this isolated test host the installer
> **generates random values for whichever is missing** and stores them (plaintext, loopback-only),
> so `./install.sh` just works. **Want to control them?** Set your own *before* setup — existing
> values are always preserved:
>
> ```bash
> grep -q '^API_SERVER_KEY=' ~/.hermes/.env 2>/dev/null \
>   || echo 'API_SERVER_KEY=my-own-key' >> ~/.hermes/.env   # Hermes gateway key
> echo 'DB_PASSWORD=my-own-db-pw' > 06-demo-retailer/.env    # EdgeMart Postgres (user `demo`)
> ```

**What you get:**

- An **OVMS** model + Hermes. Both bare metal and WSL default to `qwen3.5-4b-int4` on port
  **8102** (full agent / EdgeMart vision). On WSL, `start-ovms.sh` auto-sets the
  `GPU_ENABLE_LARGE_ALLOCATIONS` hint so the same VLM runs on a laptop iGPU — see
  [Hardware requirements](#hardware-requirements).
- Hermes already configured to use it — check with:

  ```bash
  ./install.sh status                   # host + model server + gateway
  hermes config get model.base_url      # bare metal: ...:8102/v3 ; WSL: ...:8104/v3
  ```

- Want higher quality and have the RAM (48-64 GB)? Switch to the 35B-A3B MoE:
  `./install.sh agent setup --model qwen3.6-35b-a3b-int4`. Other model names come from the
  backend's config file, e.g. [`02-local-inferencing/deploy-ovms.conf`](02-local-inferencing/deploy-ovms.conf).

`agent setup` starts the inference server and the Hermes gateway only — it does **not** launch
the sample UI. (The sample store tools it registers become useful once the EdgeMart stack is up;
see [Sample app](#sample-app-edgemart).) To bring up host + agent + the EdgeMart demo in one shot
instead, run `./install.sh` with no arguments.

### Prerequisites

- Ubuntu 24.04 LTS minimum; **26.04 LTS recommended**
- An Intel GPU with `/dev/dri` available — a Core Ultra Arc iGPU is enough; see
  [Hardware requirements](#hardware-requirements) for the RAM/model tiers
- A normal user with `sudo` access for the one-time `host setup` (the script invokes `sudo`
  itself when it installs packages)
- No manual secrets needed to start — the installer auto-generates a Hermes `API_SERVER_KEY`
  and an EdgeMart `DB_PASSWORD` on first setup if you haven't set your own (see the note under
  [Quick start](#quick-start) to override them)
- Docker or Podman (installed for you by `host setup` if missing)
- `export HF_TOKEN=hf_...` before the first model pull **only for gated models** (e.g.
  `google/gemma-*`); the default model needs no token
- Hermes installs at a **pinned release**
  ([`01-host-installer/hermes-pinned.version`](01-host-installer/hermes-pinned.version));
  `./install.sh doctor` shows whether your machine matches that tag

### Just the model server (no agent)

Want only the OpenAI-compatible endpoint, without Hermes? Drive the inference layer directly:

```bash
./install.sh inference up qwen3.5-4b-int4           # pull if needed + serve (exclusive GPU use)
curl http://localhost:8102/v1/config               # OVMS readiness check
./install.sh inference status                      # container state + readiness per model
```

The full model registry, ports, and tuning live in
[`02-local-inferencing/README.md`](02-local-inferencing/README.md).

## Running on WSL2 (Windows)

The stack runs under **WSL2** with Intel **GPU** acceleration. GPU passthrough on WSL comes from
the **Windows** Intel driver, not from anything installed inside Linux — so there's some one-time
Windows-side setup, and you skip the bare-metal host installer.

### 1. Windows-side prerequisites (do these first)

GPU compute inside WSL is provided by the Windows Intel Graphics driver (which ships the WSL
Level-Zero runtime and exposes the GPU to Linux as `/dev/dxg`). Without a recent driver you'll get
**CPU only**. In Windows (PowerShell):

```powershell
wsl --update            # latest WSL kernel (needed for /dev/dxg GPU passthrough)
wsl --version           # confirm WSL 2.x
```

Then **update the Intel Graphics driver** to the latest version — via
[Intel's download center](https://www.intel.com/content/www/us/en/download-center/home.html) (search
your GPU, e.g. "Intel Arc & Iris Xe Graphics") or the Intel Driver & Support Assistant. Windows
Update's bundled driver is often too old to expose compute to WSL. After updating, run
`wsl --shutdown` in PowerShell so the new runtime is picked up.

### 2. Install inside WSL

```bash
./install-wsl.sh         # installs podman (if needed) + runs INSTALL_SKIP_HOST=1 ./install.sh
```

`install-wsl.sh` is a thin WSL-only wrapper that does exactly the two WSL-specific steps:

```bash
sudo apt-get update && sudo apt-get install -y podman podman-docker  # one-time, if no engine yet
INSTALL_SKIP_HOST=1 ./install.sh                                     # host-less + GPU + Hermes (+ EdgeMart)
```

- **Skip the host install.** WSL uses Microsoft's kernel and the Windows driver, so the bare-metal
  GPU stack from `01-host-installer` does not apply (and shouldn't be installed) — hence
  `INSTALL_SKIP_HOST=1`.
- **GPU passthrough is automatic.** OVMS detects WSL and maps `/dev/dxg` + the Windows driver
  runtime (`/usr/lib/wsl`) into the container. `/dev/dri` is optional on WSL (often missing on
  fresh installs) — compute goes through `/dev/dxg`, not the bare-metal DRM node. No flags
  needed; `OVMS_WSL_GPU=0` opts out.
- **Podman compose / nft on WSL.** EdgeMart postgres/mqtt use **host networking** (no
  compose bridge). As a belt-and-suspenders fallback, `install-wsl.sh` still sets
  `firewall_driver = "none"` in `~/.config/containers/containers.conf`.
- **OVMS + Qwen3.5-4B VLM by default — same as bare metal.** WSL's old blocker was the
  virtualized GPU's **1 GB single-allocation cap** (`exceed_allocatable_mem_size`); `start-ovms.sh`
  now auto-sets the `GPU_ENABLE_LARGE_ALLOCATIONS` hint under WSL, so the full VLM — chat, tools,
  MCP, **and** EdgeMart vision — runs on a laptop iGPU. For very low-RAM laptops,
  `--model phi4-mini-int8` is a lighter text-only fallback (weaker tool quality, no vision; uses
  `--tool_parser phi4` + tool-guided generation — disable Hermes skills if you see
  `<SKILL_PRUNED>` noise).

### 3. Verify the GPU is live

```bash
./install.sh doctor              # should report: WSL2 detected (/dev/dxg present)
docker logs qwen3.5-4b-int4      # look for: Available devices ... CPU, GPU + AVAILABLE
curl -s http://127.0.0.1:8102/v1/config
```

If OVMS logs only `CPU`, update the Windows Intel Graphics driver and `wsl --shutdown`, then retry.

> [!NOTE]
> GPU acceleration on WSL is via **OVMS** (default) or optional `--llamacpp`; `--vllm` / `--sglang`
> XPU paths are not WSL-adapted.
> Optional: if a model ever crashes and WSL writes multi-GB process dumps, disable Linux core
> dumps **inside WSL** — `ulimit -c 0`, or `echo '/dev/null' | sudo tee /proc/sys/kernel/core_pattern`.
> (`crashDumpCount` is **not** a valid `.wslconfig` key on current WSL builds — it logs an
> "Unknown key" warning.)

## Pick a backend

The model server defaults to **OVMS** ([OpenVINO Model Server](https://github.com/openvinotoolkit/model_server)),
which serves pre-converted INT4/INT8 OpenVINO IR — no online quantization, and it scales from the
small default 4B up to big models (like the 35B MoE) that OOM under vLLM. Switch backends with a
flag on any `agent`/`inference`/`demo` command:

```bash
./install.sh agent setup                # OVMS (default): Qwen3.5-4B on WSL and bare metal
./install.sh agent setup --llamacpp     # optional llama.cpp GGUF (needs RAM for 64K KV)
./install.sh agent setup --vllm         # vLLM, port 8000, API /v1
./install.sh agent setup --sglang       # SGLang on Intel XPU, port 8301
```

Each backend exposes the same `pull` / `up` / `down` / `status` / `logs` surface. Backend details,
the model registry, context-window requirements (Hermes needs ≥64K), and SGLang hardware notes are
all in [`02-local-inferencing/README.md`](02-local-inferencing/README.md).

## How it fits together

![Architecture diagram: 01-host-installer provisions the host; the Agent Gateway (Hermes) serves inference from 02-local-inferencing's model engine (vLLM or OVMS) and LLM weights; 06-demo-retailer's Agent Chat UI and MCP servers talk to the gateway; 03-benchmarking validates the stack.](architecture-diagram.png)

The two core pieces are the local model and the agent on top of it:

- [`01-host-installer`](01-host-installer/) gets a bare Intel machine ready — installs the Intel
  GPU stack (`intel-omix`) + Podman, and installs vanilla Hermes.
- [`02-local-inferencing`](02-local-inferencing/) serves an LLM directly on that GPU as an
  OpenAI-compatible API (vLLM, OVMS, llama.cpp, or SGLang).
- **Hermes** sits on top of the model server, turning raw inference into an assistant that can
  reason and call tools — installed and wired up by `01-host-installer` / `install.sh`.

The remaining pieces are side paths that build on that core:

- [`03-benchmarking`](03-benchmarking/) measures how the stack performs (see
  [Measure it](#measure-it)).
- [`06-demo-retailer`](06-demo-retailer/) is **EdgeMart**, a sample app that puts the agent to
  work on simulated store data (see [Sample app](#sample-app-edgemart)).

Each directory has its own README with full detail.

## Day-to-day commands

```bash
./install.sh inference up qwen3-8b     # switch active model (exclusive GPU use); re-run agent setup to re-route
./install.sh status                    # aggregate host + agent + demo status
./install.sh agent down                # stop the Hermes gateway (model server left running)
./install.sh --dry-run agent setup     # preview actions without executing them
```

Run `./install.sh --help` or `./install.sh <stage> --help` (e.g. `./install.sh agent --help`) for
the full command reference.

## Resetting and uninstalling

`uninstall.sh` tears the stack back down so you can retest from a clean slate. By default it wipes
the **app layer** (EdgeMart + inference containers, images, volumes, Hermes at `~/.hermes` and the
`hermes` binary, model caches under `~/models`, and `06-demo-retailer/.env` + `logs/`) while
leaving the host GPU/Podman layer in place.

```bash
./uninstall.sh --dry-run     # preview exactly what would be removed (changes nothing)
./uninstall.sh               # app-layer wipe (one confirmation prompt)
./uninstall.sh --yes         # app-layer wipe, no prompt
```

Flags: `--keep-models` (keep `~/models` caches to avoid re-downloading), `--keep-images` (keep
container images), `--host` (also reset the Intel GPU/Podman host layer via
[`01-host-installer/host-reset-installed.sh`](01-host-installer/host-reset-installed.sh)),
`-y/--yes`, `-n/--dry-run`.

### Full wipe and clean reinstall

To remove **everything** (app layer *and* the Intel GPU driver + Podman host layer) and rebuild
from scratch. Use `sudo` so the host-layer reset can remove packages; it still targets your normal
user's `~/.hermes`, rootless Podman store, and `~/models` (and sweeps root's Podman store for any
`sudo`-created containers):

```bash
git pull                          # 1. get the latest code
sudo ./uninstall.sh --host --yes  # 2. wipe app layer + host layer (unattended)
./install.sh                      # 3. bootstrap; reinstalls the host stack (sudo), then agent + demo
sudo reboot                       # 4. reboot after the GPU driver reinstall
./install.sh                      # 5. re-run after reboot (idempotent) to finish
```

For the common case — retesting the stack without reinstalling GPU drivers — skip `--host` and the
reboot:

```bash
git pull && ./uninstall.sh --yes && ./install.sh
```

## Measure it

A self-contained benchmark harness covers availability, latency (TTFT / tok/s), throughput under
concurrency, and an agent-level end-to-end benchmark through the Hermes gateway.

```bash
./benchmark.sh setup                                         # create venv, install deps
BENCH_BASE_URL=http://localhost:8000/v1 BENCH_MODEL=qwen3.6-35b-a3b \
  ./benchmark.sh run                                         # single-model perf
```

See [`03-benchmarking/README.md`](03-benchmarking/README.md) for the full tier breakdown and the
agent E2E benchmark.

## Sample app (EdgeMart)

**EdgeMart** is a sample Point-of-Sale demo (Grocery + Café experiences) with a 3D floor
simulator, an MCP server exposing POS data to the LLM agent, and an **Agent Chat** UI backed by
the Hermes gateway — a ready-made example of the local agent acting on simulated store data.

```bash
./install.sh demo setup     # agent + EdgeMart stack; then open http://localhost:8088 (Agent Chat tab)
```

It's a demonstration, not a real POS — keep its MQTT, vision, and UI endpoints on loopback and use
synthetic data only. Full setup, networking, and the loopback-only notes are in
[`06-demo-retailer/README.md`](06-demo-retailer/README.md).

## Repo layout notes

- Stage numbering (`01`, `02`, `03`, `06`) reflects setup order in the underlying sub-projects;
  `04`/`05` are reserved for future stages.
- `logs/` holds `install.sh` debug logs (one per run, timestamped); override with `--log-file` or
  disable with `--no-log`.
