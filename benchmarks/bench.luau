--!strict
-- Comparative benchmark for Purgare vs faithful reference implementations of
-- all 6 referenced Roblox cleanup libraries:
--   Trove   (Sleitnick: array of { obj, method } wrapper tables)
--   Janitor (howmanysmall: single hash map self[obj] = method + IndicesReference)
--   Maid    (Quenty: metamethod __index/__newindex + _tasks map)
--   Broom   (flat parallel arrays + tag dispatch, unprotected)
--   Cull    (OOP flat arrays + keyed + pcall error isolation)
--   Scythe  (data-oriented integer handles + module-level SoA + u8 tags + pcall)
--
-- Usage:
--   powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau --mode interpreted --rounds 11
--   powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau --mode native --rounds 11

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")

local mode = "interpreted"
local rounds = 11
local warmup = 2
local matchFilter: string? = nil
local csvPath: string? = nil
local csvAppend = false

do
	local args = process.args
	local i = 1
	while i <= #args do
		local a = args[i]
		if a == "--mode" then
			i += 1
			mode = args[i]
		elseif a == "--rounds" then
			i += 1
			rounds = assert(tonumber(args[i]), "bad --rounds")
		elseif a == "--warmup" then
			i += 1
			warmup = assert(tonumber(args[i]), "bad --warmup")
		elseif a == "--match" then
			i += 1
			matchFilter = args[i]
		elseif a == "--csv" then
			i += 1
			csvPath = args[i]
		elseif a == "--append" then
			csvAppend = true
		else
			error(`unknown arg: {a}`)
		end
		i += 1
	end
end

local isNative = mode == "native"
assert(mode == "interpreted" or mode == "native", `--mode must be interpreted or native, got {mode}`)

local function compileSource(name: string, source: string, native: boolean): any
	local body = string.gsub(source, "^%s*(%-%-![^\n]*\n)+", "")
	local header = if native then "--!native\n--!optimize 2\n" else "--!optimize 2\n"
	local wrapped = `{header}return function(task, game, warn)\n{body}\nend`
	local chunk = luau.load(wrapped, { debugName = name, codegenEnabled = native })
	return ((chunk :: any)())(task, nil, function() end)
end

-- 1. Maid (Quenty): metamethod __index/__newindex + _tasks map.
local MAID_SRC = [=[
local Maid = {}
Maid.ClassName = "Maid"
function Maid.new()
	return setmetatable({ _tasks = {} }, Maid)
end
function Maid:__index(index)
	if Maid[index] then
		return Maid[index]
	else
		return self._tasks[index]
	end
end
function Maid:__newindex(index, newTask)
	if Maid[index] ~= nil then
		error(string.format("Cannot use '%s' as a Maid key", tostring(index)), 2)
	end
	local tasks = self._tasks
	local oldTask = tasks[index]
	if oldTask == newTask then
		return
	end
	tasks[index] = newTask
	if oldTask then
		if type(oldTask) == "function" then
			oldTask()
		elseif type(oldTask) == "thread" then
			task.cancel(oldTask)
		elseif typeof(oldTask) == "RBXScriptConnection" then
			oldTask:Disconnect()
		elseif oldTask.Destroy then
			oldTask:Destroy()
		elseif oldTask.Disconnect then
			oldTask:Disconnect()
		end
	end
end
function Maid:GiveTask(taskObj)
	local taskId = #self._tasks + 1
	self[taskId] = taskObj
	return taskId
end
function Maid:DoCleaning()
	local tasks = self._tasks
	for index, job in pairs(tasks) do
		if typeof(job) == "RBXScriptConnection" then
			tasks[index] = nil
			job:Disconnect()
		end
	end
	local index, job = next(tasks)
	while job ~= nil do
		tasks[index] = nil
		if type(job) == "function" then
			job()
		elseif type(job) == "thread" then
			task.cancel(job)
		elseif typeof(job) == "RBXScriptConnection" then
			job:Disconnect()
		elseif job.Destroy then
			job:Destroy()
		elseif job.Disconnect then
			job:Disconnect()
		end
		index, job = next(tasks)
	end
end
Maid.Destroy = Maid.DoCleaning
return Maid
]=]

-- 2. Janitor (howmanysmall): single hash map self[obj] = methodName + IndicesReference.
local JANITOR_SRC = [=[
local IndicesReference = newproxy(true)
local Janitor = {}
Janitor.__index = Janitor
function Janitor.new()
	return setmetatable({
		CurrentlyCleaning = false,
		[IndicesReference] = nil,
	}, Janitor)
end
function Janitor:Add(object, methodName, index)
	if index then
		self:Remove(index)
		local this = self[IndicesReference]
		if not this then
			this = {}
			self[IndicesReference] = this
		end
		this[index] = object
	end
	local typeOf = typeof(object)
	local newMethod = methodName
	if not newMethod then
		if typeOf == "function" then
			newMethod = true
		elseif typeOf == "thread" then
			newMethod = "cancel"
		elseif typeOf == "RBXScriptConnection" then
			newMethod = "Disconnect"
		elseif typeOf == "table" then
			if type(object.Destroy) == "function" then
				newMethod = "Destroy"
			elseif type(object.Disconnect) == "function" then
				newMethod = "Disconnect"
			end
		else
			newMethod = "Destroy"
		end
	end
	self[object] = newMethod
	return object
end
function Janitor:Remove(index)
	local this = self[IndicesReference]
	if this then
		local object = this[index]
		if object then
			local methodName = self[object]
			if methodName then
				if methodName == true then
					object()
				elseif methodName == "cancel" then
					task.cancel(object)
				else
					local method = object[methodName]
					if method then
						method(object)
					end
				end
				self[object] = nil
			end
			this[index] = nil
		end
	end
	return self
end
function Janitor:Cleanup()
	if not self.CurrentlyCleaning then
		self.CurrentlyCleaning = true
		for object, methodName in pairs(self) do
			if object == IndicesReference or object == "CurrentlyCleaning" then
				continue
			end
			if methodName == true then
				object()
			elseif methodName == "cancel" then
				task.cancel(object)
			else
				local method = object[methodName]
				if method then
					method(object)
				end
			end
			self[object] = nil
		end
		local this = self[IndicesReference]
		if this then
			table.clear(this)
			self[IndicesReference] = nil
		end
		self.CurrentlyCleaning = false
	end
end
Janitor.Destroy = Janitor.Cleanup
return Janitor
]=]

-- 3. Trove (Sleitnick): array of { obj, cleanupMethod } wrapper tables.
local TROVE_SRC = [=[
local FN_MARKER = newproxy()
local THREAD_MARKER = newproxy()
local Trove = {}
Trove.__index = Trove
local function getCleanup(object, cleanupMethod)
	local t = typeof(object)
	if t == "function" then
		return FN_MARKER
	elseif t == "thread" then
		return THREAD_MARKER
	end
	if cleanupMethod then
		return cleanupMethod
	end
	if t == "Instance" then
		return "Destroy"
	elseif t == "RBXScriptConnection" then
		return "Disconnect"
	elseif t == "table" then
		if type(object.Destroy) == "function" then
			return "Destroy"
		elseif type(object.Disconnect) == "function" then
			return "Disconnect"
		end
	end
	error("failed to get cleanup function")
end
function Trove.new()
	return setmetatable({
		_objects = {},
		_cleaning = false,
	}, Trove)
end
function Trove:Add(object, cleanupMethod)
	if self._cleaning then
		error("Cannot call trove:Add() while cleaning", 2)
	end
	local cleanup = getCleanup(object, cleanupMethod)
	table.insert(self._objects, { object, cleanup })
	return object
end
function Trove:Connect(signal, fn)
	return self:Add(signal:Connect(fn))
end
function Trove:Extend()
	if self._cleaning then
		error("Cannot call trove:Extend() while cleaning", 2)
	end
	return self:Construct(Trove)
end
function Trove:Construct(class, ...)
	return self:Add(class.new(...))
end
function Trove:Remove(object)
	if self._cleaning then
		error("Cannot call trove:Remove() while cleaning", 2)
	end
	local objects = self._objects
	for i, obj in ipairs(objects) do
		if obj[1] == object then
			local n = #objects
			objects[i] = objects[n]
			objects[n] = nil
			if obj[2] == FN_MARKER then
				obj[1]()
			elseif obj[2] == THREAD_MARKER then
				task.cancel(obj[1])
			else
				obj[1][obj[2]](obj[1])
			end
			return true
		end
	end
	return false
end
function Trove:Clean()
	if self._cleaning then
		return
	end
	self._cleaning = true
	for _, obj in ipairs(self._objects) do
		if obj[2] == FN_MARKER then
			obj[1]()
		elseif obj[2] == THREAD_MARKER then
			task.cancel(obj[1])
		else
			obj[1][obj[2]](obj[1])
		end
	end
	table.clear(self._objects)
	self._cleaning = false
end
Trove.Destroy = Trove.Clean
return Trove
]=]

-- 4. Broom-style reference: lightweight OOP flat arrays + integer tags, unprotected.
local BROOM_SRC = [=[
local Broom = {}
Broom.__index = Broom
function Broom.new()
	return setmetatable({ _objs = {}, _kinds = {}, _n = 0 }, Broom)
end
function Broom:Add(obj)
	local t = type(obj)
	local k
	if t == "function" then
		k = 1
	elseif t == "table" then
		if type(obj.Destroy) == "function" then k = 2 elseif type(obj.Disconnect) == "function" then k = 3 end
	elseif t == "thread" then
		k = 4
	else
		local r = typeof(obj)
		if r == "Instance" then k = 2 elseif r == "RBXScriptConnection" then k = 3 end
	end
	local n = self._n + 1
	self._n = n
	self._objs[n] = obj
	self._kinds[n] = k
	return obj
end
function Broom:Connect(signal, fn)
	local c = signal:Connect(fn)
	local n = self._n + 1
	self._n = n
	self._objs[n] = c
	self._kinds[n] = 3
	return c
end
function Broom:Clean()
	local n = self._n
	if n == 0 then return end
	local objs = self._objs
	local kinds = self._kinds
	self._n = 0
	for i = n, 1, -1 do
		local k = kinds[i]
		local o = objs[i]
		if k == 1 then o() elseif k == 2 then o:Destroy() elseif k == 3 then o:Disconnect() elseif k == 4 then task.cancel(o) end
	end
	table.clear(objs)
	table.clear(kinds)
end
return Broom
]=]

-- 5. Cull-style reference: OOP flat arrays + keyed map + per-item pcall error isolation.
local CULL_SRC = [=[
local Cull = {}
Cull.__index = Cull
local function cleanOne(o, k)
	if k == 1 then o() elseif k == 2 then o:Destroy() elseif k == 3 then o:Disconnect() elseif k == 4 then task.cancel(o) end
end
function Cull.new()
	return setmetatable({ _objs = {}, _kinds = {}, _keys = nil, _n = 0, _cleaning = false }, Cull)
end
local function detect(obj)
	local t = type(obj)
	if t == "function" then return 1
	elseif t == "table" then
		if type(obj.Destroy) == "function" then return 2 elseif type(obj.Disconnect) == "function" then return 3 end
	elseif t == "thread" then return 4
	else
		local r = typeof(obj)
		if r == "Instance" then return 2 elseif r == "RBXScriptConnection" then return 3 end
	end
	error("unsupported")
end
function Cull:Add(obj)
	local k = detect(obj)
	local n = self._n + 1
	self._n = n
	self._objs[n] = obj
	self._kinds[n] = k
	return obj
end
function Cull:Set(key, obj)
	local k = detect(obj)
	local keys = self._keys
	if not keys then
		keys = {}
		self._keys = keys
	end
	local slot = keys[key]
	if slot then
		local oldO, oldK = self._objs[slot], self._kinds[slot]
		self._objs[slot] = obj
		self._kinds[slot] = k
		pcall(cleanOne, oldO, oldK)
		return obj
	end
	local n = self._n + 1
	self._n = n
	self._objs[n] = obj
	self._kinds[n] = k
	keys[key] = n
	return obj
end
function Cull:Connect(signal, fn)
	local c = signal:Connect(fn)
	local n = self._n + 1
	self._n = n
	self._objs[n] = c
	self._kinds[n] = 3
	return c
end
function Cull:Extend()
	local ch = Cull.new()
	self:Add(ch)
	return ch
end
function Cull:Clean()
	if self._cleaning or self._n == 0 then return end
	self._cleaning = true
	local n = self._n
	local objs = self._objs
	local kinds = self._kinds
	self._n = 0
	for i = n, 1, -1 do
		pcall(cleanOne, objs[i], kinds[i])
	end
	table.clear(objs)
	table.clear(kinds)
	if self._keys then table.clear(self._keys) end
	self._cleaning = false
end
Cull.Destroy = Cull.Clean
return Cull
]=]

-- 6. Scythe-style reference: data-oriented integer scope handles + module-level SoA + pcall isolation.
local SCYTHE_SRC = [=[
local Scythe = {}
local scopeObjs = {}
local scopeTags = {}
local scopeLen = {}
local freeScopes = {}
local freeCount = 0
local nextScope = 0

local function cleanOne(o, k)
	if k == 1 then o() elseif k == 2 then o:Destroy() elseif k == 3 then o:Disconnect() elseif k == 4 then task.cancel(o) end
end

function Scythe.create()
	local id
	if freeCount > 0 then
		id = freeScopes[freeCount]
		freeScopes[freeCount] = nil
		freeCount -= 1
	else
		nextScope += 1
		id = nextScope
		scopeObjs[id] = {}
		scopeTags[id] = {}
	end
	scopeLen[id] = 0
	return id
end

function Scythe.add(id, obj)
	local t = type(obj)
	local k
	if t == "function" then k = 1
	elseif t == "table" then
		if type(obj.Destroy) == "function" then k = 2 elseif type(obj.Disconnect) == "function" then k = 3 end
	elseif t == "thread" then k = 4
	else
		local r = typeof(obj)
		if r == "Instance" then k = 2 elseif r == "RBXScriptConnection" then k = 3 end
	end
	local n = scopeLen[id] + 1
	scopeLen[id] = n
	scopeObjs[id][n] = obj
	scopeTags[id][n] = k
	return obj
end

function Scythe.connect(id, signal, fn)
	local c = signal:Connect(fn)
	local n = scopeLen[id] + 1
	scopeLen[id] = n
	scopeObjs[id][n] = c
	scopeTags[id][n] = 3
	return c
end

function Scythe.clean(id)
	local n = scopeLen[id]
	if n == 0 then return end
	local objs = scopeObjs[id]
	local tags = scopeTags[id]
	scopeLen[id] = 0
	for i = n, 1, -1 do
		pcall(cleanOne, objs[i], tags[i])
	end
	table.clear(objs)
	table.clear(tags)
end

function Scythe.destroy(id)
	Scythe.clean(id)
	freeCount += 1
	freeScopes[freeCount] = id
end

return Scythe
]=]

local Purgare = compileSource("src/init.luau", fs.readFile("src/init.luau"), isNative)
local Trove = compileSource("Trove", TROVE_SRC, isNative)
local Janitor = compileSource("Janitor", JANITOR_SRC, isNative)
local Maid = compileSource("Maid", MAID_SRC, isNative)
local Broom = compileSource("Broom", BROOM_SRC, isNative)
local Cull = compileSource("Cull", CULL_SRC, isNative)
local Scythe = compileSource("Scythe", SCYTHE_SRC, isNative)

local counter = 0
local function tickFn()
	counter += 1
end

local ConnMT = {}
ConnMT.__index = ConnMT
function ConnMT:Disconnect()
	counter += 1
end
local function makeConn()
	return setmetatable({ Connected = true }, ConnMT)
end

local DestroyMT = {}
DestroyMT.__index = DestroyMT
function DestroyMT:Destroy()
	counter += 1
end
local function makeDestroyable()
	return setmetatable({}, DestroyMT)
end

local MockSignal = {}
function MockSignal:Connect(_fn: any)
	return setmetatable({ Connected = true }, ConnMT)
end

local destroyPool64 = table.create(64)
local connPool64 = table.create(64)
local fnPool64 = table.create(64)
for i = 1, 64 do
	destroyPool64[i] = makeDestroyable()
	connPool64[i] = makeConn()
	local idx = i
	fnPool64[i] = function()
		counter += idx - idx + 1
	end
end

local destroyPool1000 = table.create(1000)
for i = 1, 1000 do
	destroyPool1000[i] = makeDestroyable()
end

type Workload = {
	name: string,
	expectedDelta: number,
	runners: { [string]: () -> () },
}

local LIBS = { "Purgare", "Trove", "Janitor", "Maid", "Broom", "Cull", "Scythe" }

local workloads: { Workload } = {
	{
		name = "new_clean_empty (50k)",
		expectedDelta = 0,
		runners = {
			Purgare = function()
				for _ = 1, 50000 do
					local c = Purgare.new()
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 50000 do
					local c = Trove.new()
					c:Clean()
				end
			end,
			Janitor = function()
				for _ = 1, 50000 do
					local c = Janitor.new()
					c:Cleanup()
				end
			end,
			Maid = function()
				for _ = 1, 50000 do
					local c = Maid.new()
					c:DoCleaning()
				end
			end,
			Broom = function()
				for _ = 1, 50000 do
					local c = Broom.new()
					c:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 50000 do
					local c = Cull.new()
					c:Clean()
				end
			end,
			Scythe = function()
				for _ = 1, 50000 do
					local id = Scythe.create()
					Scythe.destroy(id)
				end
			end,
		},
	},
	{
		name = "add_fn_1_clean (20k)",
		expectedDelta = 20000,
		runners = {
			Purgare = function()
				for _ = 1, 20000 do
					local c = Purgare.new()
					c:Add(tickFn)
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 20000 do
					local c = Trove.new()
					c:Add(tickFn)
					c:Clean()
				end
			end,
			Janitor = function()
				for _ = 1, 20000 do
					local c = Janitor.new()
					c:Add(tickFn)
					c:Cleanup()
				end
			end,
			Maid = function()
				for _ = 1, 20000 do
					local c = Maid.new()
					c:GiveTask(tickFn)
					c:DoCleaning()
				end
			end,
			Broom = function()
				for _ = 1, 20000 do
					local c = Broom.new()
					c:Add(tickFn)
					c:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 20000 do
					local c = Cull.new()
					c:Add(tickFn)
					c:Clean()
				end
			end,
			Scythe = function()
				for _ = 1, 20000 do
					local id = Scythe.create()
					Scythe.add(id, tickFn)
					Scythe.destroy(id)
				end
			end,
		},
	},
	{
		name = "add_fn_8_clean (5k x 8)",
		expectedDelta = 40000,
		runners = {
			Purgare = function()
				for _ = 1, 5000 do
					local c = Purgare.new()
					for i = 1, 8 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 5000 do
					local c = Trove.new()
					for i = 1, 8 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Janitor = function()
				for _ = 1, 5000 do
					local c = Janitor.new()
					for i = 1, 8 do
						c:Add(fnPool64[i])
					end
					c:Cleanup()
				end
			end,
			Maid = function()
				for _ = 1, 5000 do
					local c = Maid.new()
					for i = 1, 8 do
						c:GiveTask(fnPool64[i])
					end
					c:DoCleaning()
				end
			end,
			Broom = function()
				for _ = 1, 5000 do
					local c = Broom.new()
					for i = 1, 8 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 5000 do
					local c = Cull.new()
					for i = 1, 8 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Scythe = function()
				for _ = 1, 5000 do
					local id = Scythe.create()
					for i = 1, 8 do
						Scythe.add(id, fnPool64[i])
					end
					Scythe.destroy(id)
				end
			end,
		},
	},
	{
		name = "add_fn_64_clean (1k x 64)",
		expectedDelta = 64000,
		runners = {
			Purgare = function()
				for _ = 1, 1000 do
					local c = Purgare.new()
					for i = 1, 64 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 1000 do
					local c = Trove.new()
					for i = 1, 64 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Janitor = function()
				for _ = 1, 1000 do
					local c = Janitor.new()
					for i = 1, 64 do
						c:Add(fnPool64[i])
					end
					c:Cleanup()
				end
			end,
			Maid = function()
				for _ = 1, 1000 do
					local c = Maid.new()
					for i = 1, 64 do
						c:GiveTask(fnPool64[i])
					end
					c:DoCleaning()
				end
			end,
			Broom = function()
				for _ = 1, 1000 do
					local c = Broom.new()
					for i = 1, 64 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 1000 do
					local c = Cull.new()
					for i = 1, 64 do
						c:Add(fnPool64[i])
					end
					c:Clean()
				end
			end,
			Scythe = function()
				for _ = 1, 1000 do
					local id = Scythe.create()
					for i = 1, 64 do
						Scythe.add(id, fnPool64[i])
					end
					Scythe.destroy(id)
				end
			end,
		},
	},
	{
		name = "add_destroy_8_clean (5k x 8)",
		expectedDelta = 40000,
		runners = {
			Purgare = function()
				for _ = 1, 5000 do
					local c = Purgare.new()
					for i = 1, 8 do
						c:Add(destroyPool64[i])
					end
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 5000 do
					local c = Trove.new()
					for i = 1, 8 do
						c:Add(destroyPool64[i])
					end
					c:Clean()
				end
			end,
			Janitor = function()
				for _ = 1, 5000 do
					local c = Janitor.new()
					for i = 1, 8 do
						c:Add(destroyPool64[i])
					end
					c:Cleanup()
				end
			end,
			Maid = function()
				for _ = 1, 5000 do
					local c = Maid.new()
					for i = 1, 8 do
						c:GiveTask(destroyPool64[i])
					end
					c:DoCleaning()
				end
			end,
			Broom = function()
				for _ = 1, 5000 do
					local c = Broom.new()
					for i = 1, 8 do
						c:Add(destroyPool64[i])
					end
					c:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 5000 do
					local c = Cull.new()
					for i = 1, 8 do
						c:Add(destroyPool64[i])
					end
					c:Clean()
				end
			end,
			Scythe = function()
				for _ = 1, 5000 do
					local id = Scythe.create()
					for i = 1, 8 do
						Scythe.add(id, destroyPool64[i])
					end
					Scythe.destroy(id)
				end
			end,
		},
	},
	{
		name = "connect_8_clean (5k x 8)",
		expectedDelta = 40000,
		runners = {
			Purgare = function()
				for _ = 1, 5000 do
					local c = Purgare.new()
					for _ = 1, 8 do
						c:Connect(MockSignal, tickFn)
					end
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 5000 do
					local c = Trove.new()
					for _ = 1, 8 do
						c:Connect(MockSignal, tickFn)
					end
					c:Clean()
				end
			end,
			Janitor = function()
				for _ = 1, 5000 do
					local c = Janitor.new()
					for _ = 1, 8 do
						c:Add(MockSignal:Connect(tickFn), "Disconnect")
					end
					c:Cleanup()
				end
			end,
			Maid = function()
				for _ = 1, 5000 do
					local c = Maid.new()
					for _ = 1, 8 do
						c:GiveTask(MockSignal:Connect(tickFn))
					end
					c:DoCleaning()
				end
			end,
			Broom = function()
				for _ = 1, 5000 do
					local c = Broom.new()
					for _ = 1, 8 do
						c:Connect(MockSignal, tickFn)
					end
					c:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 5000 do
					local c = Cull.new()
					for _ = 1, 8 do
						c:Connect(MockSignal, tickFn)
					end
					c:Clean()
				end
			end,
			Scythe = function()
				for _ = 1, 5000 do
					local id = Scythe.create()
					for _ = 1, 8 do
						Scythe.connect(id, MockSignal, tickFn)
					end
					Scythe.destroy(id)
				end
			end,
		},
	},
	{
		name = "reuse_8_cycles (5k x 8)",
		expectedDelta = 40000,
		runners = {
			Purgare = function()
				local c = Purgare.new()
				for _ = 1, 5000 do
					for i = 1, 8 do
						c:Add(connPool64[i])
					end
					c:Clean()
				end
			end,
			Trove = function()
				local c = Trove.new()
				for _ = 1, 5000 do
					for i = 1, 8 do
						c:Add(connPool64[i])
					end
					c:Clean()
				end
			end,
			Janitor = function()
				local c = Janitor.new()
				for _ = 1, 5000 do
					for i = 1, 8 do
						c:Add(connPool64[i])
					end
					c:Cleanup()
				end
			end,
			Maid = function()
				local c = Maid.new()
				for _ = 1, 5000 do
					for i = 1, 8 do
						c:GiveTask(connPool64[i])
					end
					c:DoCleaning()
				end
			end,
			Broom = function()
				local c = Broom.new()
				for _ = 1, 5000 do
					for i = 1, 8 do
						c:Add(connPool64[i])
					end
					c:Clean()
				end
			end,
			Cull = function()
				local c = Cull.new()
				for _ = 1, 5000 do
					for i = 1, 8 do
						c:Add(connPool64[i])
					end
					c:Clean()
				end
			end,
			Scythe = function()
				local id = Scythe.create()
				for _ = 1, 5000 do
					for i = 1, 8 do
						Scythe.add(id, connPool64[i])
					end
					Scythe.clean(id)
				end
				Scythe.destroy(id)
			end,
		},
	},
	{
		name = "keyed_replace (20k)",
		expectedDelta = 20000,
		runners = {
			Purgare = function()
				local c = Purgare.new()
				for i = 1, 20000 do
					c:Set("slot", destroyPool64[(i % 64) + 1])
				end
				c:Clean()
			end,
			Janitor = function()
				local c = Janitor.new()
				for i = 1, 20000 do
					c:Add(destroyPool64[(i % 64) + 1], "Destroy", "slot")
				end
				c:Cleanup()
			end,
			Maid = function()
				local c = Maid.new()
				for i = 1, 20000 do
					c.slot = destroyPool64[(i % 64) + 1]
				end
				c:DoCleaning()
			end,
			Cull = function()
				local c = Cull.new()
				for i = 1, 20000 do
					c:Set("slot", destroyPool64[(i % 64) + 1])
				end
				c:Clean()
			end,
		},
	},
	{
		name = "keyed_8_clean (5k x 8)",
		expectedDelta = 40000,
		runners = {
			Purgare = function()
				local keys = { "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8" }
				for _ = 1, 5000 do
					local c = Purgare.new()
					for i = 1, 8 do
						c:Set(keys[i], destroyPool64[i])
					end
					c:Clean()
				end
			end,
			Janitor = function()
				local keys = { "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8" }
				for _ = 1, 5000 do
					local c = Janitor.new()
					for i = 1, 8 do
						c:Add(destroyPool64[i], "Destroy", keys[i])
					end
					c:Cleanup()
				end
			end,
			Maid = function()
				local keys = { "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8" }
				for _ = 1, 5000 do
					local c = Maid.new()
					for i = 1, 8 do
						c[keys[i]] = destroyPool64[i]
					end
					c:DoCleaning()
				end
			end,
			Cull = function()
				local keys = { "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8" }
				for _ = 1, 5000 do
					local c = Cull.new()
					for i = 1, 8 do
						c:Set(keys[i], destroyPool64[i])
					end
					c:Clean()
				end
			end,
		},
	},
	{
		name = "extend_4x2_clean (5k)",
		expectedDelta = 40000,
		runners = {
			Purgare = function()
				for _ = 1, 5000 do
					local parent = Purgare.new()
					for i = 1, 4 do
						local child = parent:Extend()
						child:Add(fnPool64[i * 2 - 1])
						child:Add(fnPool64[i * 2])
					end
					parent:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 5000 do
					local parent = Trove.new()
					for i = 1, 4 do
						local child = parent:Extend()
						child:Add(fnPool64[i * 2 - 1])
						child:Add(fnPool64[i * 2])
					end
					parent:Clean()
				end
			end,
			Cull = function()
				for _ = 1, 5000 do
					local parent = Cull.new()
					for i = 1, 4 do
						local child = parent:Extend()
						child:Add(fnPool64[i * 2 - 1])
						child:Add(fnPool64[i * 2])
					end
					parent:Clean()
				end
			end,
		},
	},
	{
		name = "remove_mid_16 (2k x 16)",
		expectedDelta = 32000,
		runners = {
			Purgare = function()
				for _ = 1, 2000 do
					local c = Purgare.new()
					for i = 1, 16 do
						c:Add(destroyPool64[i])
					end
					for i = 5, 12 do
						c:Remove(destroyPool64[i])
					end
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 2000 do
					local c = Trove.new()
					for i = 1, 16 do
						c:Add(destroyPool64[i])
					end
					for i = 5, 12 do
						c:Remove(destroyPool64[i])
					end
					c:Clean()
				end
			end,
		},
	},
	{
		name = "remove_500_of_1000 (20x)",
		expectedDelta = 20000,
		runners = {
			Purgare = function()
				for _ = 1, 20 do
					local c = Purgare.new()
					for i = 1, 1000 do
						c:Add(destroyPool1000[i])
					end
					for i = 1, 500 do
						c:Remove(destroyPool1000[i])
					end
					c:Clean()
				end
			end,
			Trove = function()
				for _ = 1, 20 do
					local c = Trove.new()
					for i = 1, 1000 do
						c:Add(destroyPool1000[i])
					end
					for i = 1, 500 do
						c:Remove(destroyPool1000[i])
					end
					c:Clean()
				end
			end,
		},
	},
}

local function measure(fn: () -> (), expectedDelta: number): number
	local before = counter
	local t0 = os.clock()
	fn()
	local dt = (os.clock() - t0) * 1000
	local delta = counter - before
	assert(delta == expectedDelta, `checksum mismatch: expected {expectedDelta}, got {delta}`)
	return dt
end

local function median(samples: { number }): number
	table.sort(samples)
	return samples[(#samples + 1) // 2]
end

local function mean(samples: { number }): number
	local sum = 0
	for _, v in samples do
		sum += v
	end
	return sum / #samples
end

local csvLines: { string } = {}
if csvPath ~= nil and not csvAppend then
	table.insert(csvLines, "lib,mode,workload,rounds,median_ms,mean_ms,min_ms,max_ms,status")
end

print(`Purgare 7-way benchmark (ms, lower is better) | mode={mode} | rounds={rounds} | pinned={process.env.CELER_PINNED or "no"}`)
local header = string.format("%-28s", "Workload")
for _, lib in LIBS do
	header ..= string.format(" | %8s", lib)
end
print(header)
print(string.rep("-", #header))

for _, w in workloads do
	if matchFilter and not string.find(w.name, matchFilter, 1, true) then
		continue
	end

	for _ = 1, warmup do
		for _, lib in LIBS do
			local fn = w.runners[lib]
			if fn then
				measure(fn, w.expectedDelta)
			end
		end
	end

	local samples: { [string]: { number } } = {}
	for _, lib in LIBS do
		if w.runners[lib] then
			samples[lib] = {}
		end
	end

	for r = 1, rounds do
		if r % 2 == 1 then
			for _, lib in LIBS do
				local fn = w.runners[lib]
				if fn then
					table.insert(samples[lib], measure(fn, w.expectedDelta))
				end
			end
		else
			for idx = #LIBS, 1, -1 do
				local lib = LIBS[idx]
				local fn = w.runners[lib]
				if fn then
					table.insert(samples[lib], measure(fn, w.expectedDelta))
				end
			end
		end
	end

	local line = string.format("%-28s", w.name)
	for _, lib in LIBS do
		local s = samples[lib]
		if s then
			local med = median(s)
			local avg = mean(s)
			line ..= string.format(" | %8.3f", med)
			if csvPath ~= nil then
				table.insert(
					csvLines,
					string.format("%s,%s,%s,%d,%.3f,%.3f,%.3f,%.3f,ok", lib, mode, w.name, rounds, med, avg, s[1], s[#s])
				)
			end
		else
			line ..= " |      n/a"
			if csvPath ~= nil then
				table.insert(csvLines, string.format("%s,%s,%s,%d,,,,,skip", lib, mode, w.name, rounds))
			end
		end
	end
	print(line)
end

if csvPath ~= nil then
	local dir = string.match(csvPath, "^(.*)/[^/]+$")
	if dir and not fs.isDir(dir) then
		fs.writeDir(dir)
	end
	local content = table.concat(csvLines, "\n") .. "\n"
	if csvAppend and fs.isFile(csvPath) then
		fs.writeFile(csvPath, fs.readFile(csvPath) .. content)
	else
		fs.writeFile(csvPath, content)
	end
end
