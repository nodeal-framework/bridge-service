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
local bit32 = bit32
local math = math
local string = string

--// Types //--

export type Stream = {
	Data: buffer,
	Used: number,
	Head: number,
	Cap: number,
	Queued: boolean,
	Lane: number,
	Player: Player?,
	Parked: boolean,
}

--// Constants //--

local ANSWER_ID = 0
local COMPACT_CONTROL_ID = 255
local HASH_CONTROL_ID = 4294967295
local MAX_VARINT = 4194303
local STREAM_INITIAL_BYTES = 1024
local STREAM_SHRINK_BYTES = 65536

--// Module //--

local Protocol = {
	ANSWER_ID = ANSWER_ID,
	COMPACT_CONTROL_ID = COMPACT_CONTROL_ID,
	HASH_CONTROL_ID = HASH_CONTROL_ID,
	MAX_VARINT = MAX_VARINT,
}

--// Private //--

--[=[
	Reads one byte without stepping past the packet.

	@param Data The packet buffer.
	@param Offset The byte to read.
	@param Limit The first byte that may not be read.
	@return The byte, or nil when the packet ends first.
]=]
local function readByte(Data: buffer, Offset: number, Limit: number): number?
	if Offset >= Limit then
		return nil
	end

	return buffer.readu8(Data, Offset)
end

--// Public //--

--[=[
	Returns the width of an endpoint id in bytes.

	@param Compact Whether the build uses one-byte sorted ids.
	@return One for compact builds, four for hashed builds.
]=]
function Protocol.idWidth(Compact: boolean): number
	if Compact then
		return 1
	end

	return 4
end

--[=[
	Returns the reserved control id of the current build.

	@param Compact Whether the build uses one-byte sorted ids.
	@return The id reserved for handshake frames.
]=]
function Protocol.controlId(Compact: boolean): number
	if Compact then
		return COMPACT_CONTROL_ID
	end

	return HASH_CONTROL_ID
end

--[=[
	Hashes a name with FNV-1a on 32 bits.

	@param Text The endpoint name.
	@return A non-zero id that is never the reserved control id.
]=]
function Protocol.hash(Text: string): number
	local Hash = 2166136261

	for Index = 1, #Text do
		-- FNV prime 16777619 is 2^24 + 2^8 + 2^7 + 2^4 + 2^1 + 1, so the product
		-- stays inside bit32 instead of losing precision in a double.
		Hash = bit32.bxor(Hash, string.byte(Text, Index))
		Hash = bit32.band(
			Hash + bit32.lshift(Hash, 1) + bit32.lshift(Hash, 4) + bit32.lshift(Hash, 7)
				+ bit32.lshift(Hash, 8) + bit32.lshift(Hash, 24),
			0xFFFFFFFF
		)
	end

	if Hash == ANSWER_ID then
		Hash = 1
	elseif Hash == HASH_CONTROL_ID then
		Hash = HASH_CONTROL_ID - 1
	end

	return Hash
end

--[=[
	Mixes a key and a sequence number into a packet tag.

	@param Key The per-player key.
	@param Number The packet sequence number.
	@return A 32 bit tag.
]=]
function Protocol.mix(Key: number, Number: number): number
	local Mixed = bit32.bxor(Key, Number * 40503)
	Mixed = (bit32.bxor(Mixed, bit32.rshift(Mixed, 13)) * 23505) % 4294967296
	Mixed = (bit32.bxor(Mixed, bit32.rshift(Mixed, 11)) * 44117) % 4294967296

	return bit32.bxor(Mixed, bit32.rshift(Mixed, 16))
end

--[=[
	Returns how many bytes a varint needs.

	@param Value The value to encode.
	@return One, two or three bytes.
]=]
function Protocol.varIntSize(Value: number): number
	if Value < 128 then
		return 1
	elseif Value < 16384 then
		return 2
	end

	return 3
end

--[=[
	Writes a 7-bit continuation varint.

	@param Data The buffer to write into.
	@param Offset The byte to start at.
	@param Value The value to encode.
	@return The byte after the varint.
]=]
function Protocol.writeVarInt(Data: buffer, Offset: number, Value: number): number
	if Value < 128 then
		buffer.writeu8(Data, Offset, Value)
		return Offset + 1
	elseif Value < 16384 then
		buffer.writeu8(Data, Offset, bit32.bor(bit32.band(Value, 0x7F), 0x80))
		buffer.writeu8(Data, Offset + 1, bit32.rshift(Value, 7))
		return Offset + 2
	end

	buffer.writeu8(Data, Offset, bit32.bor(bit32.band(Value, 0x7F), 0x80))
	buffer.writeu8(Data, Offset + 1, bit32.bor(bit32.band(bit32.rshift(Value, 7), 0x7F), 0x80))
	buffer.writeu8(Data, Offset + 2, bit32.rshift(Value, 14))

	return Offset + 3
end

--[=[
	Reads a varint without stepping past the limit.

	@param Data The packet buffer.
	@param Offset The byte to start at.
	@param Limit The first byte that may not be read.
	@return The value and the next offset, or nil and the offset when truncated.
]=]
function Protocol.readVarInt(Data: buffer, Offset: number, Limit: number): (number?, number)
	local First = readByte(Data, Offset, Limit)

	if not First then
		return nil, Offset
	elseif First < 128 then
		return First, Offset + 1
	end

	local Second = readByte(Data, Offset + 1, Limit)

	if not Second then
		return nil, Offset
	elseif Second < 128 then
		return bit32.bor(bit32.band(First, 0x7F), bit32.lshift(Second, 7)), Offset + 2
	end

	local Third = readByte(Data, Offset + 2, Limit)

	if not Third then
		return nil, Offset
	end

	return bit32.bor(
		bit32.band(First, 0x7F),
		bit32.lshift(bit32.band(Second, 0x7F), 7),
		bit32.lshift(Third, 14)
	), Offset + 3
end

--[=[
	Writes an endpoint id.

	@param Data The buffer to write into.
	@param Offset The byte to start at.
	@param Id The endpoint id.
	@param Compact Whether the build uses one-byte ids.
	@return The byte after the id.
]=]
function Protocol.writeId(Data: buffer, Offset: number, Id: number, Compact: boolean): number
	if Compact then
		buffer.writeu8(Data, Offset, Id)
		return Offset + 1
	end

	buffer.writeu32(Data, Offset, Id)

	return Offset + 4
end

--[=[
	Reads an endpoint id.

	@param Data The packet buffer.
	@param Offset The byte to start at.
	@param Compact Whether the build uses one-byte ids.
	@return The endpoint id.
]=]
function Protocol.readId(Data: buffer, Offset: number, Compact: boolean): number
	if Compact then
		return buffer.readu8(Data, Offset)
	end

	return buffer.readu32(Data, Offset)
end

--[=[
	Creates an empty stream that leaves head bytes free at the front of every packet.

	@param Head The number of reserved bytes.
	@param Cap The largest packet this stream may build.
	@param Lane The reliable or unreliable lane.
	@param Player The owner of the stream, when built on the server.
	@return A new stream.
]=]
function Protocol.createStream(Head: number, Cap: number, Lane: number, Player: Player?): Stream
	return {
		Data = buffer.create(STREAM_INITIAL_BYTES),
		Used = Head,
		Head = Head,
		Cap = Cap,
		Queued = false,
		Lane = Lane,
		Player = Player,
		Parked = Player ~= nil,
	}
end

--[=[
	Grows a stream so that it can hold the requested number of bytes.

	@param Stream The stream to grow.
	@param Needed The byte count the stream must hold.
]=]
function Protocol.grow(Stream: Stream, Needed: number): ()
	if Needed <= buffer.len(Stream.Data) then
		return
	end

	local Data = buffer.create(math.max(Needed, buffer.len(Stream.Data) * 2))
	buffer.copy(Data, 0, Stream.Data, 0, Stream.Used)
	Stream.Data = Data
end

--[=[
	Writes a frame header and reserves the payload bytes.

	@param Stream The stream to write into.
	@param Id The endpoint id, or zero for an answer.
	@param CallId The call id, when the endpoint answers.
	@param PayloadLength The payload byte count.
	@param Compact Whether the build uses one-byte ids.
	@return The offset where the payload starts.
]=]
function Protocol.writeFrameHeader(
	Stream: Stream,
	Id: number,
	CallId: number?,
	PayloadLength: number,
	Compact: boolean
): number
	local IdSize = Protocol.idWidth(Compact)
	local FrameLength = IdSize + (if CallId then 2 else 0) + PayloadLength
	local Total = Protocol.varIntSize(FrameLength) + FrameLength

	Protocol.grow(Stream, Stream.Used + Total)

	local Offset = Protocol.writeVarInt(Stream.Data, Stream.Used, FrameLength)
	Offset = Protocol.writeId(Stream.Data, Offset, Id, Compact)

	if CallId then
		buffer.writeu16(Stream.Data, Offset, CallId)
		Offset += 2
	end

	Stream.Used = Offset + PayloadLength

	return Offset
end

--[=[
	Writes a complete frame into a plain buffer.

	@param Data The buffer to write into.
	@param Offset The byte to start at.
	@param Id The endpoint id, or zero for an answer.
	@param CallId The call id, when the endpoint answers.
	@param PayloadLength The payload byte count.
	@param Compact Whether the build uses one-byte ids.
	@return The offset where the payload starts.
]=]
function Protocol.writeFrame(
	Data: buffer,
	Offset: number,
	Id: number,
	CallId: number?,
	PayloadLength: number,
	Compact: boolean
): number
	local IdSize = Protocol.idWidth(Compact)
	local FrameLength = IdSize + (if CallId then 2 else 0) + PayloadLength
	local Start = Protocol.writeVarInt(Data, Offset, FrameLength)

	Start = Protocol.writeId(Data, Start, Id, Compact)

	if CallId then
		buffer.writeu16(Data, Start, CallId)
		Start += 2
	end

	return Start
end

--[=[
	Appends a pre-encoded frame to a stream.

	@param Stream The destination stream.
	@param Source The buffer holding the frame.
	@param Offset The first byte of the frame.
	@param Length The frame byte count.
]=]
function Protocol.append(Stream: Stream, Source: buffer, Offset: number, Length: number): ()
	Protocol.grow(Stream, Stream.Used + Length)
	buffer.copy(Stream.Data, Stream.Used, Source, Offset, Length)
	Stream.Used += Length
end

--[=[
	Takes the pending bytes as an exact packet and empties the stream.

	@param Stream The stream to drain.
	@return A buffer holding exactly the packet.
]=]
function Protocol.take(Stream: Stream): buffer
	local Packet = buffer.create(Stream.Used)
	buffer.copy(Packet, 0, Stream.Data, 0, Stream.Used)
	Stream.Used = Stream.Head

	if buffer.len(Stream.Data) > STREAM_SHRINK_BYTES then
		Stream.Data = buffer.create(STREAM_INITIAL_BYTES)
	end

	return Packet
end

return __(Protocol)
