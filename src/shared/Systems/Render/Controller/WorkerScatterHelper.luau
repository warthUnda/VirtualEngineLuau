--!strict
--!native
--!optimize 2

--[=[
	@class WorkerScatterHelper
	Run-coalesced dual-stream triangle scatter across parallel worker scanline slices.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

const RENDER_BUFFER_LAYOUT_SIZE = RenderConfig.RenderBufferLayoutSize :: number
const UNTEXTURED_STRIDE = (RenderConfig.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (RenderConfig.RenderBufferLayoutSize or 64) :: number
const SCATTER_BUCKET_BYTES = 4096 :: number
const MAX_WORKER_SLOTS = (RenderConfig.MaxWorkerSlots or 16) :: number

export type ScatterRequest = {
	ChunkUntexTris: { buffer },
	ChunkUntexBounds: { buffer },
	ChunkUntexCounts: { number },
	ChunkTexTris: { buffer },
	ChunkTexBounds: { buffer },
	ChunkTexCounts: { number },
	ChunkCount: number,
	RowToWorker: buffer,
	ActiveHeight: number,
	WorkerCount: number,
	OutUntexSlices: { buffer },
	OutUntexBytes: { number },
	OutTexSlices: { buffer },
	OutTexBytes: { number },
}

const EmptySlice = buffer.create(0) :: buffer
local UntexRangeTags = buffer.create(16384) :: buffer
local TexRangeTags = buffer.create(16384) :: buffer
const WriteUntexOff = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const WriteTexOff = table.create(MAX_WORKER_SLOTS, 0) :: { number }

local WorkerScatterHelper = {}

local function ensureTagCapacity(TagBuf: buffer, Needed: number): buffer
	if buffer.len(TagBuf) >= Needed then return TagBuf end
	local NextCap = math.max(16384, buffer.len(TagBuf)) :: number
	while NextCap < Needed do NextCap *= 2 end
	return buffer.create(NextCap)
end

local function acquireBucketedSlice(PrevSlice: buffer?, ByteLen: number): buffer
	if ByteLen <= 0 then return EmptySlice end
	const BucketLen = ((ByteLen + SCATTER_BUCKET_BYTES - 1) // SCATTER_BUCKET_BYTES) * SCATTER_BUCKET_BYTES :: number
	if PrevSlice ~= nil then
		const PrevLen = buffer.len(PrevSlice) :: number
		if PrevLen >= ByteLen and PrevLen <= BucketLen * 2 then return PrevSlice end
	end
	return buffer.create(BucketLen)
end

local function scatterStreamWithTags(
	Count: number, Tris: buffer, Stride: number, Tags: buffer, TagCursor: number,
	WriteOff: { number }, OutSlices: { buffer }
)
	local t = 0 :: number
	while t < Count do
		const Tag = buffer.readu8(Tags, TagCursor + t) :: number
		const FirstW, LastW = bit32.rshift(Tag, 4), bit32.band(Tag, 15)
		if FirstW > 0 and FirstW == LastW then
			local RunEnd = t + 1 :: number
			while RunEnd < Count and buffer.readu8(Tags, TagCursor + RunEnd) == Tag do RunEnd += 1 end
			const RunBytes = (RunEnd - t) * Stride :: number
			const DstOff = WriteOff[FirstW] :: number
			WriteOff[FirstW] = DstOff + RunBytes
			buffer.copy(OutSlices[FirstW], DstOff, Tris, t * Stride, RunBytes)
			t = RunEnd
			continue
		end
		if FirstW > 0 and LastW > FirstW then
			const SrcOff = t * Stride :: number
			for w = FirstW, LastW do
				const DstOff = WriteOff[w] :: number
				WriteOff[w] = DstOff + Stride
				buffer.copy(OutSlices[w], DstOff, Tris, SrcOff, Stride)
			end
		end
		t += 1
	end
end

function WorkerScatterHelper.ScatterDualChunksToWorkers(Req: ScatterRequest)
	const ChunkCount, RowToWorker, WorkerCount = Req.ChunkCount, Req.RowToWorker, Req.WorkerCount
	const OutUntexSlices, OutUntexBytes, OutTexSlices, OutTexBytes =
		Req.OutUntexSlices, Req.OutUntexBytes, Req.OutTexSlices, Req.OutTexBytes
	const MaxRow = math.min(Req.ActiveHeight - 1, buffer.len(RowToWorker) - 1) :: number
	for w = 1, WorkerCount do OutUntexBytes[w], OutTexBytes[w] = 0, 0 end
	if MaxRow < 0 then
		for w = 1, WorkerCount do OutUntexSlices[w], OutTexSlices[w] = EmptySlice, EmptySlice end
		return
	end

	local TotalU, TotalT = 0, 0
	for c = 1, ChunkCount do TotalU += Req.ChunkUntexCounts[c]; TotalT += Req.ChunkTexCounts[c] end
	if TotalU > 0 then UntexRangeTags = ensureTagCapacity(UntexRangeTags, TotalU) end
	if TotalT > 0 then TexRangeTags = ensureTagCapacity(TexRangeTags, TotalT) end
	const UTags, TTags = UntexRangeTags, TexRangeTags

	local UCursor, TCursor = 0, 0
	for c = 1, ChunkCount do
		const UCount, UBounds = Req.ChunkUntexCounts[c], Req.ChunkUntexBounds[c]
		for t = 0, UCount - 1 do
			const BOff = t * 4 :: number
			const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff), MaxRow)) :: number
			const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff + 2), MaxRow)) :: number
			if FirstW > 0 and LastW >= FirstW then
				buffer.writeu8(UTags, UCursor + t, bit32.bor(bit32.lshift(FirstW, 4), LastW))
				for w = FirstW, LastW do OutUntexBytes[w] += UNTEXTURED_STRIDE end
			else
				buffer.writeu8(UTags, UCursor + t, 0)
			end
		end
		UCursor += UCount

		const TCount, TBounds = Req.ChunkTexCounts[c], Req.ChunkTexBounds[c]
		for t = 0, TCount - 1 do
			const BOff = t * 4 :: number
			const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff), MaxRow)) :: number
			const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff + 2), MaxRow)) :: number
			if FirstW > 0 and LastW >= FirstW then
				buffer.writeu8(TTags, TCursor + t, bit32.bor(bit32.lshift(FirstW, 4), LastW))
				for w = FirstW, LastW do OutTexBytes[w] += TEXTURED_STRIDE end
			else
				buffer.writeu8(TTags, TCursor + t, 0)
			end
		end
		TCursor += TCount
	end

	for w = 1, WorkerCount do
		WriteUntexOff[w], WriteTexOff[w] = 0, 0
		OutUntexSlices[w] = acquireBucketedSlice(OutUntexSlices[w], OutUntexBytes[w])
		OutTexSlices[w] = acquireBucketedSlice(OutTexSlices[w], OutTexBytes[w])
	end

	UCursor, TCursor = 0, 0
	for c = 1, ChunkCount do
		const UCount = Req.ChunkUntexCounts[c]
		scatterStreamWithTags(UCount, Req.ChunkUntexTris[c], UNTEXTURED_STRIDE, UTags, UCursor, WriteUntexOff, OutUntexSlices)
		UCursor += UCount
		const TCount = Req.ChunkTexCounts[c]
		scatterStreamWithTags(TCount, Req.ChunkTexTris[c], TEXTURED_STRIDE, TTags, TCursor, WriteTexOff, OutTexSlices)
		TCursor += TCount
	end
end

function WorkerScatterHelper.DispatchStagedTriangles(
	StagedTriangles: buffer, StagedBounds: buffer, TriangleCount: number,
	RowToWorker: buffer, WorkerOffsets: { number }, BufferTable: { buffer },
	WorkerBufferCapacity: number, ActiveHeight: number?
)
	const BufferMaxRow = buffer.len(RowToWorker) - 1 :: number
	const MaxRow = if ActiveHeight ~= nil then math.min(ActiveHeight - 1, BufferMaxRow) else BufferMaxRow :: number
	if MaxRow < 0 or TriangleCount <= 0 then return end
	for TriangleIdx = 0, TriangleCount - 1 do
		const BoundsOffset = TriangleIdx * 4 :: number
		const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(StagedBounds, BoundsOffset), MaxRow)) :: number
		const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(StagedBounds, BoundsOffset + 2), MaxRow)) :: number
		if FirstW == 0 or LastW < FirstW then continue end
		const SourceOffset = TriangleIdx * RENDER_BUFFER_LAYOUT_SIZE :: number
		for WorkerIdx = FirstW, LastW do
			const DestOffset = WorkerOffsets[WorkerIdx] :: number
			if DestOffset + RENDER_BUFFER_LAYOUT_SIZE > WorkerBufferCapacity then continue end
			WorkerOffsets[WorkerIdx] = DestOffset + RENDER_BUFFER_LAYOUT_SIZE
			buffer.copy(BufferTable[WorkerIdx], DestOffset, StagedTriangles, SourceOffset, RENDER_BUFFER_LAYOUT_SIZE)
		end
	end
end

return WorkerScatterHelper
