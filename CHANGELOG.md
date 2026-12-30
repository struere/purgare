# Changelog

All notable changes to Purgare are documented here.

## 0.1.2 - 29 December 2026

- Renamed three private fields so that no method shares a hash slot with two of them. In native
  code `IsCleaning` is 2.05 times as fast, adding and detaching an item 1.20 times, and adding and
  removing one 1.09 times. Interpreted, `IsCleaning` is 1.14 times as fast and the rest within 2%
  (Apple M1, Lune 0.11.2, median of 3 processes).
- Rejected: `Delay` through the shared `runTrackedThread` that `Defer` uses. It saves a closure, but
  adding eight and cleaning them was 5% slower in native code and a tie interpreted.

- Fixed `Clean` returning before its only child scope was empty, when that child was already inside its
  own `Clean`. With two or more tasks it already finished the child first.
- `Set` with the object a key already holds is a no-op for every value, as documented. It threw when
  that object could only be cleaned by the function given the first time.

## 0.1.1 - 29 December 2026

- Reduced method dispatch on keyed Destroy replacement and tag reads during reverse scans. Refreshed both seven-library datasets.
- Error locations no longer depend on what the compiler inlines. `BindToRenderStep` raises its own error, and `resolveKindSlow()` (behind `Add` and `Set`) is variadic, which Luau never inlines, so its errors always name the file and line that called `Add` or `Set`. Messages are unchanged.
- Fixed two scopes sharing one pooled array after a parent was destroyed while a child was still inside its own `Clean()`, from the child's cleanup or while it yielded. Cleaning one of them then ran the other's tasks.
- Fixed a re-entrancy bug in `drain()`'s `KIND_CHILD` branch where a child cleanup calling `parent:Add(...)`, replacing its own key via `parent:Set(...)`, or detaching itself had `self._len` overwritten with `expectedLen`, dropping newly added tasks or corrupting `_dead`.
- Added `tests/Spec/errors_and_pooling.spec.luau` covering caller-line checks for every public validation error, pool hygiene across boundary sizes, errors, re-entrancy, pool overflow, oversized arrays, and self-cancelling threads, plus no-compaction duplicate `objIndex` removal.
- Rejected: returning the message from `resolveKindSlow()` and raising in `Add` and `Set`. Every form tried made native `keyed_replace` 6-10% slower. With every fix in this release, `keyed_replace` measures 0.955x native and 1.000x interpreted, and `extend_4x2_clean` 0.978x and 0.976x (median of 3 processes).

## 0.1.0 - 25 December 2026

Initial release of Purgare, part of [Struere](https://github.com/struere).

### Highlights
- **Core cleanup engine:** single packed flat array `[obj, kind, ...]` with integer dispatch tags, 7-field `false`-sentinel table layout (8-slot Luau `DUPTABLE`), and bounded LIFO pools for cleared backing arrays and key maps (`--!native`, `--!optimize 2`).
- **Deterministic LIFO teardown:** reverse acquisition order preserved across `Remove`, `Detach`, keyed `Set` replacements, and automatic amortized-O(1) compaction.
- **Error isolation & safety:** single `xpcall` per `Clean()` (shared across nested `Extend()` trees) with full tracebacks and safe method thunks, self-cancelling thread safety (`running`/`normal` threads defer cancellation instead of crashing), re-entrancy protection with infinite-loop guard, and leak-proof post-`Destroy()` auto-cleanup for async races.
- **Complete ergonomic API:** `Add` (with string method or zero-closure `(T) -> ()` disposer), `Set`/`Get`/`RemoveKey`/`DetachKey`, `Remove`/`Detach`, `Connect`/`Once`/`ConnectParallel`, zero-closure `BindToRenderStep`, `Construct`, `Clone`, auto-pruning `Spawn`/`Delay`/`Defer`, `AddPromise`, O(1) anonymous and keyed `Extend(key?)` child scopes, `AttachToInstance` (works before parenting and detects already-destroyed instances), `WrapClean`/`WrapDestroy`, `Count`/`IsCleaning`/`IsDestroyed`, and `Purgare.is`.
- **Adaptive O(1) large-cleaner indexing:** cleaners with `>= 32` items calling `Remove`/`Detach` lazily build a weak-keyed side-table index (**3.3×–3.5× faster than Trove** on 1,000-item removals) with zero cost on small or add-then-clean scopes.
- **Strict Luau types & release verification:** checked with `luau-lsp 1.70.1` (`0` errors on valid fixture, `18/18` expected errors on invalid fixture), Darklua minification, Argon `.rbxm` models, and 7-way P-core pinned benchmarks against Trove, Janitor, Maid, Broom, Cull, and Scythe.
