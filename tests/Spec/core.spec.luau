--!strict
-- Core functionality: construction, type detection, LIFO order, custom cleanup,
-- Remove/Detach, Clean reusability, WrapClean/WrapDestroy, and introspection.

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

-- 1. Construction, Purgare.is, and initial state.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	assert(Purgare.is(cleaner), "Purgare.is returns true for Purgare instances")
	assert(not Purgare.is({}), "Purgare.is returns false for plain tables")
	assert(not Purgare.is(nil), "Purgare.is returns false for nil")
	assert(not Purgare.is(123), "Purgare.is returns false for numbers")
	assert(cleaner:Count() == 0, "new cleaner starts empty")
	assert(not cleaner:IsCleaning(), "new cleaner is not cleaning")
	assert(not cleaner:IsDestroyed(), "new cleaner is not destroyed")
	-- Cleaning an empty cleaner is a safe no-op.
	cleaner:Clean()
	assert(cleaner:Count() == 0, "empty clean stays empty")
end

-- 2. Deterministic LIFO cleanup across every auto-detected kind.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	local function makeObj(method: string, label: string)
		local obj = {}
		obj[method] = function(self)
			assert(self == obj, `self passed to {method}`)
			table.insert(log, label)
		end
		return obj
	end

	local fn = cleaner:Add(function()
		table.insert(log, "fn")
	end)
	assert(type(fn) == "function", "Add returns function")

	local callable = setmetatable({}, {
		__call = function()
			table.insert(log, "callable")
		end,
	})
	assert(cleaner:Add(callable) == callable, "Add returns callable table")

	local tDestroy = cleaner:Add(makeObj("Destroy", "Destroy"))
	local tDisconnect = cleaner:Add(makeObj("Disconnect", "Disconnect"))
	local tLowerDestroy = cleaner:Add(makeObj("destroy", "destroy"))
	local tLowerDisconnect = cleaner:Add(makeObj("disconnect", "disconnect"))
	local tClean = cleaner:Add(makeObj("Clean", "Clean"))
	local tCleanup = cleaner:Add(makeObj("Cleanup", "Cleanup"))
	local tDoCleaning = cleaner:Add(makeObj("DoCleaning", "DoCleaning"))
	local tCancel = cleaner:Add(makeObj("cancel", "cancel"))
	local tUpperCancel = cleaner:Add(makeObj("Cancel", "Cancel"))
	assert(tDestroy and tDisconnect and tLowerDestroy and tLowerDisconnect, "Add returns objects")
	assert(tClean and tCleanup and tDoCleaning and tCancel and tUpperCancel, "Add returns objects")

	-- Strict __index function proxy that errors on unknown keys.
	local strictProxy = setmetatable({}, {
		__index = function(_, k)
			if k == "Disconnect" then
				return function()
					table.insert(log, "strictProxy")
				end
			end
			error(`unknown key {k}`)
		end,
	})
	cleaner:Add(strictProxy)

	-- Roblox Instance
	local folder = roblox.Instance.new("Folder")
	local part = roblox.Instance.new("Part")
	part.Parent = folder
	assert(cleaner:Add(part) == part, "Add returns Instance")

	-- Suspended thread
	local co = coroutine.create(function()
		coroutine.yield()
	end)
	coroutine.resume(co)
	assert(coroutine.status(co) == "suspended", "thread is suspended")
	cleaner:Add(co)

	-- Already-dead thread (should be a safe no-op)
	local deadCo = coroutine.create(function() end)
	coroutine.resume(deadCo)
	assert(coroutine.status(deadCo) == "dead", "deadCo is dead")
	cleaner:Add(deadCo)

	assert(cleaner:Count() == 15, `expected 15 tasks, got {cleaner:Count()}`)

	cleaner:Clean()
	assert(cleaner:Count() == 0, "Count is 0 after Clean")
	assert(part.Parent == nil, "Instance was destroyed")
	assert(coroutine.status(co) == "dead", "suspended thread was cancelled")
	Gate.expectLog(
		log,
		"strictProxy Cancel cancel DoCleaning Cleanup Clean disconnect destroy Disconnect Destroy callable fn",
		"strict LIFO order"
	)
end

-- 3. Priority when an object implements multiple cleanup methods (Destroy wins over Disconnect).
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local called = ""
	cleaner:Add({
		Destroy = function()
			called = "Destroy"
		end,
		Disconnect = function()
			called = "Disconnect"
		end,
	})
	cleaner:Clean()
	assert(called == "Destroy", `Destroy takes precedence over Disconnect, got {called}`)
end

-- 4. Custom cleanup method name (string) and custom disposer function (zero-closure).
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	local customObj = {
		id = 42,
		Release = function(self)
			table.insert(log, `Release:{self.id}`)
		end,
	}
	assert(cleaner:Add(customObj, "Release") == customObj, "Add with string method returns object")

	local releasedHandle: any = nil
	local function disposer(handle: { tag: string })
		releasedHandle = handle
		table.insert(log, `disposer:{handle.tag}`)
	end
	local handle = { tag = "pooled-1" }
	assert(cleaner:Add(handle, disposer) == handle, "Add with function disposer returns object")

	-- Disposer can even clean primitives (e.g. numeric IDs, string names)!
	local freedId = 0
	assert(cleaner:Add(99, function(id: number)
		freedId = id
		table.insert(log, `id:{id}`)
	end) == 99, "Add with function disposer works on primitives")

	cleaner:Clean()
	assert(releasedHandle == handle, "disposer received exact handle")
	assert(freedId == 99, "disposer received primitive value")
	Gate.expectLog(log, "id:99 disposer:pooled-1 Release:42", "custom cleanups run in LIFO")
end

-- 5. Validation errors on unsupported objects or invalid cleanup args.
do
	local Purgare = load()
	local cleaner = Purgare.new()

	for _, bad in { 123, "hello", true, false, {} } do
		local ok = pcall(function()
			cleaner:Add(bad)
		end)
		assert(not ok, `Add rejects {typeof(bad)}`)
	end
	assert(not pcall(function()
		cleaner:Add(nil)
	end), "Add rejects nil")
	assert(not pcall(function()
		cleaner:Add({}, "MissingMethod")
	end), "Add rejects missing string method")
	assert(not pcall(function()
		cleaner:Add({ foo = 123 }, "foo")
	end), "Add rejects non-function method field")
	assert(not pcall(function()
		cleaner:Add({}, 42)
	end), "Add rejects non-string/non-function cleanup arg")
	assert(cleaner:Count() == 0, "failed Adds leave cleaner empty")
end

-- 6. Remove (cleans) and Detach (does not clean), including duplicate objects.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	local a = {
		Destroy = function()
			table.insert(log, "A")
		end,
	}
	local b = {
		Destroy = function()
			table.insert(log, "B")
		end,
	}
	local c = {
		Destroy = function()
			table.insert(log, "C")
		end,
	}

	cleaner:Add(a)
	cleaner:Add(b)
	cleaner:Add(c)
	assert(cleaner:Count() == 3)

	assert(cleaner:Remove(b) == true, "Remove returns true when found")
	assert(cleaner:Remove(b) == false, "Remove returns false when already removed")
	assert(cleaner:Remove(nil) == false, "Remove(nil) returns false")
	assert(cleaner:Count() == 2)
	Gate.expectLog(log, "B", "Remove cleaned B immediately")

	assert(cleaner:Detach(a) == true, "Detach returns true when found")
	assert(cleaner:Detach(a) == false, "Detach returns false when already detached")
	assert(cleaner:Detach(nil) == false, "Detach(nil) returns false")
	assert(cleaner:Count() == 1)
	assert(#log == 0, "Detach did NOT clean A")

	cleaner:Clean()
	Gate.expectLog(log, "C", "Clean cleaned only remaining C")

	-- Same object added twice: Remove removes the most recent one first.
	local calls = 0
	local fn = function()
		calls += 1
	end
	cleaner:Add(fn)
	cleaner:Add(fn)
	assert(cleaner:Count() == 2)
	assert(cleaner:Remove(fn) == true)
	assert(calls == 1 and cleaner:Count() == 1)
	assert(cleaner:Detach(fn) == true)
	assert(calls == 1 and cleaner:Count() == 0)
end

-- 7. Reusability across multiple Clean() cycles and WrapClean / WrapDestroy.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local count = 0
	local wrapClean = cleaner:WrapClean()
	local wrapDestroy = cleaner:WrapDestroy()

	for round = 1, 5 do
		cleaner:Add(function()
			count += 1
		end)
		cleaner:Add(function()
			count += 10
		end)
		assert(cleaner:Count() == 2)
		wrapClean()
		assert(cleaner:Count() == 0 and not cleaner:IsDestroyed())
		assert(count == round * 11, `round {round}: expected {round * 11}, got {count}`)
	end

	cleaner:Add(function()
		count += 100
	end)
	wrapDestroy()
	assert(cleaner:IsDestroyed() and cleaner:Count() == 0 and count == 155)
end

finished()
print("core.spec: all core tests passed")
