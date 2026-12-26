--!strict
-- Roblox & Nuntiare helpers: Connect, Once, ConnectParallel, BindToRenderStep,
-- Construct, Clone, AttachToInstance, AddPromise, Spawn, Delay, Defer.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")
local roblox = require("@lune/roblox")

local function makeMockSignal()
	local listeners: { { fn: (...any) -> (), once: boolean, connected: boolean } } = {}
	local parallelCount = 0

	local signal = {}
	function signal:Connect(fn: (...any) -> ())
		local entry = { fn = fn, once = false, connected = true }
		table.insert(listeners, entry)
		local conn = { Connected = true }
		function conn:Disconnect()
			entry.connected = false
			self.Connected = false
		end
		return conn
	end
	function signal:Once(fn: (...any) -> ())
		local entry = { fn = fn, once = true, connected = true }
		table.insert(listeners, entry)
		local conn = { Connected = true }
		function conn:Disconnect()
			entry.connected = false
			self.Connected = false
		end
		return conn
	end
	function signal:ConnectParallel(fn: (...any) -> ())
		parallelCount += 1
		return self:Connect(fn)
	end
	function signal:Fire(...: any)
		local snapshot = table.clone(listeners)
		for _, entry in snapshot do
			if entry.connected then
				if entry.once then
					entry.connected = false
				end
				entry.fn(...)
			end
		end
	end
	function signal:ParallelCount(): number
		return parallelCount
	end
	return signal
end

local function makeMockPromise()
	local status = "Started"
	local finallyCallbacks: { () -> () } = {}
	local cancelCount = 0
	local unhandledCatchAttached = false

	local promise = {}
	function promise:getStatus(): string
		return status
	end
	function promise:cancel()
		if status == "Started" then
			status = "Cancelled"
			cancelCount += 1
			for _, cb in finallyCallbacks do
				cb()
			end
		end
	end
	function promise:resolve()
		if status == "Started" then
			status = "Resolved"
			for _, cb in finallyCallbacks do
				cb()
			end
		end
	end
	function promise:reject()
		if status == "Started" then
			status = "Rejected"
			for _, cb in finallyCallbacks do
				cb()
			end
		end
	end
	function promise:finally(cb: () -> ())
		if status ~= "Started" then
			cb()
		else
			table.insert(finallyCallbacks, cb)
		end
		return {
			catch = function()
				unhandledCatchAttached = true
			end,
		}
	end
	function promise:CancelCount(): number
		return cancelCount
	end
	function promise:CatchAttached(): boolean
		return unhandledCatchAttached
	end
	return promise
end

local function makeMockRunService()
	local bound: { [string]: { priority: number, fn: (number) -> () } } = {}
	local unbound: { string } = {}
	local rs = {}
	function rs:BindToRenderStep(name: string, priority: number, fn: (number) -> ())
		bound[name] = { priority = priority, fn = fn }
	end
	function rs:UnbindFromRenderStep(name: string)
		bound[name] = nil
		table.insert(unbound, name)
	end
	return rs, bound, unbound
end

local function load(extraGlobals: { [string]: any }?): any
	local globals: { [string]: any } = { task = task }
	if extraGlobals then
		for k, v in extraGlobals do
			globals[k] = v
		end
	end
	return Loader.new(globals):require("src/init.luau")
end

-- 1. Connect, Once (auto-detach + pre-fire cancel), and ConnectParallel.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local sig = makeMockSignal()
	local log: { string } = {}

	local c1 = cleaner:Connect(sig, function(a, b)
		table.insert(log, `conn:{a}:{b}`)
	end)
	local c2 = cleaner:Once(sig, function(a, b)
		table.insert(log, `once:{a}:{b}`)
	end)
	local c3 = cleaner:ConnectParallel(sig, function(a)
		table.insert(log, `par:{a}`)
	end)
	assert(c1.Connected and c2.Connected and c3.Connected)
	assert(sig:ParallelCount() == 1)
	assert(cleaner:Count() == 3)

	-- Firing triggers Connect, Once (preserving nil args!), and ConnectParallel;
	-- Once automatically detaches from Purgare so Count drops to 2!
	sig:Fire("hi", nil)
	Gate.expectLog(log, "conn:hi:nil once:hi:nil par:hi", "first fire")
	assert(cleaner:Count() == 2, `Once auto-detached after firing, count={cleaner:Count()}`)

	-- Second fire hits only Connect and ConnectParallel.
	sig:Fire("two", 2)
	Gate.expectLog(log, "conn:two:2 par:two", "second fire")

	-- Once cancelled by Clean BEFORE firing never runs!
	local onceBeforeCleanRan = false
	cleaner:Once(sig, function()
		onceBeforeCleanRan = true
	end)
	assert(cleaner:Count() == 3)

	cleaner:Clean()
	assert(cleaner:Count() == 0)
	assert(not c1.Connected and not c3.Connected)
	sig:Fire("after", 3)
	assert(#log == 0 and not onceBeforeCleanRan, "nothing fires after Clean")

	-- Once auto-detach still succeeds after compaction shifts its slot!
	do
		local c = Purgare.new()
		local s = makeMockSignal()
		local dummies = {}
		for i = 1, 20 do
			local d = { Destroy = function() end }
			dummies[i] = d
			c:Add(d)
		end
		local ran = false
		c:Once(s, function()
			ran = true
		end)
		-- Remove 15 earlier items to trigger compaction and shift Once's slot.
		for i = 1, 15 do
			c:Detach(dummies[i])
		end
		assert(c:Count() == 6)
		s:Fire()
		assert(ran and c:Count() == 5, `Once detached after compaction shifted slot, count={c:Count()}`)
		c:Destroy()
	end
end

-- 2. BindToRenderStep (zero-closure bind & unbind).
do
	local rs, bound, unbound = makeMockRunService()
	local fakeGame = {
		GetService = function(_, name: string)
			assert(name == "RunService")
			return rs
		end,
	}
	local Purgare = load({ game = fakeGame })
	local cleaner = Purgare.new()

	cleaner:BindToRenderStep("Camera", 200, function() end)
	cleaner:BindToRenderStep("HUD", 300, function() end)
	assert(bound["Camera"] ~= nil and bound["HUD"] ~= nil)
	assert(cleaner:Count() == 2)

	cleaner:Clean()
	assert(bound["Camera"] == nil and bound["HUD"] == nil)
	assert(table.concat(unbound, ",") == "HUD,Camera", `LIFO unbind order: {table.concat(unbound, ",")}`)
end

-- 3. Construct (table.new, function, callable table).
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	local Widget = {}
	Widget.__index = Widget
	function Widget.new(name: string, n: number)
		return setmetatable({ name = name, n = n }, Widget)
	end
	function Widget:Destroy()
		table.insert(log, `widget:{self.name}:{self.n}`)
	end

	local w = cleaner:Construct(Widget, "btn", 7)
	assert(w.name == "btn" and w.n == 7)

	local fnObj = cleaner:Construct(function(tag: string)
		return {
			tag = tag,
			Destroy = function()
				table.insert(log, `fn:{tag}`)
			end,
		}
	end, "alpha")
	assert(fnObj.tag == "alpha")

	local CallableClass = setmetatable({}, {
		__call = function(_, label: string)
			return {
				label = label,
				Destroy = function()
					table.insert(log, `call:{label}`)
				end,
			}
		end,
	})
	local callObj = cleaner:Construct(CallableClass, "beta")
	assert(callObj.label == "beta")

	assert(not pcall(function()
		cleaner:Construct(123)
	end), "Construct rejects invalid class")

	cleaner:Clean()
	Gate.expectLog(log, "call:beta fn:alpha widget:btn:7", "Construct objects cleaned in LIFO")
end

-- 4. Clone with real roblox.Instance and non-Archivable error.
do
	local Purgare = load()
	local cleaner = Purgare.new()

	local folder = roblox.Instance.new("Folder")
	local template = roblox.Instance.new("Part")
	template.Name = "Hero"
	local cloned = cleaner:Clone(template)
	cloned.Parent = folder
	assert(cloned ~= template and cloned.Name == "Hero")
	assert(cleaner:Count() == 1)

	cleaner:Clean()
	assert(cloned.Parent == nil, "cloned instance destroyed on Clean")

	-- Roblox returns nil from :Clone() when Archivable is false; simulate that
	-- directly since Lune's @lune/roblox mock clones regardless of Archivable.
	local nonArchivable = {
		Clone = function()
			return nil
		end,
	}
	assert(not pcall(function()
		cleaner:Clone(nonArchivable)
	end), "Clone errors when :Clone() returns nil")
end

-- 5. AttachToInstance: instance-triggered teardown, cleaner-first disconnect, and multi-instance attach.
do
	local Purgare = load()

	-- Case A: Instance destroys first -> tears down cleaner.
	do
		local cleaner = Purgare.new()
		local destroying = makeMockSignal()
		local fakeInst = { Destroying = destroying }
		local cleaned = false
		cleaner:Add(function()
			cleaned = true
		end)
		local conn = cleaner:AttachToInstance(fakeInst)
		assert(conn.Connected and cleaner:Count() == 2)

		destroying:Fire()
		assert(cleaned, "instance Destroying cleaned tasks")
		assert(cleaner:IsDestroyed(), "AttachToInstance destroys cleaner on Destroying")
		assert(not conn.Connected, "Destroying connection disconnected")
	end

	-- Case B: Cleaner cleans first -> disconnects Destroying so cleaner isn't retained.
	do
		local cleaner = Purgare.new()
		local destroying = makeMockSignal()
		local fakeInst = { Destroying = destroying }
		local conn = cleaner:AttachToInstance(fakeInst)
		cleaner:Clean()
		assert(not conn.Connected, "Clean disconnects Destroying")
		assert(not cleaner:IsDestroyed(), "Clean keeps cleaner reusable")
		destroying:Fire()
		assert(not cleaner:IsDestroyed(), "subsequent Destroying does not affect already-cleaned Purgare")
	end

	-- Case C: Multiple AttachToInstance calls -> first destroyed tears down all.
	do
		local cleaner = Purgare.new()
		local dA = makeMockSignal()
		local dB = makeMockSignal()
		local cA = cleaner:AttachToInstance({ Destroying = dA })
		local cB = cleaner:AttachToInstance({ Destroying = dB })
		dA:Fire()
		assert(cleaner:IsDestroyed() and not cA.Connected and not cB.Connected)
	end
end

-- 6. AddPromise: cancel on Clean, auto-detach on settle, silence unhandled rejection, skip settled.
do
	local Purgare = load()
	local cleaner = Purgare.new()

	-- Pending promise cancelled on Clean
	local p1 = makeMockPromise()
	assert(cleaner:AddPromise(p1) == p1)
	assert(p1:CatchAttached(), "silences unhandled rejection on finally observer")
	assert(cleaner:Count() == 1)

	-- Pending promise that resolves before Clean -> auto-detaches, never cancelled!
	local p2 = makeMockPromise()
	cleaner:AddPromise(p2)
	assert(cleaner:Count() == 2)
	p2:resolve()
	assert(cleaner:Count() == 1, "resolved promise auto-detached")
	assert(p2:CancelCount() == 0)

	-- Already-settled promise -> never tracked
	local p3 = makeMockPromise()
	p3:reject()
	cleaner:AddPromise(p3)
	assert(cleaner:Count() == 1)

	cleaner:Clean()
	assert(p1:getStatus() == "Cancelled" and p1:CancelCount() == 1, "pending promise cancelled on Clean")
	assert(p2:CancelCount() == 0, "resolved promise was not cancelled")
	assert(cleaner:Count() == 0)

	-- Invalid non-promise rejected
	assert(not pcall(function()
		cleaner:AddPromise({})
	end), "AddPromise rejects non-promise")

	-- AddPromise auto-detach still succeeds after compaction shifts its slot!
	do
		local c = Purgare.new()
		local dummies = {}
		for i = 1, 20 do
			local d = { Destroy = function() end }
			dummies[i] = d
			c:Add(d)
		end
		local pShift = makeMockPromise()
		c:AddPromise(pShift)
		for i = 1, 15 do
			c:Detach(dummies[i])
		end
		assert(c:Count() == 6)
		pShift:resolve()
		assert(c:Count() == 5, `AddPromise detached after compaction shifted slot, count={c:Count()}`)
		c:Destroy()
	end
end

-- 7. Spawn, Delay, Defer: synchronous Spawn skips tracking; yielding Spawn/Delay/Defer cancel on Clean.
do
	local Purgare = load()
	local cleaner = Purgare.new()

	-- Synchronous Spawn finishes immediately -> not tracked!
	local syncRan = 0
	local syncThread = cleaner:Spawn(function(a: number, b: number)
		syncRan = a + b
	end, 3, 4)
	assert(syncRan == 7)
	assert(coroutine.status(syncThread) == "dead")
	assert(cleaner:Count() == 0, "synchronous Spawn is not retained")

	-- Yielding Spawn, Delay, and Defer are cancelled on Clean!
	local afterYield = false
	local delayedRan = false
	local deferredRan = false

	local tSpawn = cleaner:Spawn(function()
		task.wait(1)
		afterYield = true
	end)
	local tDelay = cleaner:Delay(1, function()
		delayedRan = true
	end)
	local tDefer = cleaner:Defer(function()
		deferredRan = true
	end)
	assert(cleaner:Count() == 3)

	cleaner:Clean()
	assert(cleaner:Count() == 0)
	task.wait(0.05)
	assert(not afterYield and not delayedRan and not deferredRan, "all tracked threads cancelled")
	assert(
		coroutine.status(tSpawn) == "dead" and coroutine.status(tDelay) == "dead" and coroutine.status(tDefer) == "dead",
		"all cancelled threads are dead"
	)

	-- Auto-pruning: completed Delay, Defer, and yielding Spawn threads detach
	-- automatically so long-lived cleaners never accumulate dead threads!
	local doneCount = 0
	for _ = 1, 20 do
		cleaner:Delay(0.001, function()
			doneCount += 1
		end)
		cleaner:Defer(function()
			doneCount += 1
		end)
		cleaner:Spawn(function()
			task.wait(0.001)
			doneCount += 1
		end)
	end
	assert(cleaner:Count() == 60, `all 60 pending threads tracked, got {cleaner:Count()}`)
	task.wait(0.08)
	assert(doneCount == 60, `all 60 threads ran, got {doneCount}`)
	assert(cleaner:Count() == 0, `all 60 completed threads auto-detached, got {cleaner:Count()}`)
end

finished()
print("helpers.spec: all helper tests passed")
