--!strict
-- Each marked line must be reported by the type checker.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Purgare = require(ReplicatedStorage.Purgare)

local cleaner = Purgare.new()
local part = Instance.new("Part")

type CustomSignal<T...> = {
	Connect: (self: CustomSignal<T...>, fn: (T...) -> ()) -> Purgare.Connection,
	Once: (self: CustomSignal<T...>, fn: (T...) -> ()) -> Purgare.Connection,
}
local customSignal: CustomSignal<string, number> = {} :: any

local function wrong()
	local badPart: string = cleaner:Add(part) -- error: Add preserves Part, not string
	cleaner:Add(part, 123) -- error: cleanup must be string or function
	cleaner:Add(part, function(x: number) return x end) -- error: disposer parameter must match Part
	local badClone: Sound = cleaner:Clone(part) -- error: Clone preserves Part, not Sound
	cleaner:Clone("not-an-instance") -- error: Clone requires an Instance
	cleaner:Connect(customSignal, function(_name: number, _score: number) end) -- error: listener parameter mismatch
	cleaner:Once(customSignal, function(_name: string, _score: string) end) -- error: Once listener parameter mismatch
	cleaner:Connect("not-a-signal", function() end) -- error: not connectable
	cleaner:Connect(part.AncestryChanged, "not-a-function") -- error: callback must be a function
	cleaner:BindToRenderStep(123, 0, function() end) -- error: name must be string
	cleaner:Spawn(function(_x: number) end, "wrong") -- error: Spawn arg type mismatch
	cleaner:Delay("1", function() end) -- error: seconds must be number
	cleaner:Defer(function(_x: string) end, 42) -- error: Defer arg type mismatch
	cleaner:AddPromise({}) -- error: not a PromiseLike
	cleaner:AttachToInstance("not-an-instance") -- error: AttachToInstance requires Instance
	local badCount: string = cleaner:Count() -- error: Count returns number
	local badDestroyed: number = cleaner:IsDestroyed() -- error: IsDestroyed returns boolean
	cleaner:NonExistent() -- error: unknown method
	print(badPart, badClone, badCount, badDestroyed)
end

return wrong
