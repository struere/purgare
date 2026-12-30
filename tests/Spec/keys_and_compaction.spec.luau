--!strict
-- Keyed tasks (Set, Get, RemoveKey, DetachKey), LIFO preservation across
-- replacements, and automatic compaction under heavy interior removal churn.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")

local function load(): any
	return Loader.new({ task = task }):require("src/init.luau")
end

-- 1. Basic Set / Get / RemoveKey / DetachKey and replacement semantics.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	local function make(name: string)
		return {
			name = name,
			Destroy = function()
				table.insert(log, name)
			end,
		}
	end

	assert(cleaner:Get("missing") == nil, "Get on unused cleaner is nil")
	assert(cleaner:RemoveKey("missing") == false, "RemoveKey on unused cleaner is false")
	assert(cleaner:DetachKey("missing") == nil, "DetachKey on unused cleaner is nil")

	local a1 = cleaner:Set("a", make("a1"))
	local b1 = cleaner:Set("b", make("b1"))
	assert(cleaner:Get("a") == a1 and cleaner:Get("b") == b1, "Get returns tracked objects")
	assert(cleaner:Count() == 2)

	-- Replacing "a" cleans a1 immediately and places a2 at the top of LIFO stack.
	local a2 = cleaner:Set("a", make("a2"))
	assert(cleaner:Get("a") == a2, "Get returns replaced object")
	assert(cleaner:Count() == 2)
	Gate.expectLog(log, "a1", "replacing key cleaned old value")

	-- Re-setting exact same object under same key does NOT destroy it.
	assert(cleaner:Set("a", a2) == a2)
	assert(#log == 0, "re-setting same object did not destroy it")

	-- Invalid replacement errors BEFORE destroying existing value!
	local ok = pcall(function()
		cleaner:Set("a", {})
	end)
	assert(not ok, "Set rejects un-cleanable value")
	assert(cleaner:Get("a") == a2 and #log == 0, "existing value preserved on invalid Set")

	-- Set(key, nil) removes and cleans.
	assert(cleaner:Set("b", nil) == nil)
	assert(cleaner:Get("b") == nil and cleaner:Count() == 1)
	Gate.expectLog(log, "b1", "Set(key, nil) cleaned b1")

	-- Set with nil key errors.
	assert(not pcall(function()
		cleaner:Set(nil, make("bad"))
	end), "Set rejects nil key")

	-- Non-string keys (numbers, tables) work too.
	local tableKey = {}
	local c1 = cleaner:Set(tableKey, make("c1"))
	local d1 = cleaner:Set(42, make("d1"))
	assert(cleaner:Get(tableKey) == c1 and cleaner:Get(42) == d1)

	-- DetachKey removes without cleaning and returns the object.
	assert(cleaner:DetachKey(tableKey) == c1)
	assert(cleaner:Get(tableKey) == nil and #log == 0)

	-- RemoveKey removes and cleans.
	assert(cleaner:RemoveKey(42) == true)
	assert(cleaner:RemoveKey(42) == false)
	Gate.expectLog(log, "d1", "RemoveKey cleaned d1")

	-- Removing a keyed object by value (Remove/Detach) also clears its key.
	local e1 = cleaner:Set("e", make("e1"))
	assert(cleaner:Remove(e1) == true)
	assert(cleaner:Get("e") == nil)
	Gate.expectLog(log, "e1", "Remove(obj) cleaned e1 and cleared key")

	local f1 = cleaner:Set("f", make("f1"))
	assert(cleaner:Detach(f1) == true)
	assert(cleaner:Get("f") == nil and #log == 0)

	-- Clean runs remaining ("a" -> a2) and clears key map.
	cleaner:Clean()
	Gate.expectLog(log, "a2", "Clean cleaned remaining keyed task")
	assert(cleaner:Get("a") == nil and cleaner:Count() == 0)
end

-- 2. Custom disposer and custom method name work with Set().
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	cleaner:Set("custom", {
		Stop = function()
			table.insert(log, "stopped")
		end,
	}, "Stop")
	cleaner:Set("disposer", "tag-1", function(v: string)
		table.insert(log, `freed:{v}`)
	end)
	cleaner:Clean()
	Gate.expectLog(log, "freed:tag-1 stopped", "Set supports custom method and disposer")
end

-- 3. Compaction preserves strict LIFO order, key mappings, and child scopes.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { string } = {}

	local items = {}
	local children = {}
	for i = 1, 50 do
		if i % 10 == 0 then
			local child = cleaner:Extend()
			local idx = i
			child:Add(function()
				table.insert(log, `child:{idx}`)
			end)
			children[i] = child
		else
			local idx = i
			local obj = {
				Destroy = function()
					table.insert(log, `item:{idx}`)
				end,
			}
			cleaner:Set(`k{i}`, obj)
			items[i] = obj
		end
	end
	assert(cleaner:Count() == 50)

	-- Remove 40 interior items to trigger multiple compactions.
	for i = 1, 49 do
		if i % 5 ~= 0 then
			assert(cleaner:DetachKey(`k{i}`) == items[i])
		end
	end
	-- Surviving items: 5, 10(child), 15, 20(child), 25, 30(child), 35, 40(child), 45, 50(child) -> 10 total.
	assert(cleaner:Count() == 10, `expected 10 surviving items, got {cleaner:Count()}`)

	-- Verify every surviving key still maps to the exact object after compaction!
	for _, i in { 5, 15, 25, 35, 45 } do
		assert(cleaner:Get(`k{i}`) == items[i], `key k{i} survived compaction`)
	end

	-- Destroy child 20 manually AFTER compaction (verifies _parentIndex was updated!).
	children[20]:Destroy()
	Gate.expectLog(log, "child:20", "child 20 destroyed independently after compaction")
	assert(cleaner:Count() == 9, `expected 9 after child 20 unlink, got {cleaner:Count()}`)

	-- Remove key k25 after compaction.
	assert(cleaner:RemoveKey("k25") == true)
	Gate.expectLog(log, "item:25", "k25 removed after compaction")
	assert(cleaner:Count() == 8)

	-- Clean remaining and verify EXACT LIFO order!
	cleaner:Clean()
	Gate.expectLog(
		log,
		"child:50 item:45 child:40 item:35 child:30 item:15 child:10 item:5",
		"exact LIFO order preserved across multiple compactions"
	)
	assert(cleaner:Count() == 0)
end

-- 4. High-frequency top-of-stack Set churn does not leak or grow backing arrays.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local cleaned = 0
	for _ = 1, 1000 do
		cleaner:Set("hot", function()
			cleaned += 1
		end)
	end
	assert(cleaned == 999, `expected 999 replaced cleanups, got {cleaned}`)
	assert(cleaner:Count() == 1)
	assert((cleaner :: any)._size == 2, `top-of-stack churn keeps _size == 2 (1 slot), got {(cleaner :: any)._size}`)
	cleaner:Clean()
	assert(cleaned == 1000 and cleaner:Count() == 0)
end

-- 5. Large cleaner (>= 32 items) activates lazy O(1) object index, handles
-- unique removals, duplicates, subsequent additions, compactions, and strict LIFO.
do
	local Purgare = load()
	local cleaner = Purgare.new()
	local log: { number } = {}

	local objs = {}
	for i = 1, 100 do
		local idx = i
		local o = {
			Destroy = function()
				table.insert(log, idx)
			end,
		}
		objs[i] = o
		cleaner:Add(o)
	end

	-- Duplicate object added twice on a large indexed cleaner.
	local dupCalls = 0
	local dup = {
		Destroy = function()
			dupCalls += 1
		end,
	}
	cleaner:Add(dup)
	cleaner:Add(dup)
	assert(cleaner:Count() == 102)

	-- First Remove triggers lazy O(1) index; remove 90 interior items (triggers compactions!).
	for i = 1, 90 do
		assert(cleaner:Detach(objs[i]) == true, `Detach objs[{i}]`)
	end
	assert(cleaner:Detach(objs[1]) == false, "already-detached object returns false")
	assert(cleaner:Count() == 12)

	-- Add a new object while indexed, then remove it via O(1) index.
	local extra = { Destroy = function() end }
	cleaner:Add(extra)
	assert(cleaner:Remove(extra) == true)
	assert(cleaner:Remove(extra) == false)

	-- Remove duplicate twice: each call removes one occurrence!
	assert(cleaner:Remove(dup) == true and dupCalls == 1)
	assert(cleaner:Remove(dup) == true and dupCalls == 2)
	assert(cleaner:Remove(dup) == false and dupCalls == 2)

	-- Remaining 10 items (91..100) must clean in exact LIFO order 100..91!
	cleaner:Clean()
	assert(#log == 10, `expected 10 remaining cleaned, got {#log}`)
	for idx = 1, 10 do
		assert(log[idx] == 101 - idx, `LIFO index {idx}: expected {101 - idx}, got {log[idx]}`)
	end
	assert(cleaner:Count() == 0)
end

finished()
print("keys_and_compaction.spec: all keyed and compaction tests passed")
