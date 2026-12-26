# Changelog

All notable changes to Purgare are documented here.

## Unreleased

- Reduced method dispatch on keyed Destroy replacement and tag reads during reverse scans. Refreshed both seven-library datasets.

## 0.1.0 - 25 December 2026

Initial release of Purgare, part of [Struere](https://github.com/struere).

### Highlights
- **Core cleanup engine:** single packed flat array `[obj, kind, ...]` with integer dispatch tags, 7-field `false`-sentinel table layout (8-slot Luau `DUPTABLE`), and bounded LIFO pools for cleared backing arrays and key maps (`--!native`, `--!optimize 2`).
- **Deterministic LIFO teardown:** reverse acquisition order preserved across `Remove`, `Detach`, keyed `Set` replacements, and automatic amortized-O(1) compaction.
- **Error isolation & safety:** single `xpcall` per `Clean()` (shared across nested `Extend()` trees) with full tracebacks and safe method thunks, self-cancelling thread safety (`running`/`normal` threads defer cancellation instead of crashing), re-entrancy protection with infinite-loop guard, and leak-proof post-`Destroy()` auto-cleanup for async races.
- **Complete ergonomic API:** `Add` (with string method or zero-closure `(T) -> ()` disposer), `Set`/`Get`/`RemoveKey`/`DetachKey`, `Remove`/`Detach`, `Connect`/`Once`/`ConnectParallel`, zero-closure `BindToRenderStep`, `Construct`, `Clone`, auto-pruning `Spawn`/`Delay`/`Defer`, `AddPromise`, O(1) anonymous and keyed `Extend(key?)` child scopes, `AttachToInstance` (works before parenting and detects already-destroyed instances), `WrapClean`/`WrapDestroy`, `Count`/`IsCleaning`/`IsDestroyed`, and `Purgare.is`.
- **Adaptive O(1) large-cleaner indexing:** cleaners with `>= 32` items calling `Remove`/`Detach` lazily build a weak-keyed side-table index (**3.3×–3.5× faster than Trove** on 1,000-item removals) with zero cost on small or add-then-clean scopes.
- **Strict Luau types & release verification:** checked with `luau-lsp 1.70.1` (`0` errors on valid fixture, `18/18` expected errors on invalid fixture), Darklua minification, Argon `.rbxm` models, and 7-way P-core pinned benchmarks against Trove, Janitor, Maid, Broom, Cull, and Scythe.
