--!strict
-- Must type-check with no errors.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Purgare = require(ReplicatedStorage.Purgare)

local version: string = Purgare.VERSION
local cleaner: Purgare.Purgare = Purgare.new()
local isCleaner: boolean = Purgare.is(cleaner)
print(version, isCleaner)

-- Add preserves generic type T across Instances, functions, threads, and custom objects.
local part: Part = cleaner:Add(Instance.new("Part"))
local cb: () -> () = cleaner:Add(function() end)
local co: thread = cleaner:Add(task.spawn(function() end))

type Handle = { id: number, Release: (self: Handle) -> () }
local handle: Handle = { id = 1, Release = function(_self: Handle) end }
local trackedHandle: Handle = cleaner:Add(handle, "Release")
local disposerHandle: Handle = cleaner:Add(handle, function(h: Handle)
	print(h.id)
end)
print(part.Name, cb, co, trackedHandle.id, disposerHandle.id)

-- Keyed tasks
local keyedPart: Part = cleaner:Set("weapon", Instance.new("Part"))
local fetched: any = cleaner:Get("weapon")
local removedKey: boolean = cleaner:RemoveKey("weapon")
local detachedKey: any = cleaner:DetachKey("weapon")
print(keyedPart.Name, fetched, removedKey, detachedKey)

-- Remove / Detach
local removed: boolean = cleaner:Remove(part)
local detached: boolean = cleaner:Detach(handle)
print(removed, detached)

-- Engine RBXScriptSignal + custom Nuntiare-shaped Signal<T...>
local engineConn: Purgare.Connection = cleaner:Connect(RunService.Heartbeat, function(dt: number)
	print(dt)
end)
local engineOnce: Purgare.Connection = cleaner:Once(part.AncestryChanged, function(child: Instance, parent: Instance?)
	print(child, parent)
end)
local enginePar: Purgare.Connection = cleaner:ConnectParallel(RunService.Heartbeat, function(dt: number)
	print(dt)
end)
print(engineConn.Connected, engineOnce.Connected, enginePar.Connected)

type CustomSignal<T...> = {
	Connect: (self: CustomSignal<T...>, fn: (T...) -> ()) -> Purgare.Connection,
	Once: (self: CustomSignal<T...>, fn: (T...) -> ()) -> Purgare.Connection,
}
local customSignal: CustomSignal<string, number> = {} :: any
local customConn: Purgare.Connection = cleaner:Connect(customSignal, function(name: string, score: number)
	print(name, score)
end)
local customOnce: Purgare.Connection = cleaner:Once(customSignal, function(name: string, score: number)
	print(name, score)
end)
print(customConn, customOnce)

-- BindToRenderStep
cleaner:BindToRenderStep("Camera", Enum.RenderPriority.Camera.Value, function(dt: number)
	print(dt)
end)

-- Construct (table.new and function)
type Widget = { label: string, Destroy: (self: Widget) -> () }
local WidgetClass = {
	new = function(label: string): Widget
		return { label = label, Destroy = function() end }
	end,
}
local widget: Widget = cleaner:Construct(WidgetClass, "ok")
local made: Widget = cleaner:Construct(function(label: string): Widget
	return { label = label, Destroy = function() end }
end, "fn")
print(widget.label, made.label)

-- Clone preserves concrete Instance subclass
local clonedPart: Part = cleaner:Clone(part)
print(clonedPart.Size)

-- Task helpers
local t1: thread = cleaner:Spawn(function(x: number, y: string)
	print(x, y)
end, 1, "a")
local t2: thread = cleaner:Delay(0.5, function(x: number)
	print(x)
end, 2)
local t3: thread = cleaner:Defer(function(s: string)
	print(s)
end, "deferred")
print(t1, t2, t3)

-- Promise
type MyPromise = {
	getStatus: (self: MyPromise) -> string,
	finally: (self: MyPromise, fn: (...any) -> ...any) -> MyPromise,
	cancel: (self: MyPromise) -> (),
	tag: string,
}
local p: MyPromise = ({} :: any) :: MyPromise
local trackedPromise: MyPromise = cleaner:AddPromise(p)
print(trackedPromise.tag)

-- Extend (anonymous and keyed), AttachToInstance, WrapClean, WrapDestroy, Clean, Destroy, introspection
local child: Purgare.Purgare = cleaner:Extend()
local keyedChild: Purgare.Purgare = cleaner:Extend("activeTab")
local attached: Purgare.Connection = child:AttachToInstance(part)
local wrapClean: () -> () = child:WrapClean()
local wrapDestroy: () -> () = child:WrapDestroy()
local count: number = cleaner:Count()
local cleaning: boolean = cleaner:IsCleaning()
local destroyed: boolean = cleaner:IsDestroyed()
print(keyedChild, attached, wrapClean, wrapDestroy, count, cleaning, destroyed)

cleaner:Clean()
cleaner:Destroy()

return cleaner
