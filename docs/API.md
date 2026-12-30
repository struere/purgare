# Purgare API

- [Module](#module)
- [Tracking and keys](#tracking-and-keys)
- [Removal and ownership transfer](#removal-and-ownership-transfer)
- [Signals and engine bindings](#signals-and-engine-bindings)
- [Construction and cloning](#construction-and-cloning)
- [Tasks and promises](#tasks-and-promises)
- [Scopes and instance attachment](#scopes-and-instance-attachment)
- [Lifecycle and introspection](#lifecycle-and-introspection)
- [Auto-detection rules](#auto-detection-rules)
- [Exported types](#exported-types)

## Module

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Purgare = require(ReplicatedStorage.Purgare)
```

| Member | Meaning |
| --- | --- |
| `Purgare.new()` | Creates a new empty `Purgare` cleaner (1 table allocation; backing arrays allocate lazily on first insertion). |
| `Purgare.is(value)` | Returns `true` if `value` is a `Purgare` instance, `false` otherwise. |
| `Purgare.VERSION` | Version string (e.g. `"0.1.2"`). |

## Tracking and keys

| Method | Meaning |
| --- | --- |
| `cleaner:Add(object, cleanup?)` | Tracks `object` and returns it with its exact Luau type `T`. When `cleanup` is omitted, Purgare auto-detects the teardown action (see [Auto-detection rules](#auto-detection-rules)). Pass a `string` method name to call `object[cleanup](object)`, or a `(T) -> ()` disposer function to call `cleanup(object)` with zero closure allocation. |
| `cleaner:Set(key, object, cleanup?)` | Tracks `object` under `key` (any non-nil value: string, number, Instance, table) and returns it. If `key` already holds a different task, the old task is cleaned and the new one is placed at the top of the LIFO stack. Re-setting the exact same object with `cleanup == nil` is a no-op. Passing `object == nil` removes and cleans `key`. |
| `cleaner:Get(key)` | Returns the object currently tracked under `key`, or `nil` if absent. O(1). |

If `object` is not cleanable (or `cleanup` names a missing/non-function method), `Add` and `Set` raise immediately at registration time rather than failing later during teardown. On `Set`, validation runs before replacing the existing task so an invalid replacement never destroys the old task.

```lua
local cleaner = Purgare.new()

-- Auto-detected types
local part = cleaner:Add(Instance.new("Part"))
cleaner:Add(function()
	print("cleaned")
end)

-- Custom method name
cleaner:Add(animTrack, "Stop")

-- Zero-closure custom disposer (even works on primitive handles)
local slotId = cleaner:Add(acquireSlot(), releaseSlot)

-- Keyed slots: replacing "weapon" cleans the previous model immediately
cleaner:Set("weapon", swordTemplate:Clone())
cleaner:Set("weapon", bowTemplate:Clone())
cleaner:Set("weapon", nil) -- cleans bow and removes key
```

## Removal and ownership transfer

| Method | Meaning |
| --- | --- |
| `cleaner:Remove(object)` | Removes the most recently added occurrence of `object` and cleans it. Returns `true` if found, `false` otherwise. |
| `cleaner:RemoveKey(key)` | Removes the task registered under `key` in O(1) and cleans it. Returns `true` if `key` existed. |
| `cleaner:Detach(object)` | Removes the most recently added occurrence of `object` **without** cleaning it (ownership transfer). Returns `true` if found. |
| `cleaner:DetachKey(key)` | Removes the task registered under `key` in O(1) **without** cleaning it, and returns the detached object (or `nil`). |

If a keyed object is removed via `Remove(obj)` or `Detach(obj)`, its key in `Get(key)` is cleared automatically. Removed interior slots are cleared immediately (`false`) so the removed object is GC-eligible right away without waiting for compaction or `Clean()`. Cleaners with 32 or more items lazily activate an O(1) weak-keyed object index on first `Remove`/`Detach`.

```lua
local function buildRig(template: Model): Model
	local tx = Purgare.new()
	local rig = tx:Clone(template)
	local slot = tx:Add(acquireBuildBuffer(), releaseBuildBuffer)

	-- Setup succeeded: transfer ownership of `rig` out of the transaction.
	tx:Detach(rig)
	tx:Destroy() -- releases `slot`, leaves `rig` intact
	return rig
end
```

## Signals and engine bindings

| Method | Meaning |
| --- | --- |
| `cleaner:Connect(signal, fn)` | Connects `fn` to an `RBXScriptSignal`, [Nuntiare](https://github.com/struere/nuntiare) `Signal<T...>`, or any signal with `:Connect(fn)`, and tracks the returned connection. |
| `cleaner:Once(signal, fn)` | Connects a one-shot listener via `:Once(fn)`. Automatically detaches from the cleaner in O(1) once fired (zero dead connection retention) and disconnects if the cleaner tears down before firing. |
| `cleaner:ConnectParallel(signal, fn)` | Connects `fn` via `:ConnectParallel(fn)` (for Parallel Luau Actors) and tracks the connection. |
| `cleaner:BindToRenderStep(name, priority, fn)` | Calls `RunService:BindToRenderStep(name, priority, fn)` and tracks `name` to call `RunService:UnbindFromRenderStep(name)` on cleanup with zero closure allocation. |

```lua
cleaner:Connect(RunService.Heartbeat, function(dt: number)
	step(dt)
end)

cleaner:Once(humanoid.Died, function()
	onDeath()
end)

cleaner:BindToRenderStep("CameraRig", Enum.RenderPriority.Camera.Value, updateCamera)
```

## Construction and cloning

| Method | Meaning |
| --- | --- |
| `cleaner:Construct(class, ...)` | Constructs an object by calling `class.new(...)` (when `class` is a table with `.new`) or `class(...)` (for functions and callable tables), tracks it via `Add`, and returns it with its concrete type `T`. |
| `cleaner:Clone(instance)` | Calls `instance:Clone()`, tracks the clone, and returns it with its concrete `Instance` subclass type. Raises `"Purgare: Clone failed (Instance is not Archivable)"` if `:Clone()` returns `nil`. |

```lua
local controller = cleaner:Construct(WeaponController, player, config)
local fx = cleaner:Clone(ReplicatedStorage.Assets.SlashFX)
```

## Tasks and promises

| Method | Meaning |
| --- | --- |
| `cleaner:Spawn(fn, ...)` | Runs `fn(...)` via `task.spawn` (zero closure allocation). If `fn` finishes synchronously without yielding, nothing is retained. If it yields, the thread is cancelled on cleanup and auto-detaches when completed. |
| `cleaner:Delay(seconds, fn, ...)` | Schedules `fn(...)` via `task.delay`. Cancelled if cleaned before completion; auto-detaches in O(1) once completed. |
| `cleaner:Defer(fn, ...)` | Schedules `fn(...)` via `task.defer` (zero closure allocation). Cancelled if cleaned before completion; auto-detaches in O(1) once completed. |
| `cleaner:AddPromise(promise)` | Tracks a pending Promise (`getStatus`, `finally`, `cancel`). Cancels it on cleanup if still `"Started"`, skips already-settled promises, and auto-detaches in O(1) via `:finally()` once settled (chaining `:catch` on the observer to prevent unhandled rejection warnings). |

All task helpers isolate errors via `xpcall`, warn with a traceback (`Purgare task error:`), and still auto-detach on error. A tracked thread that calls `cleaner:Clean()` or `cleaner:Destroy()` on its own cleaner never crashes with `"cannot cancel thread"`: cancellation is safely deferred so it cancels only if the thread yields again and is a no-op if the thread returns.

```lua
-- Self-cancelling timeout: safe in Purgare (crashes in Trove/Janitor/Maid).
cleaner:Delay(5, function()
	cleaner:Destroy()
end)
```

## Scopes and instance attachment

| Method | Meaning |
| --- | --- |
| `cleaner:Extend(key?)` | Creates a child `Purgare` linked in O(1) with zero closure allocation. When `key` is given, stores the child under `key` (destroying any previous task at `key` first), ideal for swappable UI tabs, states, or equipped tools. Parent `Clean()` and `Destroy()` cascade to children in LIFO order inside the parent's active `xpcall`. Independent `child:Destroy()` unlinks from the parent (and clears `key`) in O(1). `parent:Detach(child)` or `parent:DetachKey(key)` makes the child independent without destroying it. |
| `cleaner:AttachToInstance(instance)` | Connects `instance.Destroying` to `cleaner:Destroy()`. Works before `instance` is parented to `game`, detects already-destroyed instances immediately, and disconnects automatically if the cleaner tears down first. Calling `AttachToInstance` for multiple instances tears down when the first instance is destroyed and disconnects the rest. |
| `cleaner:WrapClean()` | Returns a `() -> ()` closure calling `cleaner:Clean()`. |
| `cleaner:WrapDestroy()` | Returns a `() -> ()` closure calling `cleaner:Destroy()`. |

```lua
local characterScope = Purgare.new()
characterScope:AttachToInstance(character)

-- Named child scope: calling Extend("ability") again automatically destroys the previous one.
local dashScope = characterScope:Extend("ability")
dashScope:BindToRenderStep("DashFX", Enum.RenderPriority.Camera.Value, updateDash)
dashScope:Delay(0.4, function()
	dashScope:Destroy()
end)
```

## Lifecycle and introspection

| Method | Meaning |
| --- | --- |
| `cleaner:Clean()` | Runs all tracked tasks in strict **LIFO** (reverse acquisition) order with `xpcall` error isolation and re-entrancy safety, then releases internal backing arrays to the pool while keeping `cleaner` alive and reusable. |
| `cleaner:Destroy()` | Permanently seals the cleaner, detaches from any parent scope, cleans all remaining tasks, and drops backing storage. Idempotent. Any late async `Add`, `Set`, `Connect`, `Once`, `ConnectParallel`, `BindToRenderStep`, `Construct`, `Clone`, `Spawn`, `Delay`, `Defer`, `AddPromise`, `Extend`, or `AttachToInstance` on a destroyed cleaner immediately cleans or skips the late resource instead of leaking it. |
| `cleaner:Count()` | Returns the exact number of currently live tracked tasks. O(1). |
| `cleaner:IsCleaning()` | Returns `true` while `Clean()` is executing. |
| `cleaner:IsDestroyed()` | Returns `true` after `Destroy()` has been called. |

### Re-entrancy and error isolation guarantees

- **Recursive `Clean()`:** calling `Clean()` from inside a cleanup callback is a safe no-op.
- **Calling `Destroy()` during `Clean()`:** marks the cleaner destroyed; remaining tasks still finish draining, and backing storage is released once `Clean()` completes.
- **Adding during `Clean()`:** tasks added during `Clean()` are drained in LIFO order before `Clean()` returns, up to a 10,000-step re-entrancy guard against infinite loops.
- **Removing/detaching during `Clean()`:** removing or detaching an earlier pending task skips it so it is never cleaned twice (or cleaned at all when detached).
- **Throwing cleanup callbacks:** every error warns with a full stack trace (`Purgare cleanup error:`) and never skips remaining tasks or leaves `IsCleaning()` stuck `true`. Even a throwing `__index` metamethod accessed at teardown is caught inside `xpcall`.

## Auto-detection rules

When `cleanup` is omitted in `Add(object)` or `Set(key, object)`, Purgare inspects `object` in this order:

1. `function` → `object()`
2. `table` (safely handling custom `__index` function proxies):
   1. `Destroy` → `object:Destroy()`
   2. `Disconnect` → `object:Disconnect()`
   3. `destroy` → `object:destroy()`
   4. `disconnect` → `object:disconnect()`
   5. `Clean` → `object:Clean()`
   6. `Cleanup` → `object:Cleanup()`
   7. `DoCleaning` → `object:DoCleaning()`
   8. `cancel` → `object:cancel()`
   9. `Cancel` → `object:Cancel()`
   10. Metatable `__call` → `object()`
3. `thread` → safe `task.cancel` (deferred if `"running"` or `"normal"`, no-op if `"dead"`)
4. `userdata`:
   - `Instance` → `object:Destroy()`
   - `RBXScriptConnection` → `object:Disconnect()`
   - Custom userdata exposing any of the table cleanup methods above

## Exported types

```lua
export type Connection = {
	Connected: boolean,
	Disconnect: (self: any) -> (),
}

export type Connectable<T...> = {
	Connect: (self: any, callback: (T...) -> ()) -> any,
}

export type Onceable<T...> = {
	Once: (self: any, callback: (T...) -> ()) -> any,
}

export type ParallelConnectable<T...> = {
	ConnectParallel: (self: any, callback: (T...) -> ()) -> any,
}

export type CleanupMethod<T = any> = string | ((T) -> ())
export type Constructible<T, A...> = { new: (A...) -> T } | (A...) -> T
export type PromiseLike = {
	getStatus: (self: any) -> string,
	finally: (self: any, fn: (...any) -> ...any) -> any,
	cancel: (self: any) -> (),
}
export type Purgare = { ... }
export type PurgareModule = {
	VERSION: string,
	new: () -> Purgare,
	is: (value: unknown) -> boolean,
}
```
