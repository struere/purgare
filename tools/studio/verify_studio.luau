--!strict
-- Real Roblox Studio engine smoke test for Purgare.
-- Drop Purgare into ReplicatedStorage.Purgare and run this in Studio (Server
-- script, LocalScript, or Command Bar) to verify real engine Instances,
-- RBXScriptSignals, RBXScriptConnections, Instance.Destroying, already-destroyed
-- Instances, RunService:BindToRenderStep (client), and task scheduling.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Purgare = require(ReplicatedStorage:WaitForChild("Purgare") :: ModuleScript)

-- 1. Real Instance + RBXScriptConnection + LIFO order
do
	local cleaner = Purgare.new()
	local folder = cleaner:Add(Instance.new("Folder"))
	folder.Name = "PurgareStudioTest"
	local cloned = cleaner:Clone(folder)
	cloned.Parent = folder
	local conn = cleaner:Connect(folder.ChildAdded, function() end)
	assert(conn.Connected, "RBXScriptConnection is connected")
	assert(cleaner:Count() == 3)
	cleaner:Destroy()
	assert(not conn.Connected, "RBXScriptConnection disconnected on Destroy")
	assert(cleaner:IsDestroyed() and cleaner:Count() == 0)
end

-- 2. AttachToInstance works BEFORE parenting to Workspace and fires on Destroy
do
	local cleaner = Purgare.new()
	local part = Instance.new("Part")
	local cleaned = false
	cleaner:Add(function()
		cleaned = true
	end)
	local conn = cleaner:AttachToInstance(part)
	assert(conn.Connected)
	part:Destroy()
	task.wait()
	assert(cleaned and cleaner:IsDestroyed() and not conn.Connected, "AttachToInstance cleaned unparented Part on Destroy")
end

-- 3. AttachToInstance on an ALREADY-destroyed Instance destroys cleaner immediately
do
	local cleaner = Purgare.new()
	local cleaned = false
	cleaner:Add(function()
		cleaned = true
	end)
	local doomed = Instance.new("Part")
	doomed:Destroy()
	local conn = cleaner:AttachToInstance(doomed)
	assert(cleaned and cleaner:IsDestroyed() and not conn.Connected, "AttachToInstance detected already-destroyed Instance")
end

-- 4. Self-cancelling task.delay and auto-pruning task.delay / task.defer / task.spawn
do
	local cleaner = Purgare.new()
	local otherRan = false
	cleaner:Add(function()
		otherRan = true
	end)
	cleaner:Delay(0.02, function()
		cleaner:Destroy()
	end)
	task.wait(0.08)
	assert(otherRan and cleaner:IsDestroyed(), "self-cancelling Delay destroyed cleanly")

	local longLived = Purgare.new()
	local hits = 0
	for _ = 1, 10 do
		longLived:Delay(0.01, function()
			hits += 1
		end)
		longLived:Defer(function()
			hits += 1
		end)
		longLived:Spawn(function()
			task.wait(0.01)
			hits += 1
		end)
	end
	task.wait(0.1)
	assert(hits == 30 and longLived:Count() == 0, `all 30 engine tasks ran and auto-detached (hits={hits}, count={longLived:Count()})`)
	longLived:Destroy()
end

-- 5. Client-only: BindToRenderStep
if RunService:IsClient() then
	local cleaner = Purgare.new()
	local frames = 0
	cleaner:BindToRenderStep("PurgareStudioSmoke", Enum.RenderPriority.Last.Value, function()
		frames += 1
	end)
	RunService.RenderStepped:Wait()
	RunService.RenderStepped:Wait()
	local before = frames
	assert(before >= 1, "BindToRenderStep ran")
	cleaner:Destroy()
	RunService.RenderStepped:Wait()
	RunService.RenderStepped:Wait()
	assert(frames == before, "BindToRenderStep unbound cleanly on Destroy")
end

print("Purgare Studio verification passed!")
