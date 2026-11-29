# Mosh

Minimal, deterministic-first AI coding agent harness built natively on **[Mo](https://github.com/robertguss/mo)** (`mo 0.4.2`), **[MoDB](https://github.com/robertguss/modb)** (`modb 0.9.0`), **[Arvo](https://github.com/robertguss/arvo)** (`arvo v1`), and a pure safe Rust TUI/CLI (`#![forbid(unsafe_code)]`).

Mosh treats LLM tokens as scarce judgment bandwidth: deterministic code indexing, SHA-256 delta skipping, bounded line slicing, automatic format/check/test loops, 0-LLM span folding, and cache-prefix gating all run outside the model before a single completion is billed.

## Architecture Highlights

- **Single-File Substrate (`.mosh/state.modb`):** Unifies sessions, multi-turn message history (`mosh_messages`), append-only `Modb.Ledger` turn events, `Modb.Taint` Lethal Trifecta guards, Recon code graphs & Verified Memory (`Modb.Fts` BM25), two-tier checkpoints/worlds, durable prioritized `Steer`/`Queue` inbox items, and SHA-256 MCP server pins inside one ACID CoW B+Tree file.
- **Deterministic First (`Recon-in-MoDB` + Adaptive Uniforms):**
  - Compiler-exact `mo index --json` ingestion plus structural symbol/call/test extraction across **Mo+Arvo**, **Rust**, **TypeScript/React**, and **Python** via `Recon.Crawler` and SHA-256 delta caching.
  - Compact `PEEK ORIENTATION MAP` (`GET /api/orient`), synchronous reverse-caller impact footers, test-stem graph linking (`Graph.link_test`), and drift-checked **Verified Memory**.
  - Adaptive **Language Uniforms** auto-detecting formatters, checkers, test runners, and LSP servers (`mo lsp`, `rust-analyzer`, `typescript-language-server`, `pyright-langserver`).
- **Zero-Compaction Context Virtualization (`Shaper` + `Folio` + `CachePhysics`):**
  - Offloads oversized outputs losslessly into `mosh_blobs` + FTS5 (`Shaper`), returning compact outlines retrievable deterministically via `ctx_query`.
  - Folds completed spans with **zero LLM calls** via `Context.Folio`, cryptographically preserving `SECURITY_PINNED` / untrusted warnings so compaction never launders taint.
  - Anchors immutable system/tool prefixes (`CachePhysics`) and gates turns against exact 128-bit `Decimal` session USD budgets.
- **Multi-Turn Autonomous Daemon (`mo serve`):** `Runner.Loop` rehydrates full `mosh_messages` history and executes bounded multi-step tool loops (`run_until_paused`), drained continuously by `Daemon.Worker`.
- **Two-Tier Speculation & Mo-RLM:** Tier-1 pre-edit checkpoints (`/undo` & `world(action="undo")`), Tier-2 speculative `Modb.World` + git/directory projections with atomic Land/Drop and `Modb.Replay` selective undo, plus sandboxed recursive `sub_lm` queries and `mo sandbox-run` scripts (`ctx_query`).
- **Live Streaming & Multi-Provider Prompt Caching:** Real-time token deltas (`mosh.token.delta`), tool progress (`mosh.tool.start`/`mosh.tool.done`), and step telemetry streamed live over `mo serve` SSE to TUI, `mosh -p`, and the React companion UI, backed by pinned session Recon PEEK prompts and rolling Anthropic ephemeral `cache_control` breakpoints.
- **Seamless Governance Auto-Loading:** Discovering `AGENTS.md` / `SKILL.md` in touched paths automatically injects redacted instructions into context without pausing the turn.
- **Pure Safe Rust TUI/CLI & Arvo Companion UI:** 5-panel Ratatui TUI with live chunked SSE streaming and `Last-Event-ID` reconnects (`tui/`), paired with an Arvo Inertia v2 + React companion web UI (`web/frontend/`), Streamable HTTP MCP (`POST /mcp`), Mobrowse JSON-RPC bridge, and ACP adapters.

## Security Model

- **`CapSeal` Host-Pinned Secrets:** LLM credentials never enter prompt state or child environments and can only be injected into explicitly pinned API hosts.
- **Lethal Trifecta Defense (`Modb.Taint`):** Monotonically tracks secret access + untrusted external data per session and blocks hazardous outbound actions (`shell_network`, etc.).
- **Kernel Confinement & Capability Isolation:** Workspace path jail checks (`Confinement`), Landlock + Seccomp execution (`mo sandbox-run`), SHA-256 MCP tool-manifest rug-pull pinning (`McpClient`), and strictly `ReadFiles`-only `GET` API handlers.

## Verified Context ROI Benchmark

Measured across Mosh's 41 `.mo` source modules in [`scripts/benchmark_roi.py`](scripts/benchmark_roi.py):

- **PEEK Map + Bounded 40-line Slice vs. Naive Full-File Reads:** `4,462 B` vs. `222,734 B` (**98.0% reduction**).
- **Mosh PEEK + Bounded Slice + Shaped Output vs. Naive Reads + Raw Compiler Graph + Unshaped Trace:** `5,354 B` vs. `1,106,015 B` (**99.52% / 206.58x reduction**).

Reproduce locally:

```bash
python3 scripts/benchmark_roi.py
```

## Install (Homebrew)

```bash
brew tap robertguss/tap
brew install mosh
```

Or install directly without tapping first:

```bash
brew install robertguss/tap/mosh
```

*(Depends on `robertguss/tap/mo`, `robertguss/tap/modb`, and `robertguss/tap/arvo`, installed automatically. Prebuilt archives ship for Apple Silicon macOS and `x86_64` Linux; Intel macOS, ARM Linux, and `--HEAD` build from source with Rust + Node.)*

### Standalone Installer (Linux / macOS without Homebrew)

```bash
curl -fsSL https://raw.githubusercontent.com/robertguss/mosh/main/scripts/install.sh | sh
```

Installs SHA-256-verified `mo`, `modb`, `arvo`, and `mosh` into `~/.local/bin` and `~/.local/share` (supports `--prefix DIR`, `--skip-mo`, and `--*-version TAG`).

## Quick Start

Save an API key once (stored owner-only at `~/.config/mosh/env`, mode `0600`) or export `ANTHROPIC_API_KEY` / `GEMINI_API_KEY` / `OPENAI_API_KEY`:

```bash
mosh login
```

Then run **one command** inside any repository — Mosh automatically starts & stops a local daemon, indexes the codebase, and opens the chat TUI:

```bash
cd /path/to/any/repo
mosh
```

Or run a one-shot prompt cleanly from the terminal (prints answer + exact USD cost):

```bash
mosh -p "Inspect src/ and fix the failing test"
```

Inside the interactive chat TUI:
- Press `Enter` to send a prompt (`Shift+Enter`, `Alt+Enter`, or trailing `\` for multi-line prompts; bracketed multi-line paste supported)
- **Live Turn Control & Approvals:** Press `Esc` or `Ctrl+C` while running to cooperatively cancel mid-stream; type `/steer <note>` even while a turn is active; interactive confirmation modal (`y`/`a`/`n`) gates `shell`, `edit(delete)`, `world(land)`, and `mcp(call)` unless `--yes` is passed (security/jail/taint checks are never bypassed)
- **Autocomplete & Commands:** `/` slash and `@file`/`@symbol` popup (`Tab` to accept); `/diff [cp|staged|git]`, `/status`, `/compact`, `/cost`, `/speculate <task>`, `/mcp`, `/help`, `/sessions`, `/model <id|provider/id>`, `/undo [cp]`, `/steer <note>`, `/index`, `/refresh`, `/web`, `/clear`, `/quit`
- Input editing: `Left`/`Right`/`Home`/`End`/`Ctrl+A`/`Ctrl+E`/`Ctrl+W`/`Ctrl+U` + `Up`/`Down` prompt history
- Worlds panel (`Tab` to `3. Worlds`): `Up`/`Down` select, `v`/`Enter` view diff modal, `l` Land, `d` Drop; `PageUp`/`PageDown` scroll Chat; `Esc` / `Ctrl+C` exit

Optional standalone daemon & utility commands:

```bash
mosh --yes -p "..."                       # One-shot turn with interactive gates auto-approved (hard security checks stay enforced)
mosh speculate --branches 2 --land-winner "refactor parse module"  # Run parallel speculative branches & land verified winner
mosh doctor                               # Check toolchain binaries & saved credentials
mosh serve --port 7700 --data .           # Keep daemon + Arvo Web UI running at http://127.0.0.1:7700/app
mosh orient --refresh                     # Refresh Recon-in-MoDB index and print PEEK map
mosh run --session-id feat --steer "..."  # Enqueue async mid-turn steer to a running session
```

Install the Rust CLI/TUI from source:

```bash
cd tui
cargo build --release
cp target/release/mosh ~/.local/bin/mosh
```

Build the Arvo companion React frontend:

```bash
cd web/frontend
npm install
npm run build
```

## HTTP, SSE, MCP & Arvo Endpoints

| Method & Path | Capability / Role | Description |
| :--- | :--- | :--- |
| `GET /health` | Pure | Daemon health check (`{"ok":true,"service":"mosh"}`) |
| `GET /api/orient` | `ReadFiles`-only | Adaptive Uniform detection + `PEEK ORIENTATION MAP` |
| `POST /api/index` | `Files` + `Command` | Runs `Recon.Crawler` across workspace sources & publishes `mosh.recon.indexed` SSE |
| `GET /api/sessions` | `ReadFiles`-only | Lists persisted sessions |
| `POST /api/sessions` | `Files` | Creates a session in `.mosh/state.modb` |
| `POST /api/sessions/:id/config` | `Files` | Updates session root model / provider (`mosh.session.updated` SSE) |
| `GET /api/sessions/:id/checkpoints` | `ReadFiles`-only | Lists Tier-1 SHA-256 pre-edit checkpoints for the session |
| `POST /api/sessions/:id/undo` | `Files` | Restores explicit or latest Tier-1 checkpoint (`mosh.checkpoint.undone` SSE) |
| `GET /api/sessions/:id/events` | `ReadFiles`-only | Lists persisted session `TurnEvent` records |
| `GET /api/sessions/:id/messages` | `ReadFiles`-only | Lists persisted session `TurnMessage` history |
| `GET /api/sessions/:id/stream` | `ReadFiles`-only | Live chunked WHATWG SSE stream (`mosh.token.delta`, `mosh.tool.*`, `mosh.turn`) honoring `Last-Event-ID` |
| `POST /api/sessions/:id/inbox` | `Files` | Advisory-locked `steer` or `queue` prompt enqueue (`mosh.inbox` SSE) |
| `POST /api/sessions/:id/run` | `Files` + `Network` + `Env` | Synchronous multi-step turn supporting `WaitingApproval` pause & lock-free cancel |
| `POST /api/sessions/:id/cancel` | `Files` | Writes lock-free cancellation signal checked mid-stream (`mosh.turn.cancelling`) |
| `GET /api/sessions/:id/approvals` | `ReadFiles`-only | Lists pending and decided tool confirmation requests |
| `POST /api/sessions/:id/approvals/:aid` | `Files` + `Network` + `Env` | Records `allow_once` / `allow_session` / `deny` and resumes turn execution |
| `POST /api/sessions/:id/fold` | `Files` | Deterministic turn-boundary 0-LLM `Context.Folio` compaction (`/compact`) |
| `GET /api/sessions/:id/cost` | `ReadFiles`-only | Exact 128-bit USD breakdown, cache hit %, and estimated cache savings |
| `GET /api/sessions/:id/checkpoints/:cp_id/diff` | `ReadFiles`-only | Renders unified diff against Tier-1 checkpoint (`latest` or ID) |
| `GET /api/git/status`, `/api/git/diff` | `Command` | Working tree summary and unstaged/staged unified diffs |
| `GET /api/complete?q=...` | `ReadFiles`-only | Fuzzy Recon-in-MoDB `@file` and `@symbol` autocomplete |
| `GET /api/mcp/servers`, `POST /api/mcp/approve` | `ReadFiles` / `Files`+`Network` | Lists `.mosh/mcp.json` servers and pins live manifest SHA-256 digests |
| `POST /api/sessions/:id/speculate`, `GET .../speculations` | `Files`+`Command` / `ReadFiles` | Opens coordinated parallel isolated branches for experimentation |
| `POST /api/worlds/:id/run`, `GET /api/worlds/:id/diff` | `Files`+`Network`+`Command` / `ReadFiles` | Runs an isolated world turn across worker threads and diffs changes |
| `POST /internal/sse` | `Env` | Authenticated loopback-only live SSE broadcast bridge for `mo serve` workers |
| `GET /api/worlds` | `ReadFiles`-only | Lists speculative worlds & workspace projections |
| `POST /api/worlds/:id/land` | `Files` + `Command` | Atomically lands speculative world changes & drops sibling branches if speculation |
| `POST /api/worlds/:id/drop` | `Files` + `Command` | Discards speculative world cleanly & emits `mosh.world.dropped` SSE |
| `POST /api/extensions/approve` | `Files` | Admin/owner capability approval for hot-loaded extensions |
| `POST /mcp` | Streamable HTTP MCP | Exposes `mosh_orient`, `mosh_impact`, `mosh_search_memory`, `mosh_worlds`, `mosh_steer` |
| `GET /app`, `/app/recon`, `/app/worlds` | Arvo Inertia v2 | Interactive React workbench (live approvals banner, cancel, world diffs, Land Winner) |
| `GET /app/search?q=...` | `ReadFiles`-only | Full-text MoDB BM25 Verified Memory search |
| `GET /app/backup` | `ReadFiles`-only | Verifies full `Modb.Ledger` hash chain before streaming `state.modb` (`X-Mosh-Audit-Verified: true`) |

## Verification

Run the full test and live daemon smoke suite:

```bash
# 1. Format & typecheck Mo daemon
mo format $(find src tests -name '*.mo' | sort)
mo check src/main.mo

# 2. All Mo verification suites + 500-seed statechart chaos simulator
for t in tests/test-wave1.mo tests/test-wave2.mo tests/test-wave3.mo tests/test-wave4.mo tests/test-wave5.mo tests/test-wave6.mo tests/test-wave7.mo tests/test-sim-statechart.mo; do
  mo test "$t"
done

# 3. Pure safe Rust checks & tests
(cd tui && cargo fmt --all -- --check && cargo clippy --all-targets --all-features -- -D warnings && cargo test --all-targets)

# 4. Arvo companion frontend build
(cd web/frontend && npm run build)

# 5. Live isolated `mo serve` <-> `mosh` E2E smoke test
bash scripts/e2e_live_daemon.sh
```
