# Purgare

*Purgare*, Latin "to cleanse". Fast, strictly typed cleanup and resource
lifecycle management for Roblox.

Part of [Struere](https://github.com/struere), built to pair with
[Nuntiare](https://github.com/struere/nuntiare).

Release: [v0.1.1](https://github.com/struere/purgare/releases/tag/v0.1.1) · [Documentation & benchmarks](https://struere.github.io/purgare/)

The [seven-library comparison](docs/DESIGN.md) includes protected keyed replacement, repeated cleanup and middle removal.

## Quick start

### Basic scope

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Purgare = require(ReplicatedStorage.Purgare)

local cleaner = Purgare.new()
local part = cleaner:Add(Instance.new("Part"))
cleaner:Connect(RunService.Heartbeat, function(dt: number)
	part.CFrame *= CFrame.Angles(0, dt, 0)
end)
-- Self-cancelling timeout: tears down in strict LIFO order (connection, then part).
cleaner:Delay(5, function()
	cleaner:Destroy()
end)
```

### Keyed slots & ownership transfer

```lua
local cleaner = Purgare.new()

-- Replacing a key cleans the previous value immediately; nil removes it.
cleaner:Set("weapon", swordTemplate:Clone())
cleaner:Set("weapon", bowTemplate:Clone())

-- Zero-closure custom disposer for non-Instance handles.
local slot = cleaner:Add(acquirePoolSlot(), releasePoolSlot)

-- Transfer ownership out of a transactional scope without destroying `rig`.
local rig = cleaner:Clone(rigTemplate)
cleaner:Detach(rig)
cleaner:Destroy() -- cleans weapon & slot, keeps rig
```

### Nuntiare & child scopes

```lua
local Nuntiare = require(ReplicatedStorage.Nuntiare)
local Purgare = require(ReplicatedStorage.Purgare)

local Damaged = Nuntiare.new() :: Nuntiare.Signal<number>

local characterScope = Purgare.new()
characterScope:AttachToInstance(character)
characterScope:Connect(Damaged, function(amount)
	print("took", amount)
end)

-- Child scope unlinks in O(1) when destroyed early, or cascades on character Destroy.
local dashScope = characterScope:Extend()
dashScope:BindToRenderStep("DashFX", Enum.RenderPriority.Camera.Value, updateDash)
dashScope:Delay(0.4, function()
	dashScope:Destroy()
end)
```

`Clean()` resets a cleaner for reuse; `Destroy()` permanently seals it so any
late async addition immediately cleans or skips the late resource instead of
leaking it.

## Why Purgare

Existing Roblox cleanup libraries (Maid, Janitor, Trove, Broom, Cull, Scythe)
each leave sharp edges that surface in real games:

- **Deterministic LIFO order.** Resources acquired later depend on resources
  acquired earlier (create `Part` → connect signal → spawn thread). Purgare
  always cleans in strict reverse acquisition order (LIFO), even after
  arbitrary `Remove`, `Detach`, and keyed `Set` replacements — whereas Janitor
  and Maid clean in arbitrary hash order and Trove cleans FIFO.
- **Error isolation.** If one cleanup callback throws in Maid, Janitor, or
  Trove, every remaining task is leaked (and Trove stays stuck in `_cleaning`).
  Purgare isolates errors with a single `xpcall` per `Clean()`, warns with a
  full traceback (`Purgare cleanup error:`), and always cleans every remaining
  task.
- **Self-cancelling thread safety.** A tracked `task.delay` or `task.spawn`
  thread calling `cleaner:Clean()` or `cleaner:Destroy()` on its own cleaner
  crashes with `"cannot cancel thread"` in other libraries. Purgare inspects
  `coroutine.status` and safely defers cancellation for active stack threads.
- **Leak-proof async teardown.** `Clean()` resets the cleaner for reuse.
  `Destroy()` permanently seals it: if an async operation yields while the
  owner is destroyed and later calls `Add`, `Set`, `Connect`, `Spawn`, `Delay`,
  `Defer`, `Extend`, or `AddPromise`, Purgare immediately cleans or skips the
  late resource instead of leaking it forever.
- **Auto-pruning async tasks.** `Spawn`, `Delay`, `Defer`, `Once`, and
  `AddPromise` all auto-detach in O(1) (via slot hints) when they finish or
  settle, so long-lived cleaners never accumulate dead threads, connections, or
  promises.
- **Keyed tasks, ownership transfer, and zero-closure disposers.** Combines
  Trove's ergonomics (`Connect`, `Once`, `ConnectParallel`, `BindToRenderStep`,
  `Construct`, `Clone`, `Extend`, `AttachToInstance`, `AddPromise`,
  `WrapClean`) with Janitor/Maid's O(1) keyed slots (`Set`, `Get`, `RemoveKey`,
  `DetachKey`), ownership transfer without cleanup (`Detach` / `DetachKey`),
  task helpers (`Spawn` / `Delay` / `Defer`), and zero-closure custom disposers
  (`cleaner:Add(handle, releaseFn)`).
- **Fast and strictly typed.** Pooled packed flat arrays, pooled lazy key maps,
  adaptive O(1) indexing for large cleaners under heavy `Remove`/`Detach`,
  7-field `false`-sentinel table layout, `--!native` + `--!optimize 2`, and
  full generic Luau types checked by `luau-lsp`. See [docs/DESIGN.md](docs/DESIGN.md)
  for architecture and 7-way P-core benchmark numbers.

## Install

Download `Purgare.rbxm` from [the latest release](https://github.com/struere/purgare/releases/latest),
or build it yourself with the tools pinned in `rokit.toml`:

```sh
rokit install
lune run tools/verify.luau   # checks everything, then writes both models to build/
```

This produces:
- `build/Purgare.rbxm`: minified, with `--!native` and the Luau types kept.
- `build/Purgare-source.rbxm`: readable source.

Put it in `ReplicatedStorage` (or anywhere both sides can require it) under the
name `Purgare`.

## Documentation

- [docs/API.md](docs/API.md) — every method, auto-detection rule, guarantee, and exported type.
- [docs/MIGRATING.md](docs/MIGRATING.md) — migrating from Trove, Janitor, Maid, Broom, Cull, or Scythe.
- [docs/DESIGN.md](docs/DESIGN.md) — data layout, pooling, adaptive indexing, and 7-way benchmarks.
- [CHANGELOG.md](CHANGELOG.md) — release history.

## Development

The tools are pinned in `rokit.toml` (`rokit install`). Run the same release
gate CI runs:

```sh
lune run tools/verify.luau
```

### Benchmarks

Seven-way comparative benchmarks (pinned to performance cores on Windows) live
in `benchmarks/bench.luau`:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau --mode interpreted --rounds 11
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau --mode native --rounds 11
```

### Documentation site

Built with Astro Starlight from the Markdown docs in this repository:

```sh
cd tools/site
npm ci
npm run dev      # live preview
npm run build    # sync docs, build, check links
```

## Licence

MIT. See [LICENSE](LICENSE).
