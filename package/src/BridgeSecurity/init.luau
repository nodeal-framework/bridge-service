--!native
--!optimize 2

--[[
    © 2026 Nodeal Official Package. All rights reserved.

    This source code is open-source and free for modification and use in your projects.
    However, you may not sell, sublicense, or distribute this framework (or 
    any rebranded version of it) as a standalone product.

    Any public use or redistribution of this module requires this header 
    to remain intact in the source code. For the complete license terms, 
    please visit: https://www.nodeal.dev/license
]]

local __=_G()

--// Native globals //--

local buffer = buffer
local math = math
local os = os
local table = table
local utf8 = utf8
local typeof = game:GetNative("typeof")
local select = select
local setmetatable = setmetatable
local tostring = tostring

--// Services //--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local ServerStorage = game:GetService("ServerStorage")

--// Modules //--

local Protocol = require(script.Parent.BridgeProtocol)

--// Types //--

export type Config = {
	Seal: boolean?,
	MaxReliableBytes: number?,
	MaxBytesPerSecond: number?,
	MaxCallsPerSecond: number?,
	MaxInFlight: number?,
	MaxDepth: number?,
	MaxNodes: number?,
	DeepValidation: boolean?,
	MaxStrikes: number?,
	OnViolation: ((Player: Player, Reason: string, Detail: string?) -> ())?,
	Debug: boolean?,
}

export type State = {
	Key: number,
	Last: { number },
	Tokens: number,
	At: number,
	Second: number,
	Calls: { [number]: number },
	Running: number,
	ByEndpoint: { [number]: number },
	Strikes: number,
}

--// Constants //--

local RELIABLE_SEAL_BYTES = 6
local UNRELIABLE_PAYLOAD_BYTES = 900
local SEAL_WINDOW = 4096
local SEAL_SALT = "nodeal-bridge"
local FLOOD_OVERHEAD = 32
local DEFAULT_DEPTH = 16
local DEFAULT_NODES = 4096
local UNRELIABLE_LANE = 2

--// Module //--

local Security = {
	Seed = 0,
}

local config: Config = {}
local isStudio = RunService:IsStudio()
local states: { [Player]: State } = setmetatable({}, { __mode = "k" })
local logged: { [Player]: number } = setmetatable({}, { __mode = "k" })
local sent = { 0, 0 }
local mineKey: number? = nil
local poison = 0
local sealed = false
local reliableCap = 16384
local previousRate = 0
local stats = {
	Invalid = 0,
	RateLimited = 0,
	Dropped = 0,
	Strikes = 0,
}

--// Private //--

--[=[
	Builds the seal key of a player for the current session.

	@param Player The player to key.
	@return A 32 bit key.
]=]
local function key(Player: Player): number
	return Protocol.hash(`{SEAL_SALT}:{Player.UserId}:{Security.Seed}`)
end

--[=[
	Creates the per-player state.

	@param Player The player state owner.
	@return A fresh state table.
]=]
local function enter(Player: Player): State
	local State: State = {
		Key = key(Player),
		Last = { 0, 0 },
		Tokens = (config.MaxBytesPerSecond or 0) * 2,
		At = os.clock(),
		Second = 0,
		Calls = {},
		Running = 0,
		ByEndpoint = {},
		Strikes = 0,
	}

	states[Player] = State

	return State
end

--[=[
	Tests whether an instance may be handed to a server handler.

	@param Value The instance a client sent.
	@param Player The sender.
	@return True when the instance is visible to that player.
]=]
local function isVisible(Value: Instance, Player: Player): boolean
	if Value:IsDescendantOf(ServerStorage) or Value:IsDescendantOf(ServerScriptService) then
		return false
	end

	return Value:IsA("Player") or Value:IsDescendantOf(Player) or not Value:IsDescendantOf(Players)
end

--[=[
	Recursively checks one value a client sent.

	@param Value The value to inspect.
	@param Player The sender.
	@param Depth The current table depth.
	@param Budget The remaining node budget.
	@return True when the value is safe, and the remaining budget.
]=]
local function isSane(Value: any, Player: Player, Depth: number, Budget: number): (boolean, number)
	local Kind = typeof(Value)
	local Limit = config.MaxDepth or 0
	local DepthLimit = if Limit > 0 then Limit else DEFAULT_DEPTH

	if Kind == "number" then
		return Value - Value == 0, Budget
	elseif Kind == "string" then
		return utf8.len(Value) ~= nil, Budget
	elseif Kind == "table" then
		if Depth >= DepthLimit then
			return false, Budget
		end

		for Key, Item in Value do
			Budget -= 1

			if Budget < 0 then
				return false, Budget
			end

			local Ok
			Ok, Budget = isSane(Key, Player, Depth + 1, Budget)

			if not Ok then
				return false, Budget
			end

			Ok, Budget = isSane(Item, Player, Depth + 1, Budget)

			if not Ok then
				return false, Budget
			end
		end

		return true, Budget
	elseif Kind == "Vector3" or Kind == "Vector2" then
		return Value.Magnitude < math.huge, Budget
	elseif Kind == "CFrame" then
		return Value.Position.Magnitude < math.huge and Value.LookVector.Magnitude < 2, Budget
	elseif Kind == "Instance" then
		return isVisible(Value, Player), Budget
	end

	return true, Budget
end

--// Public //--

--[=[
	Points the guard at the live service configuration.

	@param Service The BridgeService table holding the public settings.
	@param Sealed The seal state frozen at the first packet, when known.
	@param Cap The reliable packet cap frozen at the first packet, when known.
]=]
function Security.configure(Service: Config, Sealed: boolean?, Cap: number?): ()
	config = Service

	local FrozenSeal = if Sealed ~= nil then Sealed else config.Seal == true
	local Rate = config.MaxBytesPerSecond or 0

	if Cap ~= nil then
		reliableCap = math.max(Cap, 256)
	end

	if FrozenSeal ~= sealed or Rate ~= previousRate then
		sealed = FrozenSeal
		previousRate = Rate
		states = setmetatable({}, { __mode = "k" })
	end
end

--[=[
	Sets the session seed both sides derive their seal keys from.

	@param Seed The server seed, or the seed read from the reliable remote.
]=]
function Security.setSeed(Seed: number): ()
	Security.Seed = Seed
	mineKey = nil
	states = setmetatable({}, { __mode = "k" })
end

--[=[
	Counts an offence and reports it. A configured strike limit kicks outside Studio.

	@param Player The offending player.
	@param Reason The short reason printed to developers.
	@param Detail Optional endpoint name or extra context.
	@return Always false, so callers can `return Security.strike(...)`.
]=]
function Security.strike(Player: Player, Reason: string, Detail: string?): boolean
	local State = states[Player] or enter(Player)
	State.Strikes += 1
	stats.Strikes += 1

	if config.OnViolation then
		config.OnViolation(Player, Reason, Detail)
	end

	if isStudio then
		-- One line per second per player: a spammer must not flood the output.
		local Now = os.clock()
		local Last = logged[Player]

		if not Last or Now - Last >= 1 then
			logged[Player] = Now
			warn(`[Bridge] {Player.Name} broke the protocol: {Reason}` .. (if Detail then ` ({Detail})` else ""))
		end
	elseif (config.MaxStrikes or 0) > 0 and State.Strikes >= (config.MaxStrikes or 0) then
		Player:Kick("Connection lost.")
	end

	return false
end

--[=[
	Checks whether a client packet may be read.

	@param Player The sender.
	@param Packet The packet value the remote handed over.
	@param Lane The reliable or unreliable lane.
	@return True when the packet passed every enabled check.
]=]
function Security.open(Player: Player, Packet: any, Lane: number): boolean
	if typeof(Packet) ~= "buffer" then
		stats.Invalid += 1
		return Security.strike(Player, "Type")
	end

	local Size = buffer.len(Packet)
	local Cap = if Lane == UNRELIABLE_LANE then math.min(UNRELIABLE_PAYLOAD_BYTES, reliableCap) else reliableCap

	if Size < 1 or Size > Cap then
		stats.Invalid += 1
		return Security.strike(Player, "Size", tostring(Size))
	end

	local State = states[Player] or enter(Player)

	if sealed then
		if Size < RELIABLE_SEAL_BYTES then
			stats.Invalid += 1
			return Security.strike(Player, "Size")
		end

		local Number = buffer.readu16(Packet, 0)

		if buffer.readu32(Packet, 2) ~= Protocol.mix(State.Key + Lane, Number) then
			stats.Invalid += 1
			return Security.strike(Player, "Seal")
		end

		local Ahead = (Number - State.Last[Lane]) % 65536

		if Ahead == 0 or Ahead > SEAL_WINDOW then
			if Lane == UNRELIABLE_LANE then
				stats.Dropped += 1
				return false
			end

			stats.Invalid += 1
			return Security.strike(Player, "Replay")
		end

		State.Last[Lane] = Number
	end

	local Rate = config.MaxBytesPerSecond or 0

	if Rate > 0 then
		local Now = os.clock()
		local Burst = Rate * 2
		local Tokens = math.min(Burst, State.Tokens + (Now - State.At) * Rate) - Size - FLOOD_OVERHEAD
		State.At = Now

		if Tokens < 0 then
			if Tokens < -Burst then
				State.Tokens = -Burst
				stats.RateLimited += 1
				return Security.strike(Player, "Flood")
			end

			State.Tokens = Tokens
			stats.RateLimited += 1
			return false
		end

		State.Tokens = Tokens
	end

	return true
end

--[=[
	Checks one endpoint call against the client's second budget.

	@param Player The sender.
	@param Id The endpoint id.
	@param Most The endpoint limit, or zero to use the global one.
	@return True when the call may run.
]=]
function Security.allow(Player: Player, Id: number, Most: number): boolean
	local Limit = if Most > 0 then Most else (config.MaxCallsPerSecond or 0)

	if Limit <= 0 then
		return true
	end

	local State = states[Player] or enter(Player)
	local Second = os.clock() // 1

	if State.Second ~= Second then
		State.Second = Second
		table.clear(State.Calls)
	end

	local Count = (State.Calls[Id] or 0) + 1
	State.Calls[Id] = Count

	if Count > Limit then
		stats.RateLimited += 1

		if Count == Limit * 4 then
			Security.strike(Player, "Spam", tostring(Id))
		end

		return false
	end

	return true
end

--[=[
	Takes one handler slot for a player, globally and on this endpoint.

	@param Player The client whose handler is starting.
	@param Id The endpoint id.
	@param Most The endpoint limit, or zero to use the global one.
	@return Whether the call may run, and whether it took a slot to release.
]=]
function Security.enter(Player: Player, Id: number, Most: number): (boolean, boolean)
	local Global = config.MaxInFlight or 0
	local Limit = if Most > 0 then Most else Global

	if Limit <= 0 then
		return true, false
	end

	local State = states[Player] or enter(Player)
	local Running = State.ByEndpoint[Id] or 0

	if Running >= Limit or (Global > 0 and State.Running >= Global) then
		return false, false
	end

	State.ByEndpoint[Id] = Running + 1
	State.Running += 1

	return true, true
end

--[=[
	Releases one handler slot.

	@param Player The client whose handler finished.
	@param Id The endpoint id.
]=]
function Security.leave(Player: Player, Id: number): ()
	local State = states[Player]

	if not State then
		return
	end

	local Running = State.ByEndpoint[Id] or 0

	if Running > 0 then
		State.ByEndpoint[Id] = if Running > 1 then Running - 1 else nil
	end

	if State.Running > 0 then
		State.Running -= 1
	end
end

--[=[
	Checks every value a client sent before a handler sees it.

	@param Player The sender.
	@param ... The decoded arguments.
	@return True when all values pass, or when deep validation is off.
]=]
function Security.sane(Player: Player?, ...: any): boolean
	if not Player then
		return true
	end

	local Budget = if (config.MaxNodes or 0) > 0 then config.MaxNodes or 0 else DEFAULT_NODES

	for Index = 1, select("#", ...) do
		local Ok
		Ok, Budget = isSane((select(Index, ...)), Player, 0, Budget)

		if not Ok then
			stats.Invalid += 1
			return false
		end
	end

	return true
end

--[=[
	Signs a client packet in its first six bytes.

	@param Packet The packet about to be sent.
	@param Lane The reliable or unreliable lane.
]=]
function Security.seal(Packet: buffer, Lane: number): ()
	local Player = Players.LocalPlayer

	if not Player then
		return
	end

	local Key = mineKey or key(Player)
	mineKey = Key

	local Number = (sent[Lane] + 1) % 65536
	sent[Lane] = Number

	buffer.writeu16(Packet, 0, Number)
	buffer.writeu32(Packet, 2, Protocol.mix(Key + Lane + poison * 7919, Number))
end

--[=[
	Desynchronises this client's seal after the loader reports tampering.

	@param Amount The poison amount.
]=]
function Security.poison(Amount: number): ()
	poison += Amount
end

--[=[
	Forgets a player that left.

	@param Player The leaving player.
]=]
function Security.forget(Player: Player): ()
	states[Player] = nil
	logged[Player] = nil
end

--[=[
	Returns the guard counters.

	@return A copy of the counters.
]=]
function Security.getStats(): { [string]: number }
	return {
		Invalid = stats.Invalid,
		RateLimited = stats.RateLimited,
		Dropped = stats.Dropped,
		Strikes = stats.Strikes,
	}
end

return __(Security)
