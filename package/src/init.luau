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

local __=_G() local BridgeService = {}

BridgeService.__index = BridgeService
BridgeService.__type = "BridgeService"

--// Services //--

local SignalService = game:GetService("SignalService")
local BufferizeService = game:GetService("BufferizeService")

--// Modules //--

local Protocol = require(script.BridgeProtocol)
local Security = require(script.BridgeSecurity)
local Transport = require(script.BridgeTransport)
local Channel = require(script.BridgeChannel)

--// Types //--

export type BridgeContext = {
	Player: Player?,
	ReceivedAt: number,
	PacketSize: number,
	SendAt: number?,
}

export type BridgeRecord = {
	Id: number,
	Name: string,
	Method: string,
	Access: string,
	Modules: { string },
	Services: { string },
	Arguments: { any },
	Exports: { [string]: any },
	Args: any,
	Results: any?,
	Arity: number,
	HasHeader: boolean,
	HasReturns: boolean,
	Reliable: boolean,
	FireAndForget: boolean,
	Signature: string,
	ResultSignature: string,
	Owner: any?,
	Endpoint: any,
}

export type EndpointPolicy = {
	Reliable: boolean?,
	Returns: boolean?,
	MaxCallsPerSecond: number?,
	MaxInFlight: number?,
	DeepValidation: boolean?,
	FireAndForget: boolean?,
	Args: any?,
	Results: any?,
}

export type BridgeConfig = {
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
	TimestampFormat: any?,
}

--// Constants //--

local MAX_COMPACT_ID = 254
local POLICY_NUMBERS = {
	MaxCallsPerSecond = true,
	MaxInFlight = true,
}
local POLICY_BOOLEANS = {
	Reliable = true,
	Returns = true,
	DeepValidation = true,
	FireAndForget = true,
}
local POLICY_SCHEMAS = {
	Args = true,
	Results = true,
}
local CONFIG_FIELDS = {
	Debug = true,
	Timeout = true,
	Batching = true,
	FlushOnCall = true,
	CompactIds = true,
	MaxReliableBytes = true,
	Seal = true,
	MaxBytesPerSecond = true,
	MaxCallsPerSecond = true,
	MaxInFlight = true,
	MaxPendingCalls = true,
	MaxDepth = true,
	MaxNodes = true,
	DeepValidation = true,
	MaxStrikes = true,
	OnViolation = true,
	TimestampFormat = true,
}

local FIELD_KINDS = {
	Debug = "boolean",
	Timeout = "number",
	Batching = "boolean",
	FlushOnCall = "boolean",
	CompactIds = "boolean",
	MaxReliableBytes = "number",
	Seal = "boolean",
	MaxBytesPerSecond = "number",
	MaxCallsPerSecond = "number",
	MaxInFlight = "number",
	MaxPendingCalls = "number",
	MaxDepth = "number",
	MaxNodes = "number",
	DeepValidation = "boolean",
	MaxStrikes = "number",
}

local FIELD_MINIMUMS = {
	Timeout = 0.001,
	MaxReliableBytes = 256,
	MaxBytesPerSecond = 0,
	MaxCallsPerSecond = 0,
	MaxInFlight = 0,
	MaxPendingCalls = 0,
	MaxDepth = 0,
	MaxNodes = 0,
	MaxStrikes = 0,
}

--// Public State //--

BridgeService.Debug = false
BridgeService.Timeout = 10

BridgeService.Batching = true
BridgeService.FlushOnCall = false
BridgeService.CompactIds = true
BridgeService.MaxReliableBytes = 16384

BridgeService.Seal = true
BridgeService.MaxBytesPerSecond = 0
BridgeService.MaxCallsPerSecond = 0
BridgeService.MaxInFlight = 0
BridgeService.MaxPendingCalls = 64
BridgeService.MaxDepth = 0
BridgeService.MaxNodes = 0
BridgeService.DeepValidation = false
BridgeService.MaxStrikes = 0
BridgeService.OnViolation = nil
BridgeService.TimestampFormat = nil

BridgeService.Stubs = {}
BridgeService.RecordsById = {}
BridgeService.RecordsByName = {}
BridgeService.Invoked = SignalService.new()
BridgeService.Dispatched = SignalService.new()
BridgeService.Violated = SignalService.new()

--// Private State //--

local Exposed = setmetatable({}, { __mode = "k" })
local StubbedModules: { [string]: boolean } = {}
local StubbedServices: { [string]: boolean } = {}
local EndpointPolicies: { [string]: any } = {}
local Channels: { [string]: any } = {}
local channelOrder: { string } = {}
local manifestParts: { string } = {}
local CallerOwner: { [any]: BridgeRecord } = setmetatable({}, { __mode = "k" })
local Settings = script:FindFirstChild("Configuration")
local nextEndpointId = 1
local configDirty = false

--// Private //--

--[=[
	Fires the public violation signal when the game did not replace the callback.

	@param Player The offending player.
	@param Reason The short reason.
	@param Detail Optional context.
]=]
local function defaultViolation(Player: Player, Reason: string, Detail: string?): ()
	BridgeService.Violated:Fire(Player, Reason, Detail)
end

--[=[
	Normalises the legacy Batching table into the single boolean the transport uses.

	@param Value A boolean or the former {RemoteEvent, UnreliableRemoteEvent} table.
	@return True when batching is enabled.
]=]
local function normalizeBatching(Value: any): boolean
	if type(Value) == "table" then
		return (Value.RemoteEvent ~= false) or (Value.UnreliableRemoteEvent ~= false)
	end

	return Value ~= false
end

--[=[
	Checks one setting before it reaches a hot path.

	@param Name The setting name.
	@param Value The candidate value.
	@return True when the value has the expected type.
]=]
local function accepts(Name: string, Value: any): boolean
	if Name == "OnViolation" then
		return Value == nil or type(Value) == "function"
	elseif Name == "TimestampFormat" then
		return true
	end

	local Kind = FIELD_KINDS[Name]

	if Kind == "number" then
		return type(Value) == "number" and Value == Value
	elseif Kind == "boolean" then
		return type(Value) == "boolean"
	end

	return true
end

--[=[
	Reads one attribute of the Configuration child.

	@param Name The attribute name.
	@return The attribute value, or nil when it is absent.
]=]
local function attributeOf(Name: string): any?
	if not Settings then
		return nil
	end

	-- Prefer the real instance on the server so Refresh sees later edits; the Node
	-- snapshot answers on the client, where the instance has been detached.
	local Real = if type(Settings) == "table" then rawget(Settings, "Instance") else Settings

	if Real then
		local Ok, Value = pcall(Real.GetAttribute, Real, Name)

		if Ok and Value ~= nil then
			return Value
		end
	end

	return Settings:GetAttribute(Name)
end

--[=[
	Applies the Configuration attributes over the code defaults.

	Every public setting except OnViolation and TimestampFormat is an attribute.
	A missing or invalid attribute keeps the default.

]=]
local function applyAttributes(): ()
	if not Settings then
		return
	end

	for Name, Kind in FIELD_KINDS do
		local Value = attributeOf(Name)

		if Value ~= nil then
			local Minimum = FIELD_MINIMUMS[Name]

			if type(Value) == Kind and (not Minimum or Value >= Minimum) then
				BridgeService[Name] = Value
			else
				warn(`[Bridge] attribute '{Name}' is invalid; keeping the default`)
			end
		end
	end
end

applyAttributes()

--[=[
	Compiles one AST type into a BufferizeService schema, or nil when unsupported.

	@param Ast The type node.
	@param EndpointName The endpoint name used in the warning.
	@return The schema, or nil.
]=]
local function schemaFromAst(Ast: any, EndpointName: string): any?
	local Success, Schema = pcall(BufferizeService.GetSchemaFromAST, BufferizeService, Ast)

	if not Success then
		warn(`[Bridge] {EndpointName}: the argument type could not be compiled; falling back to dynamic encoding`)
		return nil
	end

	return Schema
end

--[=[
	Reads the reliability flag of a collected entry.

	@param Item The collected item.
	@return True when the endpoint uses the reliable lane.
]=]
local function entryReliability(Item: any): boolean
	if Item.args and Item.args[1] ~= nil then
		return Item.args[1] ~= false
	end

	local Raw = Item.raw or Item

	if type(Raw) == "table" and Raw[6] ~= nil then
		return Raw[6] ~= false
	end

	return true
end

--[=[
	Describes an AST type compactly, for the manifest handshake.

	@param Ast The type node.
	@param Depth The current nesting depth.
	@return A stable textual tag.
]=]
local function typeTag(Ast: any, Depth: number): string
	if type(Ast) ~= "table" then
		return "?"
	end

	local Kind = Ast.kind or Ast.name or "?"
	local Name = Ast.name

	if Kind == "literal" then
		return `literal:{tostring(Ast.value)}`
	elseif (Kind == "basic" or Kind == "reference") and Name then
		return `{Kind}:{Name}`
	elseif Depth >= 5 then
		return Kind
	elseif Kind == "optional" then
		return `optional({typeTag(Ast.inner, Depth + 1)})`
	elseif Kind == "array" then
		return `array({typeTag(Ast.element, Depth + 1)})`
	elseif Kind == "union" then
		local Parts: { string } = {}

		for _, Item in Ast.types or {} do
			Parts[#Parts + 1] = typeTag(Item, Depth + 1)
		end

		table.sort(Parts)

		return `union({table.concat(Parts, ",")})`
	elseif Kind == "table" then
		local Parts: { string } = {}
		local Fields = Ast.fields

		if Fields then
			if Fields[1] then
				for _, Field in Fields do
					Parts[#Parts + 1] = `{Field.name or "?"}:{typeTag(Field.type, Depth + 1)}`
				end
			else
				for FieldName, Field in Fields do
					local FieldType = if type(Field) == "table" then Field.type or Field else Field
					Parts[#Parts + 1] = `{FieldName}:{typeTag(FieldType, Depth + 1)}`
				end
			end
		end

		local Indexer = Ast.indexer

		if Indexer then
			Parts[#Parts + 1] = `[]:{typeTag(Indexer.key, Depth + 1)}->{typeTag(Indexer.value, Depth + 1)}`
		end

		table.sort(Parts)

		return `table({table.concat(Parts, ",")})`
	end

	return Kind
end

--[=[
	Builds the argument signature compared by the manifest handshake.

	@param Arguments The parameter list.
	@param StartIndex The first serialized parameter.
	@param HasHeader Whether the first parameter is the bridge context.
	@return A stable textual signature.
]=]
local function argSignature(Arguments: { any }, StartIndex: number, HasHeader: boolean): string
	local Parts: { string } = if HasHeader then { "header" } else {}

	for Index = StartIndex, #Arguments do
		local Argument = Arguments[Index]
		Parts[#Parts + 1] = `{Argument.name or "?"}:{typeTag(Argument.type, 0)}`
	end

	return table.concat(Parts, ",")
end

--[=[
	Builds the return signature compared by the manifest handshake.

	@param Returns The exported return AST, or nil.
	@return A stable textual signature.
]=]
local function returnSignature(Returns: any): string
	if type(Returns) ~= "table" then
		return "void"
	end

	local Types = if Returns.kind == "tuple" then Returns.types or {} else { Returns }
	local Parts: { string } = {}

	for Index = 1, #Types do
		Parts[Index] = typeTag(Types[Index], 0)
	end

	return if Returns.kind == "tuple" then `tuple({table.concat(Parts, ",")})` else table.concat(Parts, ",")
end

--[=[
	Builds a record from one collected `@expose` entry.

	@param Item The collected item.
	@return The record, or nil when it has no method name.
]=]
local function compileRecord(Item: any): BridgeRecord?
	local Modules = Item.modules or Item[1] or {}
	local Services = Item.services or Item[2] or {}
	local Method = Item.method or Item[3] or ""
	local Access = Item.access or Item[4] or "."
	local Exports = Item.exports or Item[5] or {}

	if Method == "" then
		return nil
	end

	local Primary = Services[1] or Modules[1]
	local Name = if Primary then `{Primary}.{Method}` else Method
	local Arguments = Exports.arguments or {}
	local StartIndex = 1

	if Access == ":" and Arguments[1] and Arguments[1].name == "self" then
		StartIndex = 2
	end

	local HasHeader = false

	if Arguments[StartIndex] and string.lower(Arguments[StartIndex].name or "") == "header" then
		HasHeader = true
		StartIndex += 1
	end

	local Schemas = {}
	local Arity = 0
	local IsDynamic = false
	local HasVarargs = false

	for Index = StartIndex, #Arguments do
		local Argument = Arguments[Index]

		if Argument.name == "..." then
			HasVarargs = true
			continue
		end

		local Schema = schemaFromAst(Argument.type, Name)

		if Schema then
			Schemas[#Schemas + 1] = Schema
			Arity += 1
		else
			IsDynamic = true
		end
	end

	local Args = if IsDynamic or HasVarargs then Transport.DYNAMIC else BufferizeService.new(table.unpack(Schemas))

	local Returns = Exports.returns
	local HasReturns = Returns ~= nil and Returns.name ~= "void"
	local Results = nil

	if HasReturns then
		local ReturnSchemas = {}
		local ReturnTypes = if Returns.kind == "tuple" then Returns.types or {} else { Returns }
		local ReturnsDynamic = false

		for Index = 1, #ReturnTypes do
			local Schema = schemaFromAst(ReturnTypes[Index], Name)

			if Schema then
				ReturnSchemas[#ReturnSchemas + 1] = Schema
			else
				ReturnsDynamic = true
			end
		end

		Results = if ReturnsDynamic then Transport.DYNAMIC else BufferizeService.new(table.unpack(ReturnSchemas))
	end

	return {
		Id = 0,
		Name = Name,
		Method = Method,
		Access = Access,
		Modules = Modules,
		Services = Services,
		Arguments = Arguments,
		Exports = Exports,
		Args = Args,
		Results = Results,
		Arity = if IsDynamic or HasVarargs then math.huge else Arity,
		HasHeader = HasHeader,
		HasReturns = HasReturns,
		Reliable = entryReliability(Item),
		FireAndForget = false,
		Signature = argSignature(Arguments, StartIndex, HasHeader),
		ResultSignature = if HasReturns then returnSignature(Returns) else "void",
		Owner = nil,
		Endpoint = nil,
	}
end

--[=[
	Finds the table that really owns a method on this side.

	@param Record The record.
	@return The owner table, or nil.
]=]
local function findLocalOwner(Record: BridgeRecord): any?
	for _, Name in Record.Services do
		if game:HasService(Name) and not StubbedServices[Name] then
			local Service = game:GetService(Name)
			local Method = if type(Service) == "table" then Service[Record.Method] else nil

			if type(Method) == "function" and not CallerOwner[Method] then
				return Service
			end
		end
	end

	for _, Name in Record.Modules do
		if game:HasModule(Name, true) and not StubbedModules[Name] then
			local Module = game:GetModule(Name)
			local Method = if type(Module) == "table" then Module[Record.Method] else nil

			if type(Method) == "function" and not CallerOwner[Method] then
				return Module
			end
		end
	end

	return nil
end

--[=[
	Returns an existing stub, or the real target that replaced it.

	@param Name The service or module name.
	@param IsService Whether the name belongs to a service.
	@return The target and whether it is still a stub.
]=]
local function ensureStub(Name: string, IsService: boolean): (any?, boolean)
	local Key = (if IsService then "S:" else "M:") .. Name
	local Stub = BridgeService.Stubs[Key]

	if Stub then
		local Current = if IsService then game:GetService(Name) else game:GetModule(Name)

		if Current and Current ~= Stub then
			BridgeService.Stubs[Key] = nil

			if IsService then
				StubbedServices[Name] = nil
			else
				StubbedModules[Name] = nil
			end

			return Current, false
		end

		return Stub, true
	end

	if IsService then
		if game:HasService(Name) then
			local Service = game:GetService(Name)

			if type(Service) == "table" then
				return Service, false
			end

			return nil, false
		end
	elseif game:HasModule(Name, true) then
		return game:GetModule(Name), false
	end

	local Created = setmetatable({}, {
		__tostring = function()
			return `[BridgeStub:{Name}]`
		end,
	})

	BridgeService.Stubs[Key] = Created

	if IsService then
		StubbedServices[Name] = true
		game:RegisterService(Name, Created)
	else
		StubbedModules[Name] = true
		game:RegisterModule(Name, Created)
	end

	return Created, true
end

--[=[
	Adapts the real method to the `(header, ...)` shape the transport calls.

	@param Record The record.
	@param Owner The table owning the method.
	@return The handler, or nil when the method is missing.
]=]
local function createHandler(Record: BridgeRecord, Owner: any): ((Header: any, ...any) -> ...any)?
	local Method = (Exposed[Owner] and Exposed[Owner][Record.Method]) or Owner[Record.Method]

	if type(Method) ~= "function" then
		return nil
	end

	if Record.Access == ":" then
		if Record.HasHeader then
			return function(Header: any, ...: any): ...any
				return Method(Owner, Header, ...)
			end
		end

		return function(_: any, ...: any): ...any
			return Method(Owner, ...)
		end
	end

	if Record.HasHeader then
		return Method
	end

	return function(_: any, ...: any): ...any
		return Method(...)
	end
end

--[=[
	Builds the transparent caller installed on a stub.

	@param Record The record.
	@return The caller.
]=]
local function createCaller(Record: BridgeRecord): (...any) -> ...any
	local function route(...: any): ...any
		if Record.HasReturns and not Record.FireAndForget then
			return Transport.call(Record.Endpoint, ...)
		end

		Transport.send(Record.Endpoint, ...)
		return nil
	end

	local Caller = if Record.Access == ":" then function(_: any, ...: any): ...any
		return route(...)
	end else function(...: any): ...any
		return route(...)
	end

	CallerOwner[Caller] = Record

	return Caller
end

--[=[
	Binds a local method, or installs the caller on every stub of the record.

	@param Record The record.
]=]
local function syncRecord(Record: BridgeRecord): ()
	local Owner = findLocalOwner(Record)

	if Owner then
		local Handler = createHandler(Record, Owner)

		if Handler then
			Record.Owner = Owner
			Transport.listen(Record.Endpoint, Handler, Record.HasHeader)

			return
		end
	end

	for _, Name in Record.Services do
		local Target, IsStub = ensureStub(Name, true)

		if Target then
			local Real = findLocalOwner(Record)

			if Real then
				local Handler = createHandler(Record, Real)

				if Handler then
					Record.Owner = Real
					Transport.listen(Record.Endpoint, Handler, Record.HasHeader)

					return
				end
			end

			if type(Target) == "table" and (IsStub or Target[Record.Method] == nil or CallerOwner[Target[Record.Method]] ~= nil) then
				Target[Record.Method] = createCaller(Record)
			end
		end
	end

	for _, Name in Record.Modules do
		local Target, IsStub = ensureStub(Name, false)

		if Target then
			local Real = findLocalOwner(Record)

			if Real then
				local Handler = createHandler(Record, Real)

				if Handler then
					Record.Owner = Real
					Transport.listen(Record.Endpoint, Handler, Record.HasHeader)

					return
				end
			end

			if type(Target) == "table" and (IsStub or Target[Record.Method] == nil or CallerOwner[Target[Record.Method]] ~= nil) then
				Target[Record.Method] = createCaller(Record)
			end
		end
	end
end

--[=[
	Returns the next id of the compact space, or a hashed id.

	@param Name The endpoint name used by the hashed mode.
	@return The wire id.
]=]
local function allocateId(Name: string): number
	if BridgeService.CompactIds then
		if nextEndpointId > MAX_COMPACT_ID then
			error(`[Bridge] '{Name}' does not fit the compact id space: set CompactIds = false`, 0)
		end

		local Id = nextEndpointId
		nextEndpointId += 1

		return Id
	end

	return Protocol.hash(Name)
end

--[=[
	Rewrites the manifest hash from every registered endpoint.

]=]
local function refreshManifest(): ()
	Transport.setManifest(Protocol.hash(table.concat(manifestParts, ";")))
end

--[=[
	Builds one manifest line: both sides compare these before trusting an id.

	@param Name The endpoint name.
	@param Id The wire id.
	@param Returns Whether the endpoint answers.
	@param Reliable Whether it uses the reliable lane.
	@param Args The argument signature.
	@param Results The result signature.
	@return The manifest line.
]=]
local function manifestLine(Name: string, Id: number, Returns: boolean, Reliable: boolean, Args: string, Results: string): string
	return `{Name}|{Id}|{if Returns then 1 else 0}|{if Reliable then 1 else 0}|{Args}|{Results}`
end

--[=[
	Registers one channel endpoint and adds it to the manifest.

	@param Name The endpoint name.
	@param Reliable Whether it uses the reliable lane.
	@param Returns Whether it answers.
	@return The endpoint.
]=]
local function registerChannelEndpoint(Name: string, Reliable: boolean, Returns: boolean): any
	local Id = allocateId(Name)
	local Endpoint = Transport.register(
		Id,
		Name,
		Reliable,
		Returns,
		Transport.DYNAMIC,
		if Returns then Transport.DYNAMIC else nil,
		math.huge
	)

	manifestParts[#manifestParts + 1] = manifestLine(Name, Id, Returns, Reliable, "dynamic", if Returns then "dynamic" else "void")

	return Endpoint
end

--[=[
	Registers the three endpoints of a channel, moving its listeners when it is rebuilt.

	@param Network The channel.
]=]
local function registerChannel(Network: any): ()
	local OldEvent = Network.Event
	local OldStream = Network.Stream
	local OldRequest = Network.Request

	Network.Event = registerChannelEndpoint(`{Network.Name}#E`, true, false)
	Network.Stream = registerChannelEndpoint(`{Network.Name}#U`, false, false)
	Network.Request = registerChannelEndpoint(`{Network.Name}#I`, true, true)

	if Network.Args then
		Transport.applyPolicy(Network.Event, { Args = Network.Args })
		Transport.applyPolicy(Network.Stream, { Args = Network.Args })
		Transport.applyPolicy(Network.Request, { Args = Network.Args })
	end

	if OldEvent and OldEvent.Handler then
		Transport.listen(Network.Event, OldEvent.Handler, OldEvent.WantsHeader)
	end

	if OldStream and OldStream.Handler then
		Transport.listen(Network.Stream, OldStream.Handler, OldStream.WantsHeader)
	end

	if OldRequest and OldRequest.Handler then
		Transport.listen(Network.Request, OldRequest.Handler, OldRequest.WantsHeader)
	end
end

--[=[
	Resets every endpoint to the global settings.
]=]
local function applyEndpointDefaults(): ()
	for _, Record in BridgeService.RecordsById do
		local Endpoint = Record.Endpoint

		Endpoint.Rate = BridgeService.MaxCallsPerSecond or 0
		Endpoint.MaxInFlight = BridgeService.MaxInFlight or 0
		Endpoint.DeepValidation = BridgeService.DeepValidation == true
	end
end

--[=[
	Re-applies every per-endpoint override on top of the defaults.
]=]
local function applyPolicies(): ()
	for Key, Policy in EndpointPolicies do
		local Record = BridgeService.RecordsByName[Key]

		if Record then
			if Transport.CanRewrite then
				if Policy.Returns ~= nil then
					Record.HasReturns = Policy.Returns == true
				end

				if Policy.Reliable ~= nil then
					Record.Reliable = Policy.Reliable == true
				end
			end

			if Policy.FireAndForget ~= nil then
				Record.FireAndForget = Policy.FireAndForget == true
			end

			Transport.applyPolicy(Record.Endpoint, Policy)
		end
	end
end

--[=[
	Rebuilds records, endpoint ids, the manifest and, once every module exists, every stub.

	@param Bind Whether handlers and callers can be bound yet.
]=]
local function compileRecords(Bind: boolean): ()
	Transport.configure(BridgeService)
	Transport.reset()
	table.clear(BridgeService.RecordsById)
	table.clear(BridgeService.RecordsByName)
	table.clear(manifestParts)

	local Items = script:GetCollected("expose") or {}
	local Records = {}

	for _, Item in Items do
		local Record = compileRecord(Item)

		if Record then
			Records[#Records + 1] = Record
		end
	end

	table.sort(Records, function(Left: BridgeRecord, Right: BridgeRecord): boolean
		return Left.Name < Right.Name
	end)

	if BridgeService.CompactIds and #Records > MAX_COMPACT_ID then
		warn(`[Bridge] {#Records} endpoints exceed the compact id space: switching to hashed ids`)
		BridgeService.CompactIds = false
		Transport.configure(BridgeService)
	end

	nextEndpointId = 1

	for Index, Record in Records do
		Record.Id = if BridgeService.CompactIds then Index else Protocol.hash(Record.Name)
		local Clash = BridgeService.RecordsById[Record.Id]

		if Clash then
			error(`[Bridge] '{Record.Name}' collides with '{Clash.Name}': rename one`, 0)
		end

		Clash = BridgeService.RecordsByName[Record.Name]

		if Clash then
			error(`[Bridge] '{Record.Name}' is exposed twice and would share one endpoint`, 0)
		end

		if Record.HasReturns and not Record.Results then
			Record.Results = Transport.DYNAMIC
		end

		Record.Endpoint = Transport.register(
			Record.Id,
			Record.Name,
			Record.Reliable,
			Record.HasReturns,
			Record.Args,
			Record.Results,
			Record.Arity
		)

		manifestParts[#manifestParts + 1] = manifestLine(
			Record.Name,
			Record.Id,
			Record.HasReturns,
			Record.Reliable,
			Record.Signature,
			Record.ResultSignature
		)
		BridgeService.RecordsById[Record.Id] = Record
		BridgeService.RecordsByName[Record.Name] = Record

		local Primary = Record.Services[1] or Record.Modules[1]

		if Primary then
			BridgeService.RecordsByName[`{Primary}:{Record.Method}`] = Record
		end

		for _, Name in Record.Modules do
			BridgeService.RecordsByName[`{Name}.{Record.Method}`] = Record
			BridgeService.RecordsByName[`{Name}:{Record.Method}`] = Record
		end

		for _, Name in Record.Services do
			BridgeService.RecordsByName[`{Name}.{Record.Method}`] = Record
			BridgeService.RecordsByName[`{Name}:{Record.Method}`] = Record
		end

		nextEndpointId = if BridgeService.CompactIds then Index + 1 else nextEndpointId
	end

	for _, Name in channelOrder do
		registerChannel(Channels[Name])
	end

	refreshManifest()

	applyEndpointDefaults()
	applyPolicies()

	if Bind then
		for _, Record in Records do
			syncRecord(Record)
		end
	end
end

--[=[
	Fires the public telemetry signals after a handler ran.

	@param Endpoint The endpoint.
	@param Player The sender, or nil.
	@param Success Whether the handler succeeded.
	@param Duration The handler duration in milliseconds.
]=]
local function onHandled(Endpoint: any, Player: Player?, Success: boolean, Duration: number): ()
	if not Success then
		return
	end

	local Record = BridgeService.RecordsById[Endpoint.Id]

	if not Record then
		return
	end

	if Endpoint.Returns then
		BridgeService.Invoked:Fire(Record, Player, Duration)
	else
		BridgeService.Dispatched:Fire(Record, Player, Duration)
	end
end

--// Public //--

--[=[
	Applies the public settings. Every field is optional; no preset is applied.

	@param Config The settings to change.
]=]
function BridgeService:Configure(Config: BridgeConfig): ()
	if type(Config) ~= "table" then
		warn("[Bridge] Configure expects a table")
		return
	end

	for Name, Value in Config do
		if Name == "Batching" then
			self.Batching = normalizeBatching(Value)
		elseif CONFIG_FIELDS[Name] then
			local Minimum = FIELD_MINIMUMS[Name]

			if not accepts(Name, Value) then
				warn(`[Bridge] '{Name}' must be a {FIELD_KINDS[Name] or "function or nil"}`)
			elseif Minimum and Value < Minimum then
				warn(`[Bridge] '{Name}' must be at least {Minimum}`)
			elseif Name == "TimestampFormat" then
				self.TimestampFormat = Value
			else
				self[Name] = Value
			end
		else
			warn(`[Bridge] unknown setting '{Name}'`)
		end
	end

	configDirty = true
	Transport.configure(self)

	if next(self.RecordsById) then
		applyEndpointDefaults()
		applyPolicies()
	end

	if not Transport.CanRewrite then
		self.Seal = Transport.Seal
		self.CompactIds = Transport.Compact
		self.MaxReliableBytes = Transport.ReliableCap
		warn("[Bridge] Configure after the first packet: compact ids, seal and packet caps are frozen")
	end
end

--[=[
	Re-reads the Configuration attributes and applies them like Configure.

	Use it after editing the attributes at runtime or from a server script.

]=]
function BridgeService:Refresh(): ()
	applyAttributes()
	self:Configure({})
end

--[=[
	Enables or disables frame batching. Accepts the former per-lane table.

	@param Config A boolean or the legacy table.
]=]
function BridgeService:SetBatching(Config: any): ()
	self:Configure({ Batching = Config })
end

--[=[
	Sets the call timeout in seconds.

	@param TimeoutSeconds The timeout.
]=]
function BridgeService:SetTimeout(TimeoutSeconds: number): ()
	if type(TimeoutSeconds) ~= "number" or TimeoutSeconds <= 0 then
		warn("[Bridge] SetTimeout expects a positive number of seconds")
		return
	end

	self.Timeout = TimeoutSeconds
end

--[=[
	Enables or disables network telemetry logs.

	@param Enabled Whether debug output is active.
]=]
function BridgeService:SetDebug(Enabled: boolean): ()
	if type(Enabled) ~= "boolean" then
		warn("[Bridge] SetDebug expects a boolean")
		return
	end

	self.Debug = Enabled
	Transport.Debug = Enabled
end

--[=[
	Overrides one endpoint without touching the global settings.

	@param Name The endpoint name or numeric id.
	@param Policy The fields to change.
]=]
function BridgeService:SetEndpointPolicy(Name: string | number, Policy: EndpointPolicy): ()
	if type(Policy) ~= "table" then
		warn("[Bridge] SetEndpointPolicy expects a table")
		return
	end

	local Fields = {}

	for Field, Value in Policy do
		if POLICY_NUMBERS[Field] then
			if type(Value) ~= "number" or Value < 0 then
				warn(`[Bridge] policy '{Field}' must be a number >= 0`)
			else
				Fields[Field] = Value
			end
		elseif POLICY_BOOLEANS[Field] then
			if type(Value) ~= "boolean" then
				warn(`[Bridge] policy '{Field}' must be a boolean`)
			else
				Fields[Field] = Value
			end
		elseif POLICY_SCHEMAS[Field] then
			Fields[Field] = Value
		else
			warn(`[Bridge] unknown endpoint policy '{Field}'`)
		end
	end

	local Record = if type(Name) == "number" then self.RecordsById[Name] else self.RecordsByName[Name]
	local Key = if Record then Record.Name else tostring(Name)
	local Existing = EndpointPolicies[Key] or {}

	for Field, Value in Fields do
		Existing[Field] = Value
	end

	EndpointPolicies[Key] = Existing

	if not Record then
		return
	end

	if Transport.CanRewrite then
		if Fields.Returns ~= nil then
			Record.HasReturns = Fields.Returns == true
		end

		if Fields.Reliable ~= nil then
			Record.Reliable = Fields.Reliable == true
		end
	elseif Fields.Returns ~= nil or Fields.Reliable ~= nil then
		warn("[Bridge] the return and lane of an endpoint are frozen after the first packet")
	end

	if Fields.FireAndForget ~= nil then
		Record.FireAndForget = Fields.FireAndForget == true
	end

	Transport.applyPolicy(Record.Endpoint, Existing)
end

--[=[
	Builds the bridge during the module loading phase.
]=]
function BridgeService.Build(): ()
	BridgeService.OnViolation = BridgeService.OnViolation or defaultViolation

	if BridgeService.TimestampFormat then
		warn("[Bridge] TimestampFormat is kept for compatibility but v2 frames carry no timestamp field")
	end

	Transport.OnHandled = onHandled
	Transport.configure(BridgeService)
	compileRecords(false)
	Transport.start()
	configDirty = false
end

--[=[
	Binds local handlers and opens the client once every module has built.
]=]
function BridgeService.Init(): ()
	if configDirty then
		if Transport.CanRewrite then
			Transport.configure(BridgeService)
			compileRecords(true)
		else
			warn("[Bridge] Configure was called after the bridge was frozen: compact ids were not rebuilt")
		end

		configDirty = false
	end

	for _, Record in BridgeService.RecordsById do
		syncRecord(Record)
	end

	task.defer(function()
		Transport.open()
	end)
end

--[=[
	Returns a named channel. The server passes its target first on Fire, Emit and Invoke.

	@param Name The channel name.
	@return The channel.
]=]
function BridgeService:GetNetwork(Name: string): any
	local Network = Channels[Name]

	if Network then
		return Network
	end

	Network = Channel.new(Name, nil, nil, nil)
	Channels[Name] = Network
	channelOrder[#channelOrder + 1] = Name

	registerChannel(Network)
	refreshManifest()

	if not Transport.CanRewrite then
		warn(`[Bridge] channel '{Name}' was created after the handshake; both sides must create it before the first packet`)
	end

	return Network
end

BridgeService.RegisterNetwork = BridgeService.GetNetwork

--[=[
	Finds a record by numeric id or canonical name.

	@param Identifier The id or name.
	@return The record, or nil.
]=]
function BridgeService:GetRecord(Identifier: number | string): BridgeRecord?
	if type(Identifier) == "number" then
		return self.RecordsById[Identifier]
	end

	return self.RecordsByName[Identifier]
end

--[=[
	Returns every compiled record.

	@return An array of records.
]=]
function BridgeService:GetRecords(): { BridgeRecord }
	local Records = {}

	for _, Record in self.RecordsById do
		Records[#Records + 1] = Record
	end

	return Records
end

--[=[
	Returns the stub registered for a module or service name.

	@param Name The target name.
	@return The stub, or nil.
]=]
function BridgeService:GetStub(Name: string): any?
	return self.Stubs[`M:{Name}`] or self.Stubs[`S:{Name}`]
end

--[=[
	Returns whether a method is exposed.

	@param Name The canonical name.
	@return True when exposed.
]=]
function BridgeService:IsExposed(Name: string): boolean
	return self.RecordsByName[Name] ~= nil
end

--[=[
	Flushes every queued frame now.

]=]
function BridgeService:Flush(): ()
	Transport.flush()
end

--[=[
	Returns the clock both sides agree on.

	@return The server time.
]=]
function BridgeService:GetSyncedTime(): number
	return workspace:GetServerTimeNow()
end

--[=[
	Desynchronises this client's seal after the loader reports tampering.

	@param Increment The poison amount.
]=]
function BridgeService:IncrementOffset(Increment: number): ()
	Security.poison(Increment)
end

--[=[
	Returns the manifest hash of this build.

	@return The hash.
]=]
function BridgeService:GetManifestHash(): number
	return Transport.getManifestHash()
end

--[=[
	Returns the transport and guard counters.

	@return A table of counters.
]=]
function BridgeService:GetStats(): { [string]: number }
	local Stats = Transport.getStats()

	for Name, Value in Security.getStats() do
		if Stats[Name] == nil then
			Stats[Name] = Value
		else
			Stats[`Guard{Name}`] = Value
		end
	end

	Stats.Endpoints = #self:GetRecords()
	Stats.Channels = #channelOrder

	return Stats
end

--// Decorators //--

--[=[
	@collect
	@export usages arguments:advanced returns:advanced
	@context *
]=]
game:RegisterDecorator("expose", function(Context: any, Wrapped: (...any) -> ...any)
	local Owner = Context.Content or Context.Instance.Content

	Exposed[Owner] = Exposed[Owner] or {}
	Exposed[Owner][Context.Method] = Wrapped

	return Context.OriginalFunction
end)

game:RegisterDecorator("OnEvent", function(_: any, Callback: (Header: BridgeContext, ...any) -> (), Name: string)
	BridgeService:GetNetwork(Name):OnEvent(Callback)

	return Callback
end)

game:RegisterDecorator("OnEmit", function(_: any, Callback: (Header: BridgeContext, ...any) -> (), Name: string)
	BridgeService:GetNetwork(Name):OnEmit(Callback)

	return Callback
end)

game:RegisterDecorator("OnInvoke", function(_: any, Callback: (Header: BridgeContext, ...any) -> ...any, Name: string)
	BridgeService:GetNetwork(Name):OnInvoke(Callback)

	return Callback
end)

--// Registration //--

game:RegisterService("BridgeService", BridgeService)
game:RegisterService("NetworkService", BridgeService)

--[=[
	Transparent RPC networking for Nodeal.
]=]
return __(BridgeService)
