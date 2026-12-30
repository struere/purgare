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
  `DUPTABLE`): `_items`, `_size`, `_dead`, `_named`, `_state`, `_parent`,
  `_parentIndex`.
- Absent references use `false` and `0` instead of `nil`, so every internal
  read hits the inline-cached slot directly with zero `__index` metatable
  fallthrough.
- Including `_parent` and `_parentIndex` directly in the 7-field template means
  `Extend()` child scopes **never** spill from 8 hash slots to 16 slots on
  creation.
- `_state` packs 3 bits (`STATE_CLEANING = 1`, `STATE_INDEXED = 2`,
  `STATE_DESTROYED = 4`) so the common alive/non-cleaning/unindexed path checks
  `state ~= 0` in one integer comparison (zero `bit32` calls on hot paths).
- `_size`, `_named` and `_parentIndex` are named so that no method [shares a hash slot](https://github.com/struere/discere/blob/main/docs/FINDINGS.md#keep-method-names-out-of-a-crowded-hash-slot)
  with two fields.

### 2. Pooled Packed Flat Array (`_items`) + Pooled Lazy Key Map (`_named`)
- Purgare packs `[obj1, kind1, obj2, kind2, ...]` into **one contiguous array**
  (`_items`), initialized lazily on first insertion so empty cleaners allocate
  **1 table total**.
- Cleared `_items` arrays (whose peak length stayed `<= 256` slots, even across
  re-entrant `Clean()` growth) and cleared `_named` hash tables are returned on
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
  per-item `xpcall`s. `self._size` decrements before invoking each task so a
  throwing task warns with a full traceback and the retry loop resumes draining
  all remaining tasks in exact LIFO order.
- Re-entrancy step tracking and peak-length tracking in `drain()` only run when
  `self._size > expectedLen` (zero counter increments on non-re-entrant cleans).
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
  trees), keeping the child anchored on the parent stack until `child._size == 0`
  so an error inside a child finishes draining the child before continuing the
  parent.

### 4. Adaptive O(1) Large-Cleaner Indexing, Slot-Hint Detach & Amortized O(1) Compaction
- Small cleaners (`< 32` items) and add-then-clean large cleaners allocate **no**
  reverse object index.
- Once a cleaner with `>= 32` items (`_size >= 64`) calls `Remove(obj)` or
  `Detach(obj)`, Purgare lazily builds an `object -> slot` map in a weak-keyed
  module side-table (`objIndex`) and sets `STATE_INDEXED`:
  - Preserves the 7-field 8-slot `DUPTABLE` layout with zero overhead on
    unindexed cleaners.
  - Unique objects resolve in **O(1)** (`remove_500_of_1000` is **3.29×–3.58×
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
  while preserving strict LIFO order and remapping surviving `_named`,
  `objIndex`, and `KIND_CHILD._parentIndex` pointers.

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

For small reverse scans, compare the object before loading its cleanup tag.
A matching tombstone still fails the tag check. Top-of-stack keyed Destroy
replacement publishes the new value before calling the protected thunk,
so a reentrant cleanup sees the replacement. A separate first-drain path
gave mixed small-scope results and was discarded.

### Error levels, child re-entrancy, and compiler health

- `resolveKindSlow()` raises at level 3, the caller of `Add` or `Set`. It takes an
  unused `...` because Luau never inlines a variadic function; inlining would remove
  a stack level and lose the caller's line. Returning the message and raising in
  `Add` and `Set` was 6-10% slower on native `keyed_replace` in every form tried.
- `drain()` puts a child scope back in its parent's slot while the child drains. A
  child cleanup can add to the parent, replace the child or detach it, so afterwards
  `drain()` checks that the child's `_parentIndex` is still that slot. A callback that
  takes a child out of its slot goes through `clearSlot()` or the in-place replacement
  in `Set`, and `drain()` itself resets the field once the child is finished. Comparing the slot's contents
  instead cost 5-7% on native `extend_4x2_clean`.
- Known limit: if a child's cleanup detaches or replaces its own scope while the parent
  is cleaning, and then throws, the child's remaining tasks do not run. The retry finds
  a child only through its parent's slot.
- The compiler skips no function and reports no lowering or register-allocation errors.
- There is no native speedup check in the gate: the work is mostly tables, calls and
  coroutines (about 2-3x native), too small a ratio to test reliably.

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
| `new_clean_empty (50k)` | **3.771** | 5.165 | 6.282 | 7.969 | 4.494 | 5.253 | 2.025 |
| `add_fn_1_clean (20k)` | **4.026** | 4.344 | 4.907 | 7.235 | 4.239 | 6.537 | 2.780 |
| `add_fn_8_clean (5k × 8)` | **2.906** | 4.364 | 5.040 | 7.812 | 3.395 | 6.320 | 3.659 |
| `add_fn_64_clean (1k × 64)` | **2.939** | 5.483 | 6.893 | 10.548 | 3.410 | 7.652 | 5.126 |
| `add_destroy_8_clean (5k × 8)` | **3.949** | 5.566 | 5.479 | 8.836 | 4.367 | 7.263 | 5.019 |
| `connect_8_clean (5k × 8)` | **4.641** | 9.070 | 7.898 | 12.042 | 5.302 | 7.791 | 5.722 |
| `reuse_8_cycles (5k × 8)` | **4.191** | 5.598 | 4.234 | 7.722 | 2.961 | 5.357 | 5.272 |
| `keyed_replace (20k)` | **2.792** | n/a | 3.031 | 1.733 | n/a | 2.269 | n/a |
| `keyed_8_clean (5k × 8)` | **5.055** | n/a | 7.924 | 6.954 | n/a | 9.580 | n/a |
| `extend_4x2_clean (5k)` | **6.216** | 10.641 | n/a | n/a | n/a | 14.814 | n/a |
| `remove_mid_16 (2k × 16)` | **5.951** | 5.917 | n/a | n/a | n/a | n/a | n/a |
| `remove_500_of_1000 (20×)` | **5.117** | 18.329 | n/a | n/a | n/a | n/a | n/a |

### Interpreted (`lune` — Roblox Client) — ms (lower is better)

| Workload | **Purgare** | Trove | Janitor | Maid | Broom | Cull | Scythe |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `new_clean_empty (50k)` | **7.986** | 9.547 | 14.463 | 12.460 | 7.273 | 9.088 | 7.026 |
| `add_fn_1_clean (20k)` | **9.984** | 8.521 | 8.912 | 12.482 | 8.905 | 11.899 | 7.513 |
| `add_fn_8_clean (5k × 8)` | **9.421** | 9.201 | 9.037 | 15.054 | 7.803 | 10.931 | 7.519 |
| `add_fn_64_clean (1k × 64)` | **11.121** | 11.587 | 12.530 | 20.316 | 8.708 | 12.449 | 9.878 |
| `add_destroy_8_clean (5k × 8)` | **13.021** | 12.660 | 12.979 | 17.329 | 10.038 | 12.976 | 9.412 |
| `connect_8_clean (5k × 8)` | **12.456** | 17.434 | 13.408 | 20.219 | 10.300 | 12.871 | 10.131 |
| `reuse_8_cycles (5k × 8)` | **13.539** | 12.058 | 10.020 | 15.866 | 8.203 | 10.659 | 10.290 |
| `keyed_replace (20k)` | **6.560** | n/a | 6.089 | 3.406 | n/a | 4.504 | n/a |
| `keyed_8_clean (5k × 8)` | **16.261** | n/a | 16.666 | 14.202 | n/a | 17.304 | n/a |
| `extend_4x2_clean (5k)` | **22.299** | 21.472 | n/a | n/a | n/a | 25.901 | n/a |
| `remove_mid_16 (2k × 16)` | **19.068** | 13.253 | n/a | n/a | n/a | n/a | n/a |
| `remove_500_of_1000 (20×)` | **13.889** | 45.702 | n/a | n/a | n/a | n/a | n/a |
