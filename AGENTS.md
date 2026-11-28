# Mosh Repository Conventions

- All `.mo` modules in `src/` follow hyphen-case filenames matching CapCase module names (`E0035`), e.g. `src/context/cache-physics.mo` -> `module Mosh.Context.CachePhysics` (or `src/` entry root -> check `mo check` module resolution!).
- Keep deterministic logic, formatting, graph indexing, impact calculation, cost accounting, and invariant checks in deterministic Mo/Rust code — never spend LLM tokens on deterministic work.
- All stateful operations must have fake-capability deterministic tests runnable under `mo test`.
- Keep Rust TUI/CLI code under `tui/` `#![forbid(unsafe_code)]`, `unwrap_used = "deny"`, clean under `cargo clippy -- -D warnings`.
