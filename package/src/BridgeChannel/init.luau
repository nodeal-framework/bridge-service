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

local setmetatable = setmetatable

--// Services //--

local BufferizeService = game:GetService("BufferizeService")

--// Modules //--

local Transport = require(script.Parent.BridgeTransport)

--// Types //--

export type Channel = {
	Name: string,
	Event: any,
	Stream: any,
	Request: any,
	Fire: (self: Channel, ...any) -> (),
	Emit: (self: Channel, ...any) -> (),
	Invoke: (self: Channel, ...any) -> ...any,
	OnEvent: (self: Channel, Callback: (Header: any, ...any) -> ()) -> (),
	OnEmit: (self: Channel, Callback: (Header: any, ...any) -> ()) -> (),
	OnInvoke: (self: Channel, Callback: (Header: any, ...any) -> ...any) -> (),
	SetInterface: (self: Channel, Interface: any?, ...any) -> (),
}

--// Module //--

local Channel = {}
Channel.__index = Channel

--[=[
	Builds a channel around three endpoints the service already registered.

	@param Name The channel name.
	@param Event The reliable one-way endpoint.
	@param Stream The unreliable one-way endpoint.
	@param Request The request endpoint.
	@return The channel.
]=]
function Channel.new(Name: string, Event: any, Stream: any, Request: any): Channel
	return setmetatable({
		Name = Name,
		Event = Event,
		Stream = Stream,
		Request = Request,
	}, Channel)
end

--[=[
	Fires a reliable one-way event. On the server the first value is the target.

	@param ... The target and values, or just the values on the client.
]=]
function Channel:Fire(...: any): ()
	Transport.send(self.Event, ...)
end

--[=[
	Emits an unreliable one-way event. On the server the first value is the target.

	@param ... The target and values, or just the values on the client.
]=]
function Channel:Emit(...: any): ()
	Transport.send(self.Stream, ...)
end

--[=[
	Invokes the other side and waits for its answer. On the server the first value is
	the target.

	@param ... The target and values, or just the values on the client.
	@yields
	@return The handler results, or nil on failure or timeout.
]=]
function Channel:Invoke(...: any): ...any
	return Transport.call(self.Request, ...)
end

--[=[
	Listens to the reliable one-way endpoint.

	@param Callback The handler.
]=]
function Channel:OnEvent(Callback: (Header: any, ...any) -> ()): ()
	Transport.listen(self.Event, Callback, true)
end

--[=[
	Listens to the unreliable one-way endpoint.

	@param Callback The handler.
]=]
function Channel:OnEmit(Callback: (Header: any, ...any) -> ()): ()
	Transport.listen(self.Stream, Callback, true)
end

--[=[
	Listens to the request endpoint.

	@param Callback The handler.
]=]
function Channel:OnInvoke(Callback: (Header: any, ...any) -> ...any): ()
	Transport.listen(self.Request, Callback, true)
end

--[=[
	Types the arguments of all three endpoints. A schema or a BufferDescriptor is
	accepted; nil returns to dynamic encoding.

	@param Interface The schema, or nil.
	@param ... Extra arguments for BufferizeService.new.
]=]
function Channel:SetInterface(Interface: any?, ...: any): ()
	local Args = Transport.DYNAMIC

	if Interface then
		Args = if Interface.schemas then Interface else BufferizeService.new(Interface, ...)
	end

	self.Args = Args

	if not Transport.CanRewrite then
		warn(`[Bridge] channel '{self.Name}': the interface changed after the handshake; both sides must agree`)
	end

	Transport.applyPolicy(self.Event, { Args = Args })
	Transport.applyPolicy(self.Stream, { Args = Args })
	Transport.applyPolicy(self.Request, { Args = Args })
end

return __(Channel)
