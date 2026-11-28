# Mosh

Mosh (`mosh`) is a minimal, deterministic-first AI coding agent harness built on **Mo v0.3.0** (`/home/exedev/code/mo`), **MoDB v0.9.0** (`/home/exedev/code/modb`), and **Arvo v1** (`/home/exedev/Projects/arvo`).

## Architecture Highlights
- **Single-File Substrate (`.mosh/state.modb`):** Sessions, append-only `Modb.Ledger` turn events, `Modb.Taint` Lethal Trifecta tracking, Recon code graph & verified project memory, checkpoints, and durable inbox queues in one crash-safe CoW B+Tree file.
- **Deterministic First:** Compiler-exact AST/call/test graph indexing (`mo index`), synchronous impact footers, auto format->check->targeted-test loops, 0-LLM deterministic context folding (`Folio`), and cache-physics turn gating.
- **Zero Compaction Context Virtualization:** Lossless full-output offloading (`Shaper`), deterministic span folding, and Mo-RLM (`ctx_query` + budget-capped `sub_lm_query`).
- **Two-Tier Isolation:** Tier-1 lightweight checkpoints and Tier-2 speculative `Modb.World` + isolated workspace projections + `Modb.Replay` selective undo.
- **Multi-Provider Cache-Aware Streaming:** Anthropic, Gemini, and OpenAI-compatible (OpenRouter, DeepSeek, xAI, Ollama/llama.cpp, OpenAI) SSE clients with exact 128-bit `Decimal` pricing.
- **Minimal Lean Core + Confinement:** 7 native tools (`orient`, `symbol`, `edit`, `refactor`, `verify`, `ctx_query`, `shell`), progressive `SKILL.md` & ancestor `AGENTS.md` discovery, `CapSeal` secret mediation, Landlock+Seccomp script sandboxing (`mo sandbox-run`), pure safe Rust TUI/CLI (`tui/`), and Arvo companion UI (`web/`).
