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
local typeof = game:GetNative("typeof")
local select = select
local task = task
local coroutine = coroutine
local warn = warn
local error = error
local setmetatable = setmetatable
local type = type
local pcall = pcall
local tostring = tostring
local Instance = Instance
local Random = Random

--// Types //--

export type Config = {
	Debug: boolean?,
	Timeout: number?,
	Batching: boolean?,
	FlushOnCall: boolean?,
	CompactIds: boolean?,
	MaxReliableBytes: number?,
	Seal: boolean?,
	MaxBytesPerSecond: number?,
	MaxCallsPerSecond: number?,
	MaxInFlight: number?,
	MaxPendingCalls: number?,
	MaxDepth: number?,
	MaxNodes: number?,
	DeepValidation: boolean?,
	MaxStrikes: number?,
	OnViolation: ((Player: Player, Reason: string, Detail: string?) -> ())?,
}

export type Endpoint = {
	Id: number,
	Name: string,
	Lane: number,
	Returns: boolean,
	Args: any,
	Results: any?,
	Dynamic: boolean,
	ResultsDynamic: boolean,
	Arity: number,
	Handler: ((Header: any, ...any) -> ...any)?,
	WantsHeader: boolean,
	Rate: number,
	MaxInFlight: number,
	DeepValidation: boolean,
}

--// Services //--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--// Modules //--

local Protocol = require(script.Parent.BridgeProtocol)
local Security = require(script.Parent.BridgeSecurity)

--// Constants //--

local RELIABLE = 1
local UNRELIABLE = 2
local ANSWER = 0
local RELIABLE_REMOTE_NAME = "Bridge"
local UNRELIABLE_REMOTE_NAME = "BridgeUnreliable"
local REMOTE_AWAIT_TIMEOUT = 15
local UNRELIABLE_CAP = 900
local UNRELIABLE_FRAME_BYTES = UNRELIABLE_CAP - 6
local RELIABLE_CAP = 16384
local SEAL_BYTES = 6
local PARKED_BYTES = 1048576
local HELD_FRAMES = 64
local SWEEP_SECONDS = 0.25
local TIMEOUT_DEFAULT = 10
local BUFFER_INITIAL_BYTES = 4096

--// Module //--

local BufferizeService = game:GetService("BufferizeService")

local Transport = {
	Debug = false,
	DYNAMIC = BufferizeService.new(),
	Compact = true,
	Seal = true,
	ReliableCap = RELIABLE_CAP,
	IdWidth = 1,
	ControlId = Protocol.COMPACT_CONTROL_ID,
	ManifestHash = 0,
	OnHandled = nil,
	CanRewrite = true,
}

local isClient = RunService:IsClient()
local isServer = RunService:IsServer()

local config: Config = {}
local Remotes: { [number]: any } = {}
local endpointsById: { [number]: Endpoint } = {}
local endpointsByName: { [string]: Endpoint } = {}
local up: { [number]: any } = {}
local down: { [Player]: any } = setmetatable({}, { __mode = "k" })
local dirty: { any } = {}
local opened = not isClient
local held: { [number]: { buffer } } = {}
local blocked: { [Player]: boolean } = setmetatable({}, { __mode = "k" })
local threads: { [number]: thread } = {}
local asked: { [number]: Endpoint } = {}
local owners: { [number]: Player? } = {}
local pending: { [any]: number } = {}
local deadlines: { [number]: number } = {}
local waiting = 0
local lastCall = 0
local nextSweep = 0
local heartbeat: RBXScriptConnection? = nil
local scratch = buffer.create(BUFFER_INITIAL_BYTES)
local argScratch = buffer.create(BUFFER_INITIAL_BYTES)
local stats = {
	BytesIn = 0,
	BytesOut = 0,
	PacketsIn = 0,
	PacketsOut = 0,
	FramesIn = 0,
	FramesOut = 0,
	Calls = 0,
	Dropped = 0,
}

local join: (Player: Player) -> any
local flush: (Stream: any) -> ()
local flushAll: () -> ()
local take: (CallId: number) -> thread?
local receive: (Packet: buffer, Offset: number, Player: Player?) -> ()

--// Private //--

--[=[
	Logs one debug line.

	@param Message The message to print.
]=]
local function log(Message: string): ()
	if Transport.Debug then
		print(`[Bridge] {Message}`)
	end
end

--[=[
	Builds the context one received packet hands to its handlers.

	@param Player The sender, or nil on the client.
	@param PacketSize The packet byte count.
	@return The context.
]=]
local function makeHeader(Player: Player?, PacketSize: number): any
	return {
		Player = Player,
		ReceivedAt = os.clock(),
		PacketSize = PacketSize,
		SendAt = nil,
	}
end

--[=[
	Grows a module scratch buffer.

	@param Data The current buffer.
	@param Needed The byte count it must hold.
	@return The same buffer, or a larger one.
]=]
local function grow(Data: buffer, Needed: number): buffer
	if buffer.len(Data) >= Needed then
		return Data
	end

	return buffer.create(math.max(Needed, buffer.len(Data) * 2))
end

--[=[
	Marks a stream as having frames to send.

	@param Stream The stream that changed.
]=]
local function markDirty(Stream: any): ()
	if not Stream.Queued then
		Stream.Queued = true
		table.insert(dirty, Stream)
	end
end

--[=[
	Creates the two client streams.

]=]
local function createUpStreams(): ()
	local Head = if Transport.Seal then SEAL_BYTES else 0
	local ReliableCap = Transport.ReliableCap
	local UnreliableCap = math.min(UNRELIABLE_CAP, ReliableCap)
	local Reliable = up[RELIABLE]
	local Unreliable = up[UNRELIABLE]

	-- Reuse a stream whose layout still matches: a Configure between Build and
	-- the first packet must not throw away frames already queued.
	if not Reliable or Reliable.Head ~= Head or Reliable.Cap ~= ReliableCap then
		up[RELIABLE] = Protocol.createStream(Head, ReliableCap, RELIABLE, nil)
	end

	if not Unreliable or Unreliable.Head ~= Head or Unreliable.Cap ~= UnreliableCap then
		up[UNRELIABLE] = Protocol.createStream(Head, UnreliableCap, UNRELIABLE, nil)
	end
end

--[=[
	Creates or finds a remote on the server, waits for it on the client.

	@param ClassName The remote class.
	@param Name The instance name.
	@return The remote instance.
]=]
local function remote(ClassName: string, Name: string): any
	if isServer then
		local Found = ReplicatedStorage:FindFirstChild(Name)

		if Found then
			assert(Found.ClassName == ClassName, `[Bridge] '{Name}' exists but is a {Found.ClassName}`)
			return Found
		end

		local Made = Instance.new(ClassName)
		Made.Name = Name
		Made.Parent = ReplicatedStorage

		return Made
	end

	local Found = ReplicatedStorage:WaitForChild(Name, REMOTE_AWAIT_TIMEOUT)
	assert(Found, `[Bridge] remote '{Name}' never arrived`)

	return Found
end

--[=[
	Publishes or reads the session seed used by the seal.

]=]
local function applySeal(): ()
	local Reliable = Remotes[RELIABLE]

	if not Reliable then
		return
	end

	if isServer then
		if Transport.Seal then
			local Seed = Security.Seed

			if Seed == 0 then
				Seed = Random.new():NextInteger(1, 2147483647)
				Security.setSeed(Seed)
			end

			Reliable:SetAttribute("Seed", Seed)
		else
			Security.setSeed(0)
			-- Zero, not nil: the client must be able to tell "off" from "not replicated yet".
			Reliable:SetAttribute("Seed", 0)
		end

		return
	end

	local Seed = Reliable:GetAttribute("Seed")

	if Seed == nil and Transport.Seal then
		-- Attribute replication can trail the instance by a frame: wait a bounded moment.
		local Deadline = os.clock() + 5

		repeat
			task.wait()
			Seed = Reliable:GetAttribute("Seed")
		until Seed ~= nil or os.clock() >= Deadline
	end

	if Seed == nil then
		warn("[Bridge] the server never published a seal seed: staying unsealed")
		Transport.Seal = false
		config.Seal = false
		Security.setSeed(0)
		return
	end

	local ServerSeal = Seed > 0

	if Transport.Seal ~= ServerSeal then
		warn(`[Bridge] following the server: Seal = {ServerSeal}`)
	end

	Transport.Seal = ServerSeal
	config.Seal = ServerSeal
	Security.setSeed(Seed)
end

--[=[
	Builds the remotes and wires the inbound events once.

]=]
local function start()
	if Remotes[RELIABLE] then
		return
	end

	Remotes[RELIABLE] = remote("RemoteEvent", RELIABLE_REMOTE_NAME)
	Remotes[UNRELIABLE] = remote("UnreliableRemoteEvent", UNRELIABLE_REMOTE_NAME)

	applySeal()

	if isClient then
		createUpStreams()

		Remotes[RELIABLE].OnClientEvent:Connect(function(Packet: any)
			Transport.CanRewrite = false
			if typeof(Packet) ~= "buffer" then
				stats.Dropped += 1
				return
			end

			stats.PacketsIn += 1
			stats.BytesIn += buffer.len(Packet)
			receive(Packet, 0, nil)
		end)

		Remotes[UNRELIABLE].OnClientEvent:Connect(function(Packet: any)
			Transport.CanRewrite = false
			if typeof(Packet) ~= "buffer" then
				stats.Dropped += 1
				return
			end

			stats.PacketsIn += 1
			stats.BytesIn += buffer.len(Packet)
			receive(Packet, 0, nil)
		end)
	else
		Remotes[RELIABLE].OnServerEvent:Connect(function(Player: Player, Packet: any)
			Transport.CanRewrite = false
			stats.PacketsIn += 1

			if not Security.open(Player, Packet, RELIABLE) then
				return
			end

			stats.BytesIn += buffer.len(Packet)

			local Pair = down[Player] or join(Player)

			if not Pair or blocked[Player] then
				return
			end

			if Pair.Parked then
				Pair.Parked = false
				Pair[RELIABLE].Parked = false
				Pair[UNRELIABLE].Parked = false
				flush(Pair[RELIABLE])
			end

			receive(Packet, if Transport.Seal then SEAL_BYTES else 0, Player)
		end)

		Remotes[UNRELIABLE].OnServerEvent:Connect(function(Player: Player, Packet: any)
			Transport.CanRewrite = false
			stats.PacketsIn += 1

			if not Security.open(Player, Packet, UNRELIABLE) then
				return
			end

			stats.BytesIn += buffer.len(Packet)

			local Pair = down[Player] or join(Player)

			if not Pair or blocked[Player] then
				return
			end

			receive(Packet, if Transport.Seal then SEAL_BYTES else 0, Player)
		end)

		Players.PlayerRemoving:Connect(function(Player: Player)
			down[Player] = nil
			blocked[Player] = nil
			Security.forget(Player)
			pending[Player] = nil

			for CallId, Owner in owners do
				if Owner == Player then
					local Thread = take(CallId)

					if Thread then
						task.defer(Thread)
					end
				end
			end
		end)
	end

	if not heartbeat then
		heartbeat = RunService.Heartbeat:Connect(function()
			flushAll()

			if waiting == 0 then
				return
			end

			local Now = os.clock()

			if Now < nextSweep then
				return
			end

			nextSweep = Now + SWEEP_SECONDS

			for CallId, Deadline in deadlines do
				if Now >= Deadline then
					local Thread = take(CallId)

					if Thread then
						task.defer(Thread)
					end
				end
			end
		end)
	end
end

--// Streams //--

--[=[
	Returns the stream a player writes to on a lane.

	@param Player The target player, or nil on the client.
	@param Lane The reliable or unreliable lane.
	@return The stream, or nil when the player is gone.
]=]
local function getStream(Player: Player?, Lane: number): any
	if isClient then
		return up[Lane]
	end

	if not Player then
		return nil
	end

	local Pair = down[Player] or join(Player)

	if not Pair then
		return nil
	end

	return Pair[Lane]
end

--[=[
	Creates the streams of a player that just connected.

	@param Player The player.
	@return The pair, or nil when the player already left.
]=]
function join(Player: Player): any
	if Player.Parent ~= Players then
		return nil
	end

	local ReliableCap = Transport.ReliableCap
	local Pair = {
		[RELIABLE] = Protocol.createStream(0, ReliableCap, RELIABLE, Player),
		[UNRELIABLE] = Protocol.createStream(0, math.min(UNRELIABLE_CAP, ReliableCap), UNRELIABLE, Player),
		Parked = true,
	}

	down[Player] = Pair

	return Pair
end

--[=[
	Sends one stream packet, or leaves it queued while its player loads.

	@param Stream The stream to flush.
]=]
function flush(Stream: any): ()
	if isClient and not opened then
		return
	end

	Stream.Queued = false

	if Stream.Used == Stream.Head then
		return
	end

	if Stream.Player and Stream.Parked then
		if Stream.Lane == UNRELIABLE then
			Stream.Used = Stream.Head
		elseif Stream.Used > PARKED_BYTES then
			warn(`[Bridge] {Stream.Player.Name} is still loading: {Stream.Used} bytes of reliable frames dropped`)
			Stream.Used = Stream.Head
			Stream.Data = buffer.create(1024)
		end

		return
	end

	local Packet = Protocol.take(Stream)
	stats.PacketsOut += 1
	stats.BytesOut += buffer.len(Packet)

	if isClient then
		if Transport.Seal then
			Security.seal(Packet, Stream.Lane)
		end

		Remotes[Stream.Lane]:FireServer(Packet)
	elseif Stream.Player.Parent == Players then
		Remotes[Stream.Lane]:FireClient(Stream.Player, Packet)
	end
end

--[=[
	Flushes every stream that has frames.

]=]
function flushAll(): ()
	if isClient and not opened then
		return
	end

	for Index = 1, #dirty do
		flush(dirty[Index])
	end

	table.clear(dirty)
end

--// Outbound //--

--[=[
	Encodes arguments with a dynamic schema into the argument scratch buffer.

	@param Schema The dynamic schema.
	@param ... The values to encode.
	@return The byte count, or nil when the values do not fit any reasonable buffer.
]=]
local function encodeDynamic(Schema: any, ...: any): number?
	local Capacity = buffer.len(argScratch)

	for _ = 1, 6 do
		local Success, Written = pcall(Schema.BufferizeTo, Schema, argScratch, 0, ...)

		if Success and type(Written) == "number" then
			return Written
		end

		-- Distinguish "the scratch buffer is too small" from "the zone refuses this value".
		local Measured, Needed = pcall(Schema.GetSize, Schema, ...)

		if not Measured or type(Needed) ~= "number" or Needed <= buffer.len(argScratch) then
			return nil
		end

		Capacity = math.max(Needed * 2, Capacity * 2)
		argScratch = buffer.create(Capacity)
	end

	return nil
end

--[=[
	Writes one frame into a player stream.

	@param Player The target player, or nil on the client.
	@param Endpoint The endpoint.
	@param CallId The call id, when the frame is a call.
	@param ... The values to encode.
	@return True when the frame was queued.
]=]
local function push(Player: Player?, Endpoint: Endpoint, CallId: number?, ...: any): boolean
	local Lane = Endpoint.Lane
	local Dynamic = Endpoint.Dynamic
	local PayloadLength: number?

	if Dynamic then
		PayloadLength = encodeDynamic(Endpoint.Args, ...)
	else
		PayloadLength = Endpoint.Args:GetSize(...)
	end

	if not PayloadLength then
		warn(`[Bridge] {Endpoint.Name}: values could not be encoded`)
		return false
	end

	local IdSize = Transport.IdWidth
	local FrameLength = IdSize + (if CallId then 2 else 0) + PayloadLength
	local Total = Protocol.varIntSize(FrameLength) + FrameLength

	if Lane == UNRELIABLE and Total > UNRELIABLE_FRAME_BYTES then
		Lane = RELIABLE

		if Transport.Debug then
			log(`{Endpoint.Name} moved to the reliable lane ({Total} bytes)`)
		end
	end

	local Stream = getStream(Player, Lane)

	if not Stream then
		return false
	end

	if Stream.Used + Total > Stream.Cap then
		flush(Stream)
	end

	if Stream.Used + Total > Stream.Cap then
		warn(`[Bridge] {Endpoint.Name}: a {FrameLength} byte frame does not fit a {Stream.Cap} byte packet`)
		return false
	end

	local Offset = Protocol.writeFrameHeader(Stream, Endpoint.Id, CallId, PayloadLength, Transport.Compact)

	if Dynamic then
		buffer.copy(Stream.Data, Offset, argScratch, 0, PayloadLength)
	else
		Endpoint.Args:BufferizeTo(Stream.Data, Offset, ...)
	end

	markDirty(Stream)
	stats.FramesOut += 1

	if config.Batching == false or (config.FlushOnCall and CallId) then
		flush(Stream)
	end

	return true
end

--[=[
	Writes one frame into a scratch packet.

	@param Endpoint The endpoint.
	@param CallId The call id, when the frame is a call.
	@param ... The values to encode.
	@return The packet buffer and its length, or nil.
]=]
local function encodePacket(Endpoint: Endpoint, CallId: number?, ...: any): (buffer?, number)
	local Dynamic = Endpoint.Dynamic
	local PayloadLength: number?

	if Dynamic then
		PayloadLength = encodeDynamic(Endpoint.Args, ...)
	else
		PayloadLength = Endpoint.Args:GetSize(...)
	end

	if not PayloadLength then
		return nil, 0
	end

	local IdSize = Transport.IdWidth
	local FrameLength = IdSize + (if CallId then 2 else 0) + PayloadLength
	local Total = Protocol.varIntSize(FrameLength) + FrameLength
	scratch = grow(scratch, Total)

	local Offset = Protocol.writeFrame(scratch, 0, Endpoint.Id, CallId, PayloadLength, Transport.Compact)

	if Dynamic then
		buffer.copy(scratch, Offset, argScratch, 0, PayloadLength)
	else
		Endpoint.Args:BufferizeTo(scratch, Offset, ...)
	end

	return scratch, Total
end

--[=[
	Sends one frame to every player of a list, encoding the payload once.

	@param Endpoint The endpoint.
	@param Targets The players to send to.
	@param CallId The call id, when the frame is a call.
	@param ... The values to encode.
]=]
local function multicast(Endpoint: Endpoint, Targets: { Player }, CallId: number?, ...: any): ()
	local Packet, Length = encodePacket(Endpoint, CallId, ...)

	if not Packet then
		warn(`[Bridge] {Endpoint.Name}: values could not be encoded`)
		return
	end

	local Lane = Endpoint.Lane

	if Lane == UNRELIABLE and Length > UNRELIABLE_FRAME_BYTES then
		Lane = RELIABLE
	end

	for _, Player in Targets do
		if typeof(Player) == "Instance" and Player:IsA("Player") and Player.Parent == Players then
			local Stream = getStream(Player, Lane)

			if Stream then
				if Stream.Used + Length > Stream.Cap then
					flush(Stream)
				end

				if Stream.Used + Length <= Stream.Cap then
					Protocol.append(Stream, Packet, 0, Length)
					markDirty(Stream)
					stats.FramesOut += 1

					if config.Batching == false then
						flush(Stream)
					end
				end
			end
		end
	end
end

--[=[
	Writes an answer frame.

	@param Player The caller, or nil on the client.
	@param Endpoint The endpoint that answered.
	@param CallId The call id.
	@param Success Whether the handler succeeded.
	@param ... The results to encode.
]=]
local function writeAnswer(Player: Player?, Endpoint: Endpoint, CallId: number, Success: boolean, ...: any): ()
	local Stream = getStream(Player, RELIABLE)

	if not Stream then
		return
	end

	local Results = Endpoint.Results
	local Dynamic = Endpoint.ResultsDynamic
	local PayloadLength = 1
	local Ok = Success and Results ~= nil

	if Ok then
		if Dynamic then
			local Written = encodeDynamic(Results, ...)

			if Written then
				PayloadLength = 1 + Written
			else
				Ok = false
			end
		else
			PayloadLength = 1 + Results:GetSize(...)
		end
	end

	local IdSize = Transport.IdWidth
	local FrameLength = IdSize + 2 + PayloadLength
	local Total = Protocol.varIntSize(FrameLength) + FrameLength

	if Stream.Used + Total > Stream.Cap then
		flush(Stream)
	end

	if Stream.Used + Total > Stream.Cap then
		warn(`[Bridge] {Endpoint.Name}: answer does not fit a {Stream.Cap} byte packet`)
		return
	end

	local Offset = Protocol.writeFrameHeader(Stream, ANSWER, CallId, PayloadLength, Transport.Compact)

	buffer.writeu8(Stream.Data, Offset, if Ok then 1 else 0)

	if Ok then
		if Dynamic then
			buffer.copy(Stream.Data, Offset + 1, argScratch, 0, PayloadLength - 1)
		else
			Results:BufferizeTo(Stream.Data, Offset + 1, ...)
		end
	end

	markDirty(Stream)
	stats.FramesOut += 1

	if config.Batching == false or config.FlushOnCall then
		flush(Stream)
	end
end

--[=[
	Registers a call whose answer is awaited.

	@param Player The targeted player, or nil on the client.
	@param Endpoint The endpoint.
	@param ... The arguments.
	@yields
	@return The handler results, or nil on failure or timeout.
]=]
local function ask(Player: Player?, Endpoint: Endpoint, ...: any): ...any
	if not Endpoint.Returns then
		-- A call to a one-way endpoint would write a call id the peer never reads.
		push(Player, Endpoint, nil, ...)
		return nil
	end

	local Key = Player or false
	local Limit = config.MaxPendingCalls or 0

	if Limit > 0 and (pending[Key] or 0) >= Limit then
		return nil
	end

	if not coroutine.isyieldable() then
		-- The main thread cannot wait: send the call as one-way rather than erroring.
		local Call = if Endpoint.Returns then 0 else nil

		push(Player, Endpoint, Call, ...)
		return nil
	end

	local CallId = lastCall

	repeat
		CallId = CallId % 65535 + 1
	until not threads[CallId]

	lastCall = CallId

	if not push(Player, Endpoint, CallId, ...) then
		return nil
	end

	threads[CallId] = coroutine.running()
	asked[CallId] = Endpoint
	owners[CallId] = Player
	deadlines[CallId] = os.clock() + (config.Timeout or TIMEOUT_DEFAULT)
	waiting += 1
	pending[Key] = (pending[Key] or 0) + 1

	return coroutine.yield()
end

--[=[
	Forgets a pending call and returns its thread.

	@param CallId The call id.
	@return The waiting thread, or nil.
]=]
function take(CallId: number): thread?
	local Thread = threads[CallId]
	local Owner = owners[CallId]

	threads[CallId] = nil
	asked[CallId] = nil
	owners[CallId] = nil
	deadlines[CallId] = nil
	waiting = math.max(0, waiting - 1)

	local Key = Owner or false
	pending[Key] = math.max(0, (pending[Key] or 0) - 1)

	return Thread
end

--// Inbound //--

--[=[
	Sends the handshake frame.

	@param Opcode One for hello, two for a manifest mismatch.
	@param Hash The manifest hash.
]=]
local function sendControl(Opcode: number, Hash: number): ()
	if not isClient or not Remotes[RELIABLE] then
		return
	end

	local Head = if Transport.Seal then SEAL_BYTES else 0
	local Stream = Protocol.createStream(Head, Head + 64, RELIABLE, nil)
	local PayloadLength = 5
	local Offset = Protocol.writeFrameHeader(Stream, Transport.ControlId, nil, PayloadLength, Transport.Compact)

	buffer.writeu8(Stream.Data, Offset, Opcode)
	buffer.writeu32(Stream.Data, Offset + 1, Hash)

	local Packet = Protocol.take(Stream)

	if Transport.Seal then
		Security.seal(Packet, RELIABLE)
	end

	Remotes[RELIABLE]:FireServer(Packet)
	stats.PacketsOut += 1
	stats.BytesOut += buffer.len(Packet)
	stats.FramesOut += 1
end

--[=[
	Handles a handshake frame.

	@param Packet The packet.
	@param Start The first byte of the id.
	@param FrameLength The frame byte count.
	@param Player The sender, or nil on the client.
]=]
local function control(Packet: buffer, Start: number, FrameLength: number, Player: Player?): ()
	local IdSize = Transport.IdWidth

	if FrameLength < IdSize + 5 then
		if Player then
			Security.strike(Player, "Control")
		end

		return
	end

	local Opcode = buffer.readu8(Packet, Start + IdSize)
	local Hash = buffer.readu32(Packet, Start + IdSize + 1)

	if isClient then
		if Opcode == 2 then
			error(`[Bridge] manifest mismatch: client {Transport.ManifestHash}, server {Hash}`, 0)
		end

		return
	end

	if not Player then
		return
	end

	if Opcode == 1 then
		if Hash ~= Transport.ManifestHash then
			blocked[Player] = true
			warn(`[Bridge] {Player.Name} built a different bridge: client {Hash}, server {Transport.ManifestHash}`)

			local Pair = down[Player] or join(Player)

			if Pair then
				local Stream = Pair[RELIABLE]
				local PayloadLength = 5
				local Length = Transport.IdWidth + PayloadLength
				local Total = Protocol.varIntSize(Length) + Length

				if Stream.Used + Total <= Stream.Cap then
					local Offset = Protocol.writeFrameHeader(Stream, Transport.ControlId, nil, PayloadLength, Transport.Compact)
					buffer.writeu8(Stream.Data, Offset, 2)
					buffer.writeu32(Stream.Data, Offset + 1, Transport.ManifestHash)
					markDirty(Stream)
				end
			end
		else
			blocked[Player] = nil
		end
	end
end

--[=[
	Holds a frame that arrived before its handler was bound.

	@param Id The endpoint id.
	@param Packet The packet.
	@param Start The first byte of the id.
	@param FrameLength The frame byte count.
]=]
local function hold(Id: number, Packet: buffer, Start: number, FrameLength: number): ()
	local Frames = held[Id]

	if not Frames then
		Frames = {}
		held[Id] = Frames
	end

	if #Frames >= HELD_FRAMES then
		return
	end

	local Frame = buffer.create(FrameLength)
	buffer.copy(Frame, 0, Packet, Start, FrameLength)
	table.insert(Frames, Frame)
end

--[=[
	Runs one decoded frame.

	@param Endpoint The endpoint.
	@param Header The context handed to the handler.
	@param Player The sender, or nil on the client.
	@param Packet The packet.
	@param Start The first byte of the id.
	@param FrameLength The frame byte count.
]=]
local function execute(Endpoint: Endpoint, Header: any, Player: Player?, Packet: buffer, Start: number, FrameLength: number): ()
	local IdSize = Transport.IdWidth
	local CallId: number? = nil
	local PayloadOffset = Start + IdSize

	if Endpoint.Returns then
		if FrameLength < IdSize + 2 then
			if Player then
				Security.strike(Player, "Frame", Endpoint.Name)
			end

			return
		end

		CallId = buffer.readu16(Packet, PayloadOffset)

		if CallId == 0 then
			-- Zero is the one-way sentinel: the caller does not want an answer.
			CallId = nil
		end

		PayloadOffset += 2
	end

	local PayloadLength = Start + FrameLength - PayloadOffset
	local Decoded = table.pack(pcall(Endpoint.Args.DebufferizeFrom, Endpoint.Args, Packet, PayloadOffset, PayloadLength))

	if not Decoded[1] then
		if Player then
			Security.strike(Player, "Value", Endpoint.Name)
		end

		if CallId then
			writeAnswer(Player, Endpoint, CallId, false)
		end

		return
	end

	local Count = Decoded.n - 1

	if Endpoint.Arity < math.huge and Count > Endpoint.Arity then
		if Player then
			Security.strike(Player, "Arity", Endpoint.Name)
		end

		if CallId then
			writeAnswer(Player, Endpoint, CallId, false)
		end

		return
	end

	if Endpoint.DeepValidation and not Security.sane(Player, table.unpack(Decoded, 2, Decoded.n)) then
		if Player then
			Security.strike(Player, "Value", Endpoint.Name)
		end

		if CallId then
			writeAnswer(Player, Endpoint, CallId, false)
		end

		return
	end

	local Counted = false

	if Player and Endpoint.MaxInFlight > 0 then
		local Allowed
		Allowed, Counted = Security.enter(Player, Endpoint.Id, Endpoint.MaxInFlight)

		if not Allowed then
			if CallId then
				writeAnswer(Player, Endpoint, CallId, false)
			end

			return
		end
	end

	local Handler = Endpoint.Handler
	local Started = os.clock()

	if Transport.Debug then
		log(`<- {Endpoint.Name}` .. (if Player then ` by {Player.Name}` else ""))
	end

	if CallId then
		local Results = table.pack(pcall(Handler, Header, table.unpack(Decoded, 2, Decoded.n)))
		local Duration = (os.clock() - Started) * 1000

		if Counted then
			Security.leave(Player, Endpoint.Id)
		end

		if Results[1] then
			writeAnswer(Player, Endpoint, CallId, true, table.unpack(Results, 2, Results.n))
		else
			warn(`[Bridge] {Endpoint.Name} failed: {Results[2]}`)
			writeAnswer(Player, Endpoint, CallId, false)
		end

		if Transport.OnHandled then
			Transport.OnHandled(Endpoint, Player, Results[1] == true, Duration)
		end

		stats.Calls += 1
	else
		local Success, Message = pcall(Handler, Header, table.unpack(Decoded, 2, Decoded.n))
		local Duration = (os.clock() - Started) * 1000

		if Counted then
			Security.leave(Player, Endpoint.Id)
		end

		if not Success then
			warn(`[Bridge] {Endpoint.Name} failed: {Message}`)
		end

		if Transport.OnHandled then
			Transport.OnHandled(Endpoint, Player, Success, Duration)
		end
	end

	stats.FramesIn += 1
end

--[=[
	Resolves the answer frame of a call.

	@param Packet The packet.
	@param Start The first byte of the id.
	@param FrameLength The frame byte count.
	@param Player The sender, or nil on the client.
]=]
local function resolve(Packet: buffer, Start: number, FrameLength: number, Player: Player?): ()
	local IdSize = Transport.IdWidth

	if FrameLength < IdSize + 3 then
		if Player then
			Security.strike(Player, "Answer")
		end

		return
	end

	local CallId = buffer.readu16(Packet, Start + IdSize)
	local Status = buffer.readu8(Packet, Start + IdSize + 2)
	local Endpoint = asked[CallId]
	local Owner = owners[CallId]

	if not Endpoint or not threads[CallId] then
		return
	end

	if Player and Owner ~= Player then
		return
	end

	local Thread = take(CallId)

	if not Thread then
		return
	end

	local PayloadOffset = Start + IdSize + 3
	local PayloadLength = Start + FrameLength - PayloadOffset

	if Status ~= 1 then
		task.spawn(Thread)
		return
	end

	local Results = Endpoint.Results

	if not Results then
		task.spawn(Thread)
		return
	end

	local Decoded = table.pack(pcall(Results.DebufferizeFrom, Results, Packet, PayloadOffset, PayloadLength))

	if not Decoded[1] or (Player and Endpoint.DeepValidation and not Security.sane(Player, table.unpack(Decoded, 2, Decoded.n))) then
		if Player then
			Security.strike(Player, "Value", "answer")
		end

		task.spawn(Thread)
		return
	end

	task.spawn(Thread, table.unpack(Decoded, 2, Decoded.n))
end

--[=[
	Walks the frames of a packet.

	@param Packet The packet.
	@param Offset The first frame byte.
	@param Player The sender, or nil on the client.
]=]
function receive(Packet: buffer, Offset: number, Player: Player?): ()
	local Size = buffer.len(Packet)
	local IdSize = Transport.IdWidth
	local Header: any = nil

	while Offset < Size do
		local FrameLength, Start = Protocol.readVarInt(Packet, Offset, Size)

		if not FrameLength or FrameLength < IdSize or Start + FrameLength > Size then
			if Player then
				Security.strike(Player, "Frame")
			else
				stats.Dropped += 1
			end

			return
		end

		Offset = Start + FrameLength

		local Id = Protocol.readId(Packet, Start, Transport.Compact)

		if Id == ANSWER then
			resolve(Packet, Start, FrameLength, Player)
		elseif Id == Transport.ControlId then
			control(Packet, Start, FrameLength, Player)
		else
			local Endpoint = endpointsById[Id]

			if not Endpoint then
				if Player then
					Security.strike(Player, "Endpoint", tostring(Id))
				else
					hold(Id, Packet, Start, FrameLength)
				end
			elseif Player and Endpoint.Rate > 0 and not Security.allow(Player, Id, Endpoint.Rate) then
				stats.Dropped += 1
			elseif Endpoint.Handler then
				if Endpoint.WantsHeader and not Header then
					Header = makeHeader(Player, Size)
				end

				execute(Endpoint, Header, Player, Packet, Start, FrameLength)
			elseif isClient then
				hold(Id, Packet, Start, FrameLength)
			elseif Player then
				Security.strike(Player, "Unhandled", Endpoint.Name)
			else
				stats.Dropped += 1
			end
		end
	end
end

--// Public //--

--[=[
	Points the transport at the live service configuration.

	@param Service The BridgeService table.
]=]
function Transport.configure(Service: Config): ()
	config = Service
	Transport.Debug = Service.Debug == true

	if Transport.CanRewrite then
		Transport.Compact = Service.CompactIds ~= false
		Transport.Seal = Service.Seal == true
		Transport.ReliableCap = math.max(Service.MaxReliableBytes or RELIABLE_CAP, 256)
		Transport.IdWidth = Protocol.idWidth(Transport.Compact)
		Transport.ControlId = Protocol.controlId(Transport.Compact)
	end

	Security.configure(Service, Transport.Seal, Transport.ReliableCap)

	if Remotes[RELIABLE] and Transport.CanRewrite then
		applySeal()
	end

	if isClient and not opened then
		createUpStreams()
	end
end

--[=[
	Creates the remotes and starts the frame loop.

]=]
function Transport.start(): ()
	start()
end

--[=[
	Tells the server that every handler is wired.

]=]
function Transport.open(): ()
	if not isClient or opened then
		return
	end

	opened = true
	sendControl(1, Transport.ManifestHash)
	Transport.CanRewrite = false
	flushAll()
end

--[=[
	Returns whether the client may send.

	@return True once open ran.
]=]
function Transport.isOpen(): boolean
	return opened
end

--[=[
	Sets the manifest hash exchanged by the handshake.

	@param Hash The hash.
]=]
function Transport.setManifest(Hash: number): ()
	Transport.ManifestHash = Hash
end

--[=[
	Registers an endpoint.

	@param Id The wire id.
	@param Name The canonical name.
	@param Reliable Whether the endpoint uses the reliable lane.
	@param Returns Whether the endpoint answers.
	@param Args The argument schema.
	@param Results The result schema, when the endpoint answers.
	@param Arity The maximum fixed argument count.
	@return The endpoint.
]=]
function Transport.register(
	Id: number,
	Name: string,
	Reliable: boolean,
	Returns: boolean,
	Args: any,
	Results: any?,
	Arity: number
): Endpoint
	local Existing = endpointsById[Id]

	if Existing then
		error(`[Bridge] '{Name}' and '{Existing.Name}' share the id {Id}: rename one`, 0)
	end

	local Schema = Args or Transport.DYNAMIC
	local Endpoint: Endpoint = {
		Id = Id,
		Name = Name,
		Lane = if Reliable then RELIABLE else UNRELIABLE,
		Returns = Returns,
		Args = Schema,
		Results = Results,
		Dynamic = Schema == Transport.DYNAMIC,
		ResultsDynamic = Results == Transport.DYNAMIC,
		Arity = Arity,
		Handler = nil,
		WantsHeader = false,
		Rate = config.MaxCallsPerSecond or 0,
		MaxInFlight = config.MaxInFlight or 0,
		DeepValidation = config.DeepValidation == true,
	}

	endpointsById[Id] = Endpoint
	endpointsByName[Name] = Endpoint

	return Endpoint
end

--[=[
	Looks an endpoint up by name.

	@param Name The canonical name.
	@return The endpoint, or nil.
]=]
function Transport.getEndpoint(Name: string): Endpoint?
	return endpointsByName[Name]
end

--[=[
	Wires a handler and replays any frame held for it.

	@param Endpoint The endpoint.
	@param Handler The handler.
]=]
function Transport.listen(Endpoint: Endpoint, Handler: (Header: any, ...any) -> ...any, WantsHeader: boolean?): ()
	Endpoint.Handler = Handler
	Endpoint.WantsHeader = WantsHeader == true

	local Frames = held[Endpoint.Id]

	if not Frames then
		return
	end

	held[Endpoint.Id] = nil

	for _, Frame in Frames do
		execute(Endpoint, if Endpoint.WantsHeader then makeHeader(nil, buffer.len(Frame)) else nil, nil, Frame, 0, buffer.len(Frame))
	end
end

--[=[
	Applies a per-endpoint policy.

	@param Endpoint The endpoint.
	@param Policy The policy table.
]=]
function Transport.applyPolicy(Endpoint: Endpoint, Policy: any): ()
	if Policy.MaxCallsPerSecond ~= nil then
		Endpoint.Rate = Policy.MaxCallsPerSecond
	end

	if Policy.MaxInFlight ~= nil then
		Endpoint.MaxInFlight = Policy.MaxInFlight
	end

	if Policy.DeepValidation ~= nil then
		Endpoint.DeepValidation = Policy.DeepValidation == true
	end

	if Policy.Args ~= nil then
		Endpoint.Args = Policy.Args
		Endpoint.Dynamic = Policy.Args == Transport.DYNAMIC
	end

	if Policy.Results ~= nil then
		Endpoint.Results = Policy.Results
		Endpoint.ResultsDynamic = Policy.Results == Transport.DYNAMIC
	end

	if Transport.CanRewrite then
		if Policy.Reliable ~= nil then
			Endpoint.Lane = if Policy.Reliable then RELIABLE else UNRELIABLE
		end

		if Policy.Returns ~= nil then
			Endpoint.Returns = Policy.Returns == true
		end
	end
end

--[=[
	Sends a one-way frame. On the server the first value is the target.

	@param Endpoint The endpoint.
	@param ... The target and values, or just the values on the client.
]=]
function Transport.send(Endpoint: Endpoint, ...: any): ()
	local Call = if Endpoint.Returns then 0 else nil

	if isClient then
		push(nil, Endpoint, Call, ...)
		return
	end

	local Target = select(1, ...)

	if typeof(Target) == "Instance" then
		if Target:IsA("Player") then
			push(Target, Endpoint, Call, select(2, ...))
		else
			warn(`[Bridge] {Endpoint.Name}: the target must be a Player or a list of Players`)
		end
	elseif type(Target) == "table" then
		local Targets = {}

		for _, Player in Target do
			if typeof(Player) == "Instance" and Player:IsA("Player") then
				table.insert(Targets, Player)
			end
		end

		multicast(Endpoint, Targets, Call, select(2, ...))
	else
		warn(`[Bridge] {Endpoint.Name}: the target must be a Player or a list of Players`)
	end
end

--[=[
	Calls an endpoint. On the server the first value is the target.

	@param Endpoint The endpoint.
	@param ... The target and values, or just the values on the client.
	@yields
	@return The handler results, or a player map on a multicast call.
]=]
function Transport.call(Endpoint: Endpoint, ...: any): ...any
	if isClient then
		return ask(nil, Endpoint, ...)
	end

	local Target = select(1, ...)
	local Values = table.pack(select(2, ...))

	if typeof(Target) == "Instance" then
		if Target:IsA("Player") then
			return ask(Target, Endpoint, table.unpack(Values, 1, Values.n))
		end

		warn(`[Bridge] {Endpoint.Name}: the target must be a Player or a list of Players`)
		return nil
	elseif type(Target) ~= "table" then
		warn(`[Bridge] {Endpoint.Name}: the target must be a Player or a list of Players`)
		return nil
	end

	local Answers = {}
	local Count = 0
	local Parent = coroutine.running()
	local Waiting = coroutine.isyieldable()

	for _, Player in Target do
		if typeof(Player) == "Instance" and Player:IsA("Player") and Player.Parent == Players then
			Count += 1

			if not Waiting then
				push(Player, Endpoint, if Endpoint.Returns then 0 else nil, table.unpack(Values, 1, Values.n))
				continue
			end

			task.spawn(function(...)
				Answers[Player] = ask(Player, Endpoint, ...)
				Count -= 1

				if Count == 0 and coroutine.status(Parent) == "suspended" then
					task.spawn(Parent)
				end
			end, table.unpack(Values, 1, Values.n))
		end
	end

	if not Waiting then
		warn(`[Bridge] {Endpoint.Name}: a call from the main thread cannot wait; sent one-way`)
		return nil
	end

	if Count > 0 then
		coroutine.yield()
	end

	return Answers
end

--[=[
	Flushes everything queued.

]=]
function Transport.flush(): ()
	flushAll()
end

--[=[
	Clears registered endpoints before a recompile.

]=]
function Transport.reset(): ()
	table.clear(endpointsById)
	table.clear(endpointsByName)
	table.clear(held)
end

--[=[
	Returns the transport counters.

	@return A copy of the counters plus the pending count.
]=]
function Transport.getStats(): { [string]: number }
	return {
		BytesIn = stats.BytesIn,
		BytesOut = stats.BytesOut,
		PacketsIn = stats.PacketsIn,
		PacketsOut = stats.PacketsOut,
		FramesIn = stats.FramesIn,
		FramesOut = stats.FramesOut,
		Calls = stats.Calls,
		Dropped = stats.Dropped,
		Pending = waiting,
	}
end

--[=[
	Returns the manifest hash of this build.

	@return The hash.
]=]
function Transport.getManifestHash(): number
	return Transport.ManifestHash
end

return __(Transport)
