--!strict
-- Error-level checks (R2), pool hygiene across Clean/Destroy/errors/reentrancy,
-- boundary sizes, and Extend reentrancy regressions. Runs interpreted and --native.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")
local roblox = require("@lune/roblox")

local function loadWith(extra: { [string]: any }?): any
	local globals: { [string]: any } = {
		task = task,
		warn = function() end,
	}
	if extra then
		for k, v in extra do
			globals[k] = v
		end
	end
	return Loader.new(globals):require("src/init.luau")
end

-- 1. R2: every public validation error reports the caller's line at level 2
-- under both interpreted and native code (-O2 inlining must not drop file:line).
do
	local Purgare = loadWith()
	local cleaner = Purgare.new()

	local function checkLine(label: string, expectedSub: string, line: number, fn: () -> ())
		local ok, err = pcall(fn)
		assert(not ok, `{label} should error`)
		local msg = tostring(err)
		local needle = `errors_and_pooling.spec:{line}: {expectedSub}`
		assert(string.find(msg, needle, 1, true) ~= nil, `{label}: expected "{needle}", got "{msg}"`)
	end

	local fn = function() end
	local l = 0

	l = (debug.info(1, "l") :: number) + 1
	checkLine("Add(number)", 'Purgare: cannot clean value of type "number"', l, function() cleaner:Add(123) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Add(empty table)", "Purgare: table has no recognised cleanup method", l, function() cleaner:Add({}) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Add(missing method)", 'Purgare: cleanup method "Nope" is not a function on table', l, function() cleaner:Add({}, "Nope") end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Add(non-fn method)", 'Purgare: cleanup method "foo" is not a function on table', l, function() cleaner:Add({ foo = 1 }, "foo") end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Add(bad cleanup arg)", "Purgare: cleanup must be a string or function, got number", l, function() cleaner:Add({}, 42) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Add(unsupported userdata)", 'Purgare: unsupported userdata type "Vector3"', l, function() cleaner:Add(roblox.Vector3.new()) end)

	l = (debug.info(1, "l") :: number) + 1
	checkLine("Set(nil key)", "Purgare: Set key cannot be nil", l, function() cleaner:Set(nil, fn) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Set(empty table)", "Purgare: table has no recognised cleanup method", l, function() cleaner:Set("k", {}) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Set(missing method)", 'Purgare: cleanup method "Nope" is not a function on table', l, function() cleaner:Set("k", {}, "Nope") end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Set(bad cleanup arg)", "Purgare: cleanup must be a string or function, got boolean", l, function() cleaner:Set("k", {}, true) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Set(number)", 'Purgare: cannot clean value of type "number"', l, function() cleaner:Set("k", 99) end)

	l = (debug.info(1, "l") :: number) + 1
	checkLine("Connect(bad fn)", "Purgare: Connect expected function, got number", l, function() cleaner:Connect({}, 123) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Once(bad fn)", "Purgare: Once expected function, got string", l, function() cleaner:Once({}, "x") end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("ConnectParallel(bad fn)", "Purgare: ConnectParallel expected function, got nil", l, function() cleaner:ConnectParallel({}, nil) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("BindToRenderStep(bad name)", "Purgare: BindToRenderStep expected string name, got number", l, function() cleaner:BindToRenderStep(1, 0, fn) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("BindToRenderStep(bad prio)", "Purgare: BindToRenderStep expected number priority, got string", l, function() cleaner:BindToRenderStep("s", "p", fn) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("BindToRenderStep(bad fn)", "Purgare: BindToRenderStep expected function, got boolean", l, function() cleaner:BindToRenderStep("s", 0, false) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("BindToRenderStep(no game)", "Purgare: BindToRenderStep requires RunService", l, function() cleaner:BindToRenderStep("s", 0, fn) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Construct(bad)", "Purgare: Construct expected table or function, got number", l, function() cleaner:Construct(5) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Clone(nil)", "Purgare: Clone failed (Instance is not Archivable)", l, function() cleaner:Clone({ Clone = function() return nil end }) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Spawn(bad fn)", "Purgare: Spawn expected function, got number", l, function() cleaner:Spawn(1) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Delay(bad sec)", "Purgare: Delay expected number seconds, got string", l, function() cleaner:Delay("1", fn) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Delay(bad fn)", "Purgare: Delay expected function, got number", l, function() cleaner:Delay(1, 2) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Defer(bad fn)", "Purgare: Defer expected function, got number", l, function() cleaner:Defer(1) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("AddPromise(bad)", "Purgare: AddPromise expected a Promise with getStatus, finally, and cancel", l, function() cleaner:AddPromise({}) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("AttachToInstance(nil)", "Purgare: AttachToInstance expected an Instance", l, function() cleaner:AttachToInstance(nil) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("AttachToInstance(bad)", "Purgare: AttachToInstance expected an Instance with Destroying, got table", l, function() cleaner:AttachToInstance({}) end)

	-- Missing task.delay / task.defer
	local PNoTask = loadWith({ task = { cancel = task.cancel, spawn = task.spawn } })
	local cNoTask = PNoTask.new()
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Delay(no task.delay)", "Purgare: Delay requires task.delay", l, function() cNoTask:Delay(0.1, fn) end)
	l = (debug.info(1, "l") :: number) + 1
	checkLine("Defer(no task.defer)", "Purgare: Defer requires task.defer", l, function() cNoTask:Defer(fn) end)
end

-- 2. Regression: Extend() child cleanup adding to parent or replacing its own
-- key on parent must NOT drop the newly added task or corrupt parent._dead.
do
	local Purgare = loadWith()

	-- Case A: child callback calls parent:Add(lateTask).
	do
		local parent = Purgare.new()
		local log: { string } = {}
		parent:Add(function()
			table.insert(log, "parent-base")
		end)
		local child = parent:Extend()
		child:Add(function()
			table.insert(log, "child")
			parent:Add(function()
				table.insert(log, "late-from-child")
			end)
		end)
		parent:Clean()
		Gate.expectLog(log, "child late-from-child parent-base", "parent:Add inside child cleanup drained")
		assert(parent:Count() == 0 and (parent :: any)._dead == 0 and not parent:IsCleaning())
		assert(child:IsDestroyed() and child:Count() == 0)
	end

	-- Case B: keyed child callback calls parent:Set(key, replacement).
	do
		local parent = Purgare.new()
		local log: { string } = {}
		parent:Add(function()
			table.insert(log, "parent-base")
		end)
		local child = parent:Extend("slot")
		child:Add(function()
			table.insert(log, "child")
			parent:Set("slot", function()
				table.insert(log, "replacement")
			end)
		end)
		parent:Clean()
		Gate.expectLog(log, "child replacement parent-base", "parent:Set(childKey) inside child cleanup drained")
		assert(parent:Count() == 0 and (parent :: any)._dead == 0 and parent:Get("slot") == nil)
	end

	-- Case C: child callback calls parent:Add(late) and parent:Detach(child).
	do
		local parent = Purgare.new()
		local log: { string } = {}
		local child = parent:Extend()
		child:Add(function()
			table.insert(log, "child")
			parent:Add(function()
				table.insert(log, "late")
			end)
			assert(parent:Detach(child) == true)
		end)
		parent:Clean()
		Gate.expectLog(log, "child late", "detach+add inside child cleanup keeps _dead exact")
		assert(parent:Count() == 0 and (parent :: any)._dead == 0)
	end
end

-- 3. Pool hygiene: intercept table.create and verify EVERY pooled table is empty
-- of user references after Clean, Destroy, errors, reentrancy, Extend trees,
-- and self-cancelling threads.
do
	local createdArrays: { { any } } = {}
	local hookedTable = table.clone(table)
	hookedTable.create = function(size: number, value: any?)
		local t = table.create(size, value)
		table.insert(createdArrays, t)
		return t
	end
	local Purgare = loadWith({ table = hookedTable })

	local function assertAllPooledEmpty(label: string)
		for i, t in createdArrays do
			-- freeItems / freeKeys themselves only hold empty tables.
			if i <= 2 then
				for k, v in t do
					assert(type(v) == "table" and next(v) == nil, `{label}: pool slot {k} in pool #{i} holds non-empty table`)
				end
			else
				assert(next(t) == nil, `{label}: pooled backing array #{i} still retains entries`)
			end
		end
	end

	-- A. Normal Clean across boundary sizes (0, 1, 2, 31, 32, 33, 128, 129, 256).
	for _, count in { 0, 1, 2, 31, 32, 33, 128, 129, 256 } do
		local c = Purgare.new()
		local weak = setmetatable({}, { __mode = "v" })
		local function fill()
			for i = 1, count do
				local o = { Destroy = function() end }
				weak[i] = o
				c:Set(`k{i}`, o)
			end
		end
		fill()
		c:Clean()
		assert(c:Count() == 0)
		assertAllPooledEmpty(`boundary {count}`)
		assert(Gate.collected(weak), `boundary {count}: all user objects collected`)
	end

	-- B. Errors during Clean (single, multi, throwing __index, throwing Extend child retry).
	do
		local c = Purgare.new()
		local weak = setmetatable({}, { __mode = "v" })
		local function run()
			local payload = {}
			weak[1] = payload
			c:Add(function()
				return payload
			end)
			c:Clean()
		end
		run()
		assertAllPooledEmpty("1-item normal")
		assert(Gate.collected(weak))

		local weakErr = setmetatable({}, { __mode = "v" })
		local function runErr()
			local p1, p2, p3 = {}, {}, {}
			weakErr[1], weakErr[2], weakErr[3] = p1, p2, p3
			c:Set("a", function() return p1 end)
			local ch = c:Extend("ch")
			ch:Set("b", function() return p2 end)
			ch:Add(function() error("child-boom") end)
			ch:Add(function() return p3 end)
			c:Clean()
		end
		runErr()
		assertAllPooledEmpty("error inside Extend child")
		assert(Gate.collected(weakErr), "all objects in throwing child tree collected")
	end

	-- C. Infinite re-entrant Add hitting MAX_REENTRANT_CLEAN_STEPS leaves pools empty.
	do
		local c = Purgare.new()
		local weak = setmetatable({}, { __mode = "v" })
		local function runLoop()
			local sentinel = {}
			weak[1] = sentinel
			local function loop()
				c:Add(loop)
				return sentinel
			end
			c:Add(loop)
			c:Clean()
		end
		runLoop()
		assert(c:Count() == 0 and not c:IsCleaning())
		assertAllPooledEmpty("max reentrant steps")
		assert(Gate.collected(weak))
	end

	-- D. Destroy() on empty cleaner that previously held items releases backing storage.
	do
		local c = Purgare.new()
		local weak = setmetatable({}, { __mode = "v" })
		local function run()
			local o = { Destroy = function() end }
			weak[1] = o
			c:Set("k", o)
			assert(c:DetachKey("k") == o)
		end
		run()
		c:Destroy()
		assertAllPooledEmpty("Destroy after DetachKey")
		assert(Gate.collected(weak))
	end

	-- E. Pool overflow (> 31 simultaneous cleaners) keeps every pooled table empty
	-- and releases all user references.
	do
		local cleaners = {}
		local weak = setmetatable({}, { __mode = "v" })
		for i = 1, 40 do
			local c = Purgare.new()
			local o = { Destroy = function() end }
			weak[i] = o
			c:Set(i, o)
			cleaners[i] = c
		end
		for i = 1, 40 do
			cleaners[i]:Destroy()
		end
		assertAllPooledEmpty("pool overflow 40")
		assert(Gate.collected(weak), "all 40 objects collected after pool overflow")
	end

	-- F. Oversized array (> MAX_POOLED_ITEMS_LEN = 256 slots) is cleared and NOT
	-- returned to the pool (next cleaner gets a different backing table).
	do
		local big = Purgare.new()
		for _ = 1, 140 do
			big:Add(function() end)
		end
		local bigItems = (big :: any)._items
		big:Clean()
		assert(next(bigItems) == nil, "oversized backing array cleared")
		local small = Purgare.new()
		small:Add(function() end)
		assert((small :: any)._items ~= bigItems, "oversized backing array was not pooled")
		small:Clean()
	end

	-- G. Self-cancelling thread calling Clean()/Destroy() leaves pools empty.
	do
		local c = Purgare.new()
		local weak = setmetatable({}, { __mode = "v" })
		local function run()
			local payload = {}
			weak[1] = payload
			c:Set("p", function() return payload end)
			c:Delay(0.01, function()
				c:Destroy()
			end)
		end
		run()
		task.wait(0.05)
		assert(c:IsDestroyed() and c:Count() == 0)
		assertAllPooledEmpty("self-cancelling thread")
		assert(Gate.collected(weak), "self-cancelling thread cleaner released all refs")
	end
end

-- 4. Set top-of-stack replacement with custom disposer replaces the disposer,
-- and non-top-of-stack replacement re-entrancy leaves keys/order intact.
do
	local Purgare = loadWith()
	local c = Purgare.new()
	local log: { string } = {}
	local obj = { id = 1 }
	c:Set("k", obj, function()
		table.insert(log, "old")
	end)
	c:Set("k", obj, function()
		table.insert(log, "new")
	end)
	Gate.expectLog(log, "old", "replacing same object with explicit cleanup runs old disposer")
	c:Clean()
	Gate.expectLog(log, "new", "Clean runs new disposer")

	-- Keyed replacement where old disposer replaces the same key again.
	local c2 = Purgare.new()
	local log2: { string } = {}
	c2:Set("k", function()
		table.insert(log2, "v1")
		c2:Set("k", function()
			table.insert(log2, "v3")
		end)
	end)
	c2:Add(function()
		table.insert(log2, "top")
	end)
	c2:Set("k", function()
		table.insert(log2, "v2")
	end)
	c2:Clean()
	Gate.expectLog(log2, "v1 v2 v3 top", "old callback replaced k cleanly")
	assert(c2:Count() == 0)
end

-- 5. Large indexed cleaner: duplicate removal, compaction, and key preservation
-- all leave Count and LIFO exact.
do
	local Purgare = loadWith()
	local c = Purgare.new()
	local log: { string } = {}
	local children = {}
	for i = 1, 80 do
		if i % 20 == 0 then
			local ch = c:Extend(`ch{i}`)
			local idx = i
			ch:Add(function()
				table.insert(log, `ch{idx}`)
			end)
			children[i] = ch
		else
			local idx = i
			c:Set(`k{i}`, {
				Destroy = function()
					table.insert(log, `o{idx}`)
				end,
			})
		end
	end
	local objs = {}
	for i = 1, 80 do
		if i % 20 ~= 0 then
			objs[i] = c:Get(`k{i}`)
		end
	end
	-- Force STATE_INDEXED by removing by object, then remove 60 interior items across compactions.
	for i = 1, 80 do
		if i % 20 ~= 0 and i ~= 5 and i ~= 75 then
			assert(c:Detach(objs[i]) == true)
		end
	end
	assert(c:Get("k5") == objs[5] and c:Get("k75") == objs[75])
	children[40]:Destroy()
	Gate.expectLog(log, "ch40", "indexed child 40 unlinked cleanly after compaction")
	assert(c:Get("ch40") == nil)
	c:Clean()
	Gate.expectLog(log, "ch80 o75 ch60 ch20 o5", "exact LIFO across indexed compactions")

	-- Duplicate object on large cleaner WITHOUT triggering compaction:
	-- buildObjIndex must mark duplicate as -1 so both copies are removed cleanly.
	local cDup = Purgare.new()
	for _ = 1, 40 do
		cDup:Add({ Destroy = function() end })
	end
	local dupCalls = 0
	local dup = {
		Destroy = function()
			dupCalls += 1
		end,
	}
	cDup:Add(dup)
	cDup:Add(dup)
	assert(cDup:Remove(dup) == true and dupCalls == 1)
	assert(cDup:Remove(dup) == true and dupCalls == 2)
	assert(cDup:Remove(dup) == false and dupCalls == 2)
	cDup:Destroy()
end

-- A child cleaned by its parent while inside its own Clean() must not have its array
-- pooled twice: two later scopes would share it and run each other's tasks.
do
	local Purgare = loadWith()
	local function check(label: string, clean: (any, any) -> ())
		local parent = Purgare.new()
		parent:Add(function() end)
		local child = parent:Extend()
		child:Add(function() end)
		clean(parent, child)
		local ran = { 0, 0, 0, 0 }
		local scopes = {}
		for i = 1, 4 do
			scopes[i] = Purgare.new()
			scopes[i]:Add(function()
				ran[i] += 1
			end)
		end
		for i = 1, 4 do
			scopes[i]:Clean()
			for j = 1, 4 do
				assert(ran[j] == (if j <= i then 1 else 0), `{label}: scope {i} ran the wrong task`)
			end
		end
	end
	check("parent destroyed from the child's cleanup", function(parent, child)
		child:Add(function()
			parent:Destroy()
		end)
		child:Clean()
	end)
	check("parent destroyed while the child's cleanup yields", function(parent, child)
		child:Add(function()
			coroutine.yield()
		end)
		local thread = coroutine.create(function()
			child:Clean()
		end)
		assert(coroutine.resume(thread))
		parent:Destroy()
		assert(coroutine.resume(thread))
		assert(coroutine.status(thread) == "dead")
	end)
end

-- A keyed child that finished draining is gone, even when its cleanup added to the parent.
do
	local Purgare = loadWith()
	local parent = Purgare.new()
	parent:Add(function() end)
	local child = parent:Extend("child")
	local removed, count: any
	child:Add(function()
		parent:Add(function()
			removed = parent:RemoveKey("child")
			count = parent:Count()
		end)
	end)
	parent:Clean()
	assert(removed == false, "the finished child must have no key")
	assert(count == 1, `Count after the finished child: {count}`)
end

finished()
print("errors_and_pooling.spec: ok")
