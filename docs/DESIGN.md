# Purgare Design & Performance Findings

Purgare is a Roblox-compatible Luau cleanup and resource lifecycle library
(`src/init.luau`) built for [Struere](https://github.com/struere) and
designed to pair with [Nuntiare](https://github.com/struere/nuntiare).

Every optimization below preserves strict lifecycle guarantees that existing
libraries (Maid, Janitor, Trove, Broom, Cull, Scythe) trade away: deterministic
LIFO teardown order across arbitrary removals and key replacements, error
isolation with full tracebacks (including throwing `__index` proxies at
teardown), self-cancelling thread safety, auto-pruning of completed async tasks
(`Spawn`/`Delay`/`Defer`/`Once`/`AddPromise`), leak-proof post-`Destroy()`
handling for async races, re-entrancy safety, and zero reference retention.

## Architecture & Key Techniques

### 1. Seven-Field `false`-Sentinel Layout (Zero `__index` Fallthrough & Zero `Extend()` Rehash)
Following the same Luau hash-table layout findings documented in Nuntiare:

- Every `Purgare` instance has **7 fields** (7/8 load factor in an 8-slot Luau
  `DUPTABLE`): `_items`, `_len`, `_dead`, `_keys`, `_state`, `_parent`,
  `_parentSlot`.
- Absent references use `false` and `0` instead of `nil`, so every internal
  read hits the inline-cached slot directly with zero `__index` metatable
  fallthrough.
- Including `_parent` and `_parentSlot` directly in the 7-field template means
  `Extend()` child scopes **never** spill from 8 hash slots to 16 slots on
  creation.
- `_state` packs 3 bits (`STATE_CLEANING = 1`, `STATE_INDEXED = 2`,
  `STATE_DESTROYED = 4`) so the common alive/non-cleaning/unindexed path checks
  `state ~= 0` in one integer comparison (zero `bit32` calls on hot paths).

### 2. Pooled Packed Flat Array (`_items`) + Pooled Lazy Key Map (`_keys`)
- Purgare packs `[obj1, kind1, obj2, kind2, ...]` into **one contiguous array**
  (`_items`), initialized lazily on first insertion so empty cleaners allocate
  **1 table total**.
- Cleared `_items` arrays (whose peak length stayed `<= 256` slots, even across
  re-entrant `Clean()` growth) and cleared `_keys` hash tables are returned on
  `Clean()` and `Destroy()` to bounded LIFO pools (`hotItems` + up to 31
  overflow slots, `hotKeys` + up to 15 overflow slots). Both short-lived and
  reused cleaners pop pre-sized L1-hot buffers with **zero steady-state heap
  allocations and zero array/hash resizes** while retaining zero user
  references.
- Built-in cleanup strategies use integer tags (`KIND_FN = 1`, `KIND_DESTROY = 2`,
  `KIND_DISCONNECT = 3`, `KIND_THREAD = 4`, `KIND_CHILD = 5`,
  `KIND_RENDER_STEP = 6`, etc.). `Instance` and `:Destroy()` tables share
  `KIND_DESTROY`, and `RBXScriptConnection` and `:Disconnect()` tables share
  `KIND_DISCONNECT`, reducing `drain()`'s hot dispatch to 1–3 integer checks.
- Custom disposer functions (`cleaner:Add(handle, releaseFn)`) store `releaseFn`
  directly in the `kind` slot and invoke `releaseFn(handle)` with **zero
  closure allocation**. `BindToRenderStep` stores the step name with
  `KIND_RENDER_STEP` with **zero closure allocation**.

### 3. Single-`xpcall` Tree Drain, Safe Thunks & Batch `table.clear`
- `Clean()` wraps the entire `drain()` loop in **one `xpcall`** instead of `N`
  per-item `xpcall`s. `self._len` decrements before invoking each task so a
  throwing task warns with a full traceback and the retry loop resumes draining
  all remaining tasks in exact LIFO order.
- Re-entrancy step tracking and peak-length tracking in `drain()` only run when
  `self._len > expectedLen` (zero counter increments on non-re-entrant cleans).
- Single-item cleaners (`len == 2`) and `runSafe` invoke module-level thunks
  (`callDestroy`, `callDisconnect`) so even method lookup (`obj:Destroy()`)
  happens strictly inside `xpcall` and a throwing `__index` proxy can never
  escape error isolation or strand `STATE_CLEANING`.
- Instead of clearing `items[slot] = nil; items[len] = nil` twice per task
  inside `drain()`, `Clean()` calls `table.clear(items)` **once** at the end
  before returning `items` to the pool, eliminating `2 × N` array stores per
  cleanup while maintaining exact visibility and zero GC retention.
- `Extend()` children (`KIND_CHILD`) drain directly inside their parent's
  already-active `xpcall` (zero nested `xpcall`s across arbitrarily deep scope
  trees), keeping the child anchored on the parent stack until `child._len == 0`
  so an error inside a child finishes draining the child before continuing the
  parent.

### 4. Adaptive O(1) Large-Cleaner Indexing, Slot-Hint Detach & Amortized O(1) Compaction
- Small cleaners (`< 32` items) and add-then-clean large cleaners allocate **no**
  reverse object index.
- Once a cleaner with `>= 32` items (`_len >= 64`) calls `Remove(obj)` or
  `Detach(obj)`, Purgare lazily builds an `object -> slot` map in a weak-keyed
  module side-table (`objIndex`) and sets `STATE_INDEXED`:
  - Preserves the 7-field 8-slot `DUPTABLE` layout with zero overhead on
    unindexed cleaners.
  - Unique objects resolve in **O(1)** (`remove_500_of_1000` is **3.30×–3.50×
    faster than Trove**, and scales O(1) vs O(N)).
  - Duplicate objects map to `-1` and fall back to reverse scan so LIFO
    last-occurrence removal stays exact.
- `Spawn`, `Delay`, `Defer`, `Once`, and `AddPromise` all auto-detach once
  completed or settled (`Delay`/`Defer`/`Once`/`AddPromise` via O(1)
  `detachHint`), so long-lived cleaners never accumulate dead threads,
  connections, or promises.
- Removing an interior item immediately clears its slot (`items[slot] = false`,
  `items[slot + 1] = KIND_NONE`) so the removed object is immediately
  GC-eligible, and compacts in place once `dead >= 16` and `dead * 4 >= len`
  while preserving strict LIFO order and remapping surviving `_keys`,
  `objIndex`, and `KIND_CHILD._parentSlot` pointers.

### 5. Self-Cancelling Thread Safety, Already-Destroyed Instances & Leak-Proof `Destroy()`
- `cancelThread(t)` checks `coroutine.status(t)`: cancels `"suspended"`
  threads immediately, ignores `"dead"` threads, and defers a suspended-check
  cancel via `task.defer` for `"running"`/`"normal"` threads so a tracked thread
  calling `Clean()`/`Destroy()` on its own cleaner never crashes with
  `"cannot cancel thread"`.
- `AttachToInstance(instance)` works before parenting to `game`, supports
  multiple instances on one cleaner, and detects already-destroyed Roblox
  `Instance`s (where `Parent == nil` and setting `Parent` throws because it is
  locked), destroying the cleaner immediately instead of leaking.
- `Destroy()` permanently marks the cleaner destroyed so any late async
  addition immediately cleans or skips the late resource instead of leaking it.

## 7-Way Benchmark Results

Measured with [benchmarks/bench.luau](../benchmarks/bench.luau) pinned to
performance cores via [benchmarks/pinned.ps1](../benchmarks/pinned.ps1)
(`0x5555`), alternating library order, median of 11 rounds, checking exact
cleanup counts on every case. Purgare runs with full `xpcall` tracebacks and
strict LIFO on every workload; Trove, Janitor, Maid, and Broom baselines run
unprotected (no `pcall`/`xpcall`), while Cull and Scythe use `pcall` without
tracebacks.

### Native (`--!native`, `luneblox` — Roblox Server) — ms (lower is better)

| Workload | **Purgare** | Trove | Janitor | Maid | Broom | Cull | Scythe |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `new_clean_empty (50k)` | **4.715** | 6.688 | 8.473 | 10.624 | 5.683 | 6.653 | 2.529 |
| `add_fn_1_clean (20k)` | **5.385** | 5.758 | 6.553 | 9.799 | 5.687 | 8.797 | 3.738 |
| `add_fn_8_clean (5k × 8)` | **3.714** | 5.882 | 6.252 | 10.650 | 4.803 | 8.526 | 4.916 |
| `add_fn_64_clean (1k × 64)` | **3.801** | 7.316 | 9.834 | 13.900 | 4.848 | 9.596 | 6.605 |
| `add_destroy_8_clean (5k × 8)` | **5.249** | 7.699 | 8.222 | 12.103 | 5.906 | 9.900 | 6.652 |
| `connect_8_clean (5k × 8)` | **5.990** | 12.400 | 10.802 | 16.060 | 7.021 | 10.412 | 7.394 |
| `reuse_8_cycles (5k × 8)` | **5.442** | 7.535 | 5.530 | 10.155 | 3.938 | 7.157 | 6.843 |
| `keyed_replace (20k)` | **3.920** | n/a | 3.897 | 2.270 | n/a | 2.940 | n/a |
| `keyed_8_clean (5k × 8)` | **6.577** | n/a | 11.922 | 9.456 | n/a | 12.897 | n/a |
| `extend_4x2_clean (5k)` | **8.187** | 14.536 | n/a | n/a | n/a | 20.795 | n/a |
| `remove_mid_16 (2k × 16)` | **8.132** | 7.829 | n/a | n/a | n/a | n/a | n/a |
| `remove_500_of_1000 (20×)` | **7.085** | 24.197 | n/a | n/a | n/a | n/a | n/a |

### Interpreted (`lune` — Roblox Client) — ms (lower is better)

| Workload | **Purgare** | Trove | Janitor | Maid | Broom | Cull | Scythe |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `new_clean_empty (50k)` | **10.766** | 13.029 | 17.250 | 16.988 | 9.486 | 12.053 | 9.163 |
| `add_fn_1_clean (20k)` | **13.519** | 11.545 | 13.615 | 16.653 | 12.085 | 16.354 | 10.102 |
| `add_fn_8_clean (5k × 8)` | **12.516** | 12.370 | 12.662 | 20.128 | 10.624 | 14.672 | 9.776 |
| `add_fn_64_clean (1k × 64)` | **14.438** | 15.433 | 16.749 | 26.754 | 11.462 | 16.302 | 12.628 |
| `add_destroy_8_clean (5k × 8)` | **17.436** | 17.224 | 17.716 | 23.511 | 13.649 | 17.563 | 12.841 |
| `connect_8_clean (5k × 8)` | **16.973** | 23.420 | 18.167 | 27.924 | 13.934 | 17.580 | 13.744 |
| `reuse_8_cycles (5k × 8)` | **18.453** | 16.707 | 13.610 | 20.977 | 10.828 | 14.507 | 13.817 |
| `keyed_replace (20k)` | **9.909** | n/a | 8.169 | 4.729 | n/a | 6.485 | n/a |
| `keyed_8_clean (5k × 8)` | **21.927** | n/a | 22.551 | 18.879 | n/a | 23.329 | n/a |
| `extend_4x2_clean (5k)` | **29.933** | 29.306 | n/a | n/a | n/a | 35.491 | n/a |
| `remove_mid_16 (2k × 16)` | **26.996** | 18.015 | n/a | n/a | n/a | n/a | n/a |
| `remove_500_of_1000 (20×)` | **18.779** | 58.836 | n/a | n/a | n/a | n/a | n/a |
