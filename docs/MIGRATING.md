# Migrating to Purgare

Purgare is designed as a drop-in upgrade from Trove, Janitor, Maid, Broom,
Cull, and Scythe. Most call sites map one-to-one, while removing common
teardown traps (non-LIFO order, leaked tasks after errors, self-cancelling
thread crashes, and post-destroy async leaks).

- [From Trove](#from-trove)
- [From Janitor](#from-janitor)
- [From Maid](#from-maid)
- [From Broom, Cull, or Scythe](#from-broom-cull-or-scythe)
- [Behavioural differences to watch](#behavioural-differences-to-watch)

## From Trove

| Trove | Purgare | Notes |
| --- | --- | --- |
| `Trove.new()` | `Purgare.new()` | 1 table allocation; lazy backing arrays. |
| `trove:Add(obj, method?)` | `cleaner:Add(obj, cleanup?)` | Also accepts a `(T) -> ()` disposer function with zero closure allocation. |
| `trove:Connect(sig, fn)` | `cleaner:Connect(sig, fn)` | Also adds `Once(sig, fn)` and `ConnectParallel(sig, fn)`. |
| `trove:BindToRenderStep(n, p, fn)` | `cleaner:BindToRenderStep(n, p, fn)` | Zero closure allocation. |
| `trove:Construct(cls, ...)` | `cleaner:Construct(cls, ...)` | Supports `.new`, functions, and callable tables. |
| `trove:Clone(inst)` | `cleaner:Clone(inst)` | Errors clearly if `Archivable = false`. |
| `trove:Remove(obj)` | `cleaner:Remove(obj)` | Also adds `Detach(obj)` to remove without cleaning. |
| `trove:Extend()` | `cleaner:Extend()` | O(1) parent-child unlink, zero closures, shared `xpcall`. |
| `trove:AttachToInstance(inst)` | `cleaner:AttachToInstance(inst)` | No `IsDescendantOf(game)` restriction; detects already-destroyed instances. |
| `trove:AddPromise(p)` | `cleaner:AddPromise(p)` | Silences unhandled rejection on the `:finally()` observer. |
| `trove:WrapClean()` | `cleaner:WrapClean()` | Also adds `WrapDestroy()`. |
| `trove:Clean()` | `cleaner:Clean()` | Strict LIFO, error-isolated, reusable. |
| `trove:Destroy()` | `cleaner:Destroy()` | Permanently seals the cleaner (see below). |

## From Janitor

| Janitor | Purgare | Notes |
| --- | --- | --- |
| `Janitor.new()` | `Purgare.new()` | |
| `Janitor.Is(v)` | `Purgare.is(v)` | |
| `janitor:Add(obj, method?)` | `cleaner:Add(obj, cleanup?)` | Omit `true` for functions; auto-detected. |
| `janitor:Add(obj, method?, index)` | `cleaner:Set(key, obj, cleanup?)` | Preserves strict LIFO order. |
| `janitor:AddObject(cls, _, _, ...)` | `cleaner:Construct(cls, ...)` | |
| `janitor:AddPromise(p)` | `cleaner:AddPromise(p)` | |
| `janitor:Get(index)` | `cleaner:Get(key)` | O(1). |
| `janitor:Remove(index)` | `cleaner:RemoveKey(key)` | Returns `boolean` (whether key existed). |
| `janitor:RemoveNoClean(index)` | `cleaner:DetachKey(key)` | Returns the detached object (or `nil`). |
| `janitor:LinkToInstance(inst)` | `cleaner:AttachToInstance(inst)` | Uses `Destroying`; safe on reparenting. |
| `janitor:LinkToInstances(...)` | Call `cleaner:AttachToInstance(inst)` per instance | Whichever destroys first tears down all. |
| `janitor:Cleanup()` | `cleaner:Clean()` | Reusable; strict LIFO; error-isolated. |
| `janitor:Destroy()` | `cleaner:Destroy()` | Seals cleaner; late async adds auto-clean. |

## From Maid

| Maid | Purgare | Notes |
| --- | --- | --- |
| `Maid.new()` | `Purgare.new()` | No `__index`/`__newindex` metatable proxy collisions with method names. |
| `maid:GiveTask(task)` | `cleaner:Add(task)` | Returns the task itself (typed `T`), not a numeric index. |
| `maid[key] = task` | `cleaner:Set(key, task)` | Any non-nil key is valid, including `"Destroy"` or `"Clean"`. |
| `maid[key] = nil` | `cleaner:Set(key, nil)` or `cleaner:RemoveKey(key)` | |
| `maid[key]` | `cleaner:Get(key)` | |
| `maid:GivePromise(p)` | `cleaner:AddPromise(p)` | |
| `maid:DoCleaning()` | `cleaner:Clean()` | Deterministic LIFO instead of hash iteration order. |
| `maid:Destroy()` | `cleaner:Destroy()` | Permanently seals the cleaner. |

## From Broom, Cull, or Scythe

- **Broom / Cull:** `Add`, `Set`, `Get`, `Remove`, `Extend`, `Clean`, and `Destroy` carry over directly, adding `Detach`/`DetachKey`, `Once`, `ConnectParallel`, auto-pruning `Spawn`/`Delay`/`Defer`, zero-closure custom disposers, self-cancelling thread safety, and single-`xpcall` error isolation with full tracebacks.
- **Scythe:** replaces integer scope handles (`Scythe.create()`, `Scythe.add(id, x)`, `Scythe.destroy(id)`) with standard OOP `Purgare` instances (`Purgare.new()`, `cleaner:Add(x)`, `cleaner:Destroy()`) that are garbage-collected normally if dropped and compose cleanly with other libraries expecting `:Destroy()`, while still outperforming Scythe in `--!native` on 8–64 item cleanups and `Connect` batches thanks to pooled flat backing arrays.

## Behavioural differences to watch

1. **`Clean()` vs `Destroy()`:**
   In Trove, `Destroy` is an alias for `Clean`. In Purgare, `Clean()` resets the cleaner for **reuse**, whereas `Destroy()` **permanently seals** it so any late async `Add`/`Connect`/`Spawn`/`Delay` immediately cleans or skips the late resource instead of leaking it. If you reuse a cleaner across states or rounds, call `Clean()`; when the owning entity is gone, call `Destroy()`.
2. **LIFO teardown order:**
   Trove cleans FIFO (oldest first); Maid and Janitor clean in arbitrary hash order. Purgare cleans **LIFO** (newest first), matching RAII / `defer` order: threads and connections added after an `Instance` are cancelled/disconnected before the `Instance` is destroyed.
3. **Errors warn instead of aborting `Clean()`:**
   If a test or caller previously relied on `pcall(cleaner.Clean, cleaner)` catching a throwing cleanup callback, note that Purgare isolates cleanup errors, logs a warning with a full traceback (`Purgare cleanup error:`), and guarantees all remaining tasks still run.
