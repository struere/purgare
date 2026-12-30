--!strict
-- Lifecycle edge cases: self-cancelling threads, error isolation, re-entrancy,
-- post-Destroy leak-proof semantics, Extend parent/child scopes, and GC zero retention.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")
local roblox = require("@lune/roblox")

local function load(warnings: { string }?): any
	return Loader.new({
		task = task,
		warn = function(...: any)
			if warnings == nil then
				return
			end
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring(select(i, ...))
			end
			table.insert(warnings, table.concat(parts, " "))
		end,
	}):require("src/init.luau")
end

-- 1. Self-cancelling thread safety: a tracked thread calling Clean/Destroy on
-- its own Purgare must NOT crash with "cannot cancel thread"!
do
	local warnings: { string } = {}
	local Purgare = load(warnings)

	-- Case A: Delayed thread destroys its own cleaner and returns cleanly.
	do
		local cleaner = Purgare.new()
		local otherCleaned = false
		local reachedAfterDestroy = false
		cleaner:Add(function()
			otherCleaned = true
		end)
		cleaner:Delay(0.01, function()
			cleaner:Destroy()
			reachedAfterDestroy = true
		end)
		task.wait(0.05)
		assert(otherCleaned, "other tasks cleaned when self-thread called Destroy")
		assert(reachedAfterDestroy, "thread completed synchronously without crashing")
		assert(cleaner:IsDestroyed())
		assert(#warnings == 0, `no warnings expected, got: {table.concat(warnings, "; ")}`)
	end

	-- Case B: Tracked thread calls Clean() and then yields again -> deferred cancel stops it!
	do
		local cleaner = Purgare.new()
		local resumedAfterYield = false
		local t = cleaner:Spawn(function()
			task.wait(0.01)
			cleaner:Clean()
			task.wait(0.02)
			resumedAfterYield = true
		end)
		task.wait(0.08)
		assert(not resumedAfterYield, "self-thread that yielded after Clean was cancelled")
		assert(coroutine.status(t) == "dead")
		assert(#warnings == 0, `no warnings expected, got: {table.concat(warnings, "; ")}`)
	end

	-- Case C: "normal" thread (outer thread resumed inner thread which called Clean).
	do
		local cleaner = Purgare.new()
		local innerDone = false
		local outer = coroutine.create(function()
			local inner = coroutine.create(function()
				cleaner:Clean()
				innerDone = true
			end)
			local ok, err = coroutine.resume(inner)
			assert(ok, `inner failed: {err}`)
		end)
		cleaner:Add(outer)
		local ok, err = coroutine.resume(outer)
		assert(ok, `outer failed: {err}`)
		assert(innerDone)
		task.wait(0.02)
		assert(#warnings == 0, `normal thread clean produced no warnings: {table.concat(warnings, "; ")}`)
	end
end

-- 2. Error isolation: throwing tasks warn with traceback, NEVER leak remaining
-- tasks, and NEVER leave IsCleaning() stuck true.
do
	local warnings: { string } = {}
	local Purgare = load(warnings)
	local cleaner = Purgare.new()
	local log: { string } = {}

	cleaner:Add(function()
		table.insert(log, "first")
	end)
	cleaner:Add(function()
		error("boom-1")
	end)
	cleaner:Add(function()
		table.insert(log, "middle")
	end)
	cleaner:Add(function()
		error("boom-2")
	end)
	cleaner:Add(function()
		table.insert(log, "last")
	end)

	cleaner:Clean()
	assert(not cleaner:IsCleaning(), "IsCleaning is false after errors")
	assert(cleaner:Count() == 0, "Count is 0 after errors")
	Gate.expectLog(log, "last middle first", "every non-throwing task still ran in LIFO")
	assert(#warnings == 2, `expected 2 error warnings, got {#warnings}`)
	assert(string.find(warnings[1], "Purgare cleanup error:", 1, true) and string.find(warnings[1], "boom-2", 1, true))
	assert(string.find(warnings[2], "Purgare cleanup error:", 1, true) and string.find(warnings[2], "boom-1", 1, true))

	-- Throwing old value during Set replacement still registers & returns new value!
	table.clear(warnings)
	cleaner:Set("slot", function()
		error("old-boom")
	end)
	local newRan = false
	local newFn = cleaner:Set("slot", function()
		newRan = true
	end)
	assert(type(newFn) == "function" and cleaner:Get("slot") == newFn, "new value still registered")
	assert(#warnings == 1 and string.find(warnings[1], "old-boom", 1, true))
	cleaner:Clean()
	assert(newRan, "new value cleaned on subsequent Clean")

	-- Throwing Delay / Defer / Spawn warns with traceback and STILL auto-detaches!
	table.clear(warnings)
	cleaner:Defer(function()
		error("defer-boom")
	end)
	cleaner:Delay(0.005, function()
		error("delay-boom")
	end)
	cleaner:Spawn(function()
		task.wait(0.005)
		error("spawn-boom")
	end)
	task.wait(0.05)
	assert(cleaner:Count() == 0, `throwing tasks still auto-detached, got {cleaner:Count()}`)
	assert(#warnings == 3, `expected 3 task error warnings, got {#warnings}`)

	-- Regression: 1-item Clean() and Remove() isolate throwing __index at teardown
	-- without escaping xpcall or leaving IsCleaning() stuck true.
	do
		table.clear(warnings)
		local broken = false
		local flaky = setmetatable({}, {
			__index = function(_, k)
				if broken then
					error("proxy-index-boom")
				end
				if k == "Destroy" then
					return function() end
				end
				return nil
			end,
		})
		cleaner:Add(flaky)
		broken = true
		cleaner:Clean()
		assert(not cleaner:IsCleaning() and cleaner:Count() == 0, "1-item throwing __index isolated cleanly")
		assert(#warnings == 1 and string.find(warnings[1], "proxy-index-boom", 1, true))

		table.clear(warnings)
		broken = false
		cleaner:Add(flaky)
		broken = true
		assert(cleaner:Remove(flaky) == true)
		assert(cleaner:Count() == 0)
		assert(#warnings == 1 and string.find(warnings[1], "proxy-index-boom", 1, true))
	end

	-- Regression: 1-item Clean() and Remove() on a callable table (__call).
	do
		local calls = 0
		local callable = setmetatable({}, {
			__call = function()
				calls += 1
			end,
		})
		cleaner:Add(callable)
		cleaner:Clean()
		assert(calls == 1 and cleaner:Count() == 0)
		cleaner:Add(callable)
		assert(cleaner:Remove(callable) == true and calls == 2 and cleaner:Count() == 0)
	end
end

-- 3. Re-entrancy: recursive Clean, Destroy during Clean, Add during Clean,
-- Remove/Detach during Clean, and infinite re-entrancy guard.
do
	local warnings: { string } = {}
	local Purgare = load(warnings)

	-- Recursive Clean is a safe no-op; IsCleaning() is true inside callback.
	do
		local cleaner = Purgare.new()
		local calls = 0
		cleaner:Add(function()
			calls += 1
			assert(cleaner:IsCleaning(), "IsCleaning is true during Clean")
			cleaner:Clean()
		end)
		cleaner:Clean()
		assert(calls == 1 and not cleaner:IsCleaning())
	end

	-- Destroy() called during Clean() marks destroyed and drops backing storage after Clean finishes.
	do
		local cleaner = Purgare.new()
		local log: { string } = {}
		cleaner:Add(function()
			table.insert(log, "1")
		end)
		cleaner:Add(function()
			table.insert(log, "2")
			cleaner:Destroy()
		end)
		cleaner:Clean()
		Gate.expectLog(log, "2 1", "all tasks ran when Destroy called during Clean")
		assert(cleaner:IsDestroyed() and not cleaner:IsCleaning() and cleaner:Count() == 0)
		assert((cleaner :: any)._items == false, "backing array released when Destroyed during Clean")
	end

	-- Add/Set during Clean drains the newly added task before Clean returns.
	do
		local cleaner = Purgare.new()
		local log: { string } = {}
		cleaner:Add(function()
			table.insert(log, "first")
		end)
		cleaner:Add(function()
			table.insert(log, "second")
			cleaner:Add(function()
				table.insert(log, "reentrant")
			end)
		end)
		cleaner:Clean()
		Gate.expectLog(log, "second reentrant first", "re-entrant Add drained in LIFO")
		assert(cleaner:Count() == 0)
	end

	-- Regression: re-entrant Connect during Clean on a keyed cleaner prunes stale keys.
	do
		local cleaner = Purgare.new()
		local fakeSig = {
			Connect = function()
				return { Connected = true, Disconnect = function(self) self.Connected = false end }
			end,
		}
		local leakedAlias: any = "unset"
		cleaner:Set("oldKey", function()
			cleaner:Connect(fakeSig, function() end)
			leakedAlias = cleaner:Get("oldKey")
		end)
		cleaner:Clean()
		assert(leakedAlias == nil, "stale key pruned on re-entrant Connect during Clean")
		assert(cleaner:Count() == 0)
	end

	-- Detach during Clean skips an earlier pending task!
	do
		local cleaner = Purgare.new()
		local log: { string } = {}
		local target = function()
			table.insert(log, "should-not-run")
		end
		cleaner:Add(target)
		cleaner:Add(function()
			table.insert(log, "detacher")
			assert(cleaner:Detach(target) == true)
		end)
		cleaner:Clean()
		Gate.expectLog(log, "detacher", "detached pending task skipped during Clean")
	end

	-- Infinite re-entrant Add guard aborts with warning instead of hanging.
	do
		table.clear(warnings)
		local cleaner = Purgare.new()
		local function loop()
			cleaner:Add(loop)
		end
		cleaner:Add(loop)
		cleaner:Clean()
		assert(cleaner:Count() == 0 and not cleaner:IsCleaning())
		assert(#warnings == 1 and string.find(warnings[1], "maximum re-entrant steps", 1, true))
	end
end

-- 4. Post-Destroy leak-proof semantics for every mutator.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	cleaner:Destroy()
	assert(cleaner:IsDestroyed())
	-- Idempotent second Destroy.
	cleaner:Destroy()

	local addCleaned = false
	local fn = function()
		addCleaned = true
	end
	assert(cleaner:Add(fn) == fn)
	assert(addCleaned, "Add on destroyed cleaner immediately cleans")

	local setCleaned = false
	local setObj = {
		Destroy = function()
			setCleaned = true
		end,
	}
	assert(cleaner:Set("k", setObj) == setObj)
	assert(setCleaned, "Set on destroyed cleaner immediately cleans")
	assert(cleaner:Get("k") == nil)

	local connectCalled = false
	local fakeSig = {
		Connect = function()
			connectCalled = true
			return { Connected = true, Disconnect = function() end }
		end,
		Once = function()
			connectCalled = true
			return { Connected = true, Disconnect = function() end }
		end,
		ConnectParallel = function()
			connectCalled = true
			return { Connected = true, Disconnect = function() end }
		end,
	}
	local c1 = cleaner:Connect(fakeSig, function() end)
	local c2 = cleaner:Once(fakeSig, function() end)
	local c3 = cleaner:ConnectParallel(fakeSig, function() end)
	assert(not connectCalled and not c1.Connected and not c2.Connected and not c3.Connected)
	c1:Disconnect() -- safe no-op

	local spawnRan = false
	local t1 = cleaner:Spawn(function()
		spawnRan = true
	end)
	local t2 = cleaner:Delay(0.01, function()
		spawnRan = true
	end)
	local t3 = cleaner:Defer(function()
		spawnRan = true
	end)
	assert(coroutine.status(t1) == "dead" and coroutine.status(t2) == "dead" and coroutine.status(t3) == "dead")
	task.wait(0.03)
	assert(not spawnRan, "Spawn/Delay/Defer never run on destroyed cleaner")

	local child = cleaner:Extend()
	assert(child:IsDestroyed(), "Extend on destroyed cleaner returns already-destroyed child")

	local cancelled = false
	local mockPromise = {
		getStatus = function()
			return "Started"
		end,
		finally = function() end,
		cancel = function()
			cancelled = true
		end,
	}
	cleaner:AddPromise(mockPromise)
	assert(cancelled, "AddPromise on destroyed cleaner immediately cancels promise")

	local instDestroyingConnected = false
	local attachConn = cleaner:AttachToInstance({
		Destroying = {
			Connect = function()
				instDestroyingConnected = true
			end,
		},
	})
	assert(not instDestroyingConnected and not attachConn.Connected)

	local constructedCleaned = false
	cleaner:Construct(function()
		return {
			Destroy = function()
				constructedCleaned = true
			end,
		}
	end)
	assert(constructedCleaned, "Construct on destroyed cleaner immediately cleans")

	local template = roblox.Instance.new("Part")
	local cloned = cleaner:Clone(template)
	assert(cloned ~= template)

	assert(cleaner:Count() == 0)
end

-- 5. Parent-child Extend scopes (deep nesting, independent child Destroy, Detach).
do
	local Purgare = load()
	local root = Purgare.new()
	local log: { string } = {}

	root:Add(function()
		table.insert(log, "root-1")
	end)
	local childA = root:Extend()
	childA:Add(function()
		table.insert(log, "A")
	end)
	local grandChild = childA:Extend()
	grandChild:Add(function()
		table.insert(log, "grand")
	end)
	local childB = root:Extend()
	childB:Add(function()
		table.insert(log, "B")
	end)
	local childC = root:Extend()
	childC:Add(function()
		table.insert(log, "C")
	end)

	-- Independent childB:Destroy() unlinks from root in O(1).
	childB:Destroy()
	Gate.expectLog(log, "B", "childB destroyed independently")
	assert(childB:IsDestroyed() and not root:IsDestroyed())
	assert(root:Count() == 3, `root count after childB unlink: {root:Count()}`)

	-- Detach childC makes it independent.
	assert(root:Detach(childC) == true)
	assert(not childC:IsDestroyed() and root:Count() == 2)

	-- root:Clean() destroys childA (and grandChild) in LIFO, leaves root alive and childC untouched!
	root:Clean()
	Gate.expectLog(log, "grand A root-1", "parent Clean cascades LIFO to children")
	assert(childA:IsDestroyed() and grandChild:IsDestroyed())
	assert(not root:IsDestroyed() and not childC:IsDestroyed())

	childC:Destroy()
	Gate.expectLog(log, "C", "detached childC cleans on its own")

	-- Throwing task inside an Extend() child still drains child's remaining tasks AND parent's!
	do
		local childWarnings: { string } = {}
		local P = load(childWarnings)
		local p = P.new()
		local clog: { string } = {}
		p:Add(function()
			table.insert(clog, "parent-1")
		end)
		local ch = p:Extend()
		ch:Add(function()
			table.insert(clog, "child-1")
		end)
		ch:Add(function()
			error("child-boom")
		end)
		ch:Add(function()
			table.insert(clog, "child-3")
		end)
		p:Clean()
		Gate.expectLog(clog, "child-3 child-1 parent-1", "error in child does not leak child or parent tasks")
		assert(ch:IsDestroyed() and ch:Count() == 0 and not ch:IsCleaning())
		assert(p:Count() == 0 and not p:IsCleaning())
		assert(#childWarnings == 1 and string.find(childWarnings[1], "child-boom", 1, true))
	end

	-- Keyed Extend(key): replaces old keyed scope cleanly, supports Get/RemoveKey/DetachKey,
	-- and manual child:Destroy() clears the parent's key too!
	do
		local p = Purgare.new()
		local klog: { string } = {}
		local tab1 = p:Extend("tab")
		assert(p:Get("tab") == tab1 and p:Count() == 1)
		tab1:Add(function()
			table.insert(klog, "tab1")
		end)

		-- Replacing "tab" destroys tab1 immediately and registers tab2.
		local tab2 = p:Extend("tab")
		assert(tab1:IsDestroyed() and not tab2:IsDestroyed())
		assert(p:Get("tab") == tab2 and p:Count() == 1)
		Gate.expectLog(klog, "tab1", "Extend(key) destroyed previous keyed scope")

		tab2:Add(function()
			table.insert(klog, "tab2")
		end)
		-- Independent tab2:Destroy() unlinks slot AND clears p:Get("tab")!
		tab2:Destroy()
		assert(p:Get("tab") == nil and p:Count() == 0)
		Gate.expectLog(klog, "tab2", "manual child Destroy cleared parent key")

		-- DetachKey detaches keyed child without destroying it.
		local tab3 = p:Extend("tab")
		tab3:Add(function()
			table.insert(klog, "tab3")
		end)
		assert(p:DetachKey("tab") == tab3)
		assert(p:Get("tab") == nil and p:Count() == 0 and not tab3:IsDestroyed())
		p:Destroy()
		assert(not tab3:IsDestroyed() and #klog == 0, "detached keyed child survived parent Destroy")
		tab3:Destroy()
		Gate.expectLog(klog, "tab3", "detached keyed child cleans independently")

		-- Extend(key) on destroyed parent returns already-destroyed child.
		local deadTab = p:Extend("tab")
		assert(deadTab:IsDestroyed())
	end
end

-- 6. Zero GC retention after Remove (even interior tombstone!), Clean, and Destroy.
do
	local Purgare = load()
	local cleaner = Purgare.new()

	-- Interior tombstone drops reference immediately!
	local weakInterior = setmetatable({}, { __mode = "v" })
	local function addAndRemoveInterior()
		local keep1 = function() end
		local doomed = {
			Destroy = function() end,
		}
		local keep2 = function() end
		weakInterior[1] = doomed
		cleaner:Add(keep1)
		cleaner:Add(doomed)
		cleaner:Add(keep2)
		assert(cleaner:Remove(doomed) == true)
	end
	addAndRemoveInterior()
	assert(Gate.collected(weakInterior), "interior removed object is immediately GC-eligible")

	-- After Clean(), all functions, tables, keys, and children are collected.
	local weakClean = setmetatable({}, { __mode = "v" })
	local function populateAndClean()
		local obj = { Destroy = function() end }
		local upval = {}
		local fn = function()
			return upval
		end
		local keyObj = {}
		local child = cleaner:Extend()
		weakClean[1] = obj
		weakClean[2] = fn
		weakClean[3] = keyObj
		weakClean[4] = child
		cleaner:Set(keyObj, obj)
		cleaner:Add(fn)
		cleaner:Clean()
	end
	populateAndClean()
	assert(Gate.collected(weakClean), "all tasks, keys, and children are GC-eligible after Clean")

	-- After Destroy(), everything is collected.
	local weakDestroy = setmetatable({}, { __mode = "v" })
	local function populateAndDestroy()
		local obj = { Destroy = function() end }
		weakDestroy[1] = obj
		cleaner:Set("k", obj)
		cleaner:Destroy()
	end
	populateAndDestroy()
	assert(Gate.collected(weakDestroy), "all tasks are GC-eligible after Destroy")

	-- Regression: removed duplicate object on a large indexed cleaner is
	-- immediately GC-eligible without waiting for compaction or Clean().
	local largeCleaner = Purgare.new()
	for _ = 1, 40 do
		largeCleaner:Add({ Destroy = function() end })
	end
	local weakDup = setmetatable({}, { __mode = "v" })
	local function addAndRemoveDup()
		local dup = { Destroy = function() end }
		weakDup[1] = dup
		largeCleaner:Add(dup)
		largeCleaner:Add(dup)
		-- Triggers lazy objIndex build and removes both copies (no compaction yet).
		assert(largeCleaner:Remove(dup) == true)
		assert(largeCleaner:Remove(dup) == true)
	end
	addAndRemoveDup()
	assert(Gate.collected(weakDup), "removed duplicate on indexed large cleaner is immediately GC-eligible")
	largeCleaner:Destroy()
end

-- Clean() finishes a child that is inside its own Clean(), alone or among others.
for extra = 0, 1 do
	local Purgare = load()
	local log = {}
	local parent = Purgare.new()
	for _ = 1, extra do
		parent:Add(function() table.insert(log, "base") end)
	end
	local child = parent:Extend()
	child:Add(function() table.insert(log, "first") end)
	child:Add(function()
		parent:Clean()
		table.insert(log, `after, {child:Count()} left`)
	end)
	child:Clean()
	assert(table.concat(log, "; ") == (if extra == 0 then "first; after, 0 left" else "first; base; after, 0 left"), table.concat(log, "; "))
	assert(child:IsDestroyed() and parent:Count() == 0 and not parent:IsCleaning())
	parent:Add(function() table.insert(log, "again") end)
	parent:Clean()
	assert(log[#log] == "again")
end

-- Setting a key to what it holds is a no-op, even when only its first cleanup can clean it.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local cleaned = 0
	for _, object in { 42, "name", {} } :: { any } do
		cleaner:Set("slot", object, function() cleaned += 1 end)
		local before = cleaned
		assert(cleaner:Set("slot", object) == object and cleaned == before and cleaner:Count() == 1)
		assert(not pcall(cleaner.Set, cleaner, "other", object) and cleaner:Count() == 1)
		assert(not pcall(cleaner.Set, cleaner, "slot", 43) and cleaner:Get("slot") == object)
	end
	cleaner:Destroy()
	assert(cleaned == 3)
	assert(not pcall(cleaner.Set, cleaner, "slot", 42))
end

finished()
print("lifecycle_and_edge_cases.spec: all lifecycle and edge case tests passed")
