--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const SCATTER_BUCKET_BYTES = 1024 :: number
const MAX_WORKER_SLOTS = RenderConfig.MaxWorkerSlots :: number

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

-- Buffers
const EmptySlice = buffer.create(0) :: buffer
local UntexRangeTags = buffer.create(32768) :: buffer
local TexRangeTags = buffer.create(32768) :: buffer

-- Tables --
const WriteUntexOff = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const WriteTexOff = table.create(MAX_WORKER_SLOTS, 0) :: { number }

local WorkerScatterHelper = {}

-- Local Functions --
local function ensureTagCapacity(TagBuf: buffer, NeededTriangles: number): buffer
	const NeededBytes = NeededTriangles * 2 :: number
	if buffer.len(TagBuf) >= NeededBytes then
		return TagBuf
	end
	local NextCap = math.max(32768, buffer.len(TagBuf)) :: number
	while NextCap < NeededBytes do
		NextCap *= 2
	end
	return buffer.create(NextCap)
end

local function acquireBucketedSlice(PrevSlice: buffer?, ByteLen: number): buffer
	if ByteLen <= 0 then
		return EmptySlice
	end
	const BucketLen = ((ByteLen + SCATTER_BUCKET_BYTES - 1) // SCATTER_BUCKET_BYTES) * SCATTER_BUCKET_BYTES :: number
	if PrevSlice ~= nil then
		const PrevLen = buffer.len(PrevSlice) :: number
		if PrevLen >= ByteLen and PrevLen <= BucketLen + SCATTER_BUCKET_BYTES then
			return PrevSlice
		end
	end
	return buffer.create(BucketLen)
end

local function scatterStreamWithTags(
	Count: number,
	Tris: buffer,
	Stride: number,
	Tags: buffer,
	TagCursor: number,
	WriteOff: { number },
	OutSlices: { buffer }
)
	local TriIdx = 0 :: number
	while TriIdx < Count do
		const TagOff = (TagCursor + TriIdx) * 2 :: number
		const Tag = buffer.readu16(Tags, TagOff) :: number
		const FirstW = bit32.band(Tag, 0xFF) :: number
		const LastW = bit32.rshift(Tag, 8) :: number
		if FirstW > 0 and FirstW == LastW then
			local RunEnd = TriIdx + 1 :: number
			while RunEnd < Count and buffer.readu16(Tags, (TagCursor + RunEnd) * 2) == Tag do
				RunEnd += 1
			end
			const RunBytes = (RunEnd - TriIdx) * Stride :: number
			const DstOff = WriteOff[FirstW] :: number
			WriteOff[FirstW] = DstOff + RunBytes
			buffer.copy(OutSlices[FirstW], DstOff, Tris, TriIdx * Stride, RunBytes)
			TriIdx = RunEnd
			continue
		end
		if FirstW > 0 and LastW > FirstW then
			const SrcOff = TriIdx * Stride :: number
			for WorkerIdx = FirstW, LastW do
				const DstOff = WriteOff[WorkerIdx] :: number
				WriteOff[WorkerIdx] = DstOff + Stride
				buffer.copy(OutSlices[WorkerIdx], DstOff, Tris, SrcOff, Stride)
			end
		end
		TriIdx += 1
	end
end

-- Functions --
--[=[
	Scatters untextured and textured triangle chunks into per-worker slices using 16-bit worker range tags.
	@param Req ScatterRequest -- Chunk streams, row-to-worker map, and output worker slice tables.
]=]
function WorkerScatterHelper.ScatterDualChunksToWorkers(Req: ScatterRequest)
	const ChunkCount, RowToWorker, WorkerCount = Req.ChunkCount, Req.RowToWorker, Req.WorkerCount
	const OutUntexSlices, OutUntexBytes, OutTexSlices, OutTexBytes =
		Req.OutUntexSlices, Req.OutUntexBytes, Req.OutTexSlices, Req.OutTexBytes
	const MaxRow = math.min(Req.ActiveHeight - 1, buffer.len(RowToWorker) - 1) :: number
	for WorkerIdx = 1, WorkerCount do
		OutUntexBytes[WorkerIdx], OutTexBytes[WorkerIdx] = 0, 0
	end
	if MaxRow < 0 then
		for WorkerIdx = 1, WorkerCount do
			OutUntexSlices[WorkerIdx], OutTexSlices[WorkerIdx] = EmptySlice, EmptySlice
		end
		return
	end

	local TotalU, TotalT = 0 :: number, 0 :: number
	for ChunkIdx = 1, ChunkCount do
		TotalU += Req.ChunkUntexCounts[ChunkIdx]
		TotalT += Req.ChunkTexCounts[ChunkIdx]
	end
	if TotalU > 0 then
		UntexRangeTags = ensureTagCapacity(UntexRangeTags, TotalU)
	end
	if TotalT > 0 then
		TexRangeTags = ensureTagCapacity(TexRangeTags, TotalT)
	end
	const UTags, TTags = UntexRangeTags, TexRangeTags

	local UCursor, TCursor = 0 :: number, 0 :: number
	for ChunkIdx = 1, ChunkCount do
		const UCount, UBounds = Req.ChunkUntexCounts[ChunkIdx], Req.ChunkUntexBounds[ChunkIdx]
		for TriIdx = 0, UCount - 1 do
			const BOff = TriIdx * 4 :: number
			const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff), MaxRow)) :: number
			const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff + 2), MaxRow)) :: number
			const TagOff = (UCursor + TriIdx) * 2 :: number
			if FirstW > 0 and LastW >= FirstW then
				buffer.writeu16(UTags, TagOff, bit32.bor(FirstW, bit32.lshift(LastW, 8)))
				for WorkerIdx = FirstW, LastW do
					OutUntexBytes[WorkerIdx] += UNTEXTURED_STRIDE
				end
			else
				buffer.writeu16(UTags, TagOff, 0)
			end
		end
		UCursor += UCount

		const TCount, TBounds = Req.ChunkTexCounts[ChunkIdx], Req.ChunkTexBounds[ChunkIdx]
		for TriIdx = 0, TCount - 1 do
			const BOff = TriIdx * 4 :: number
			const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff), MaxRow)) :: number
			const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff + 2), MaxRow)) :: number
			const TagOff = (TCursor + TriIdx) * 2 :: number
			if FirstW > 0 and LastW >= FirstW then
				buffer.writeu16(TTags, TagOff, bit32.bor(FirstW, bit32.lshift(LastW, 8)))
				for WorkerIdx = FirstW, LastW do
					OutTexBytes[WorkerIdx] += TEXTURED_STRIDE
				end
			else
				buffer.writeu16(TTags, TagOff, 0)
			end
		end
		TCursor += TCount
	end

	for WorkerIdx = 1, WorkerCount do
		WriteUntexOff[WorkerIdx], WriteTexOff[WorkerIdx] = 0, 0
		OutUntexSlices[WorkerIdx] = acquireBucketedSlice(OutUntexSlices[WorkerIdx], OutUntexBytes[WorkerIdx])
		OutTexSlices[WorkerIdx] = acquireBucketedSlice(OutTexSlices[WorkerIdx], OutTexBytes[WorkerIdx])
	end

	UCursor, TCursor = 0, 0
	for ChunkIdx = 1, ChunkCount do
		const UCount = Req.ChunkUntexCounts[ChunkIdx]
		scatterStreamWithTags(
			UCount,
			Req.ChunkUntexTris[ChunkIdx],
			UNTEXTURED_STRIDE,
			UTags,
			UCursor,
			WriteUntexOff,
			OutUntexSlices
		)
		UCursor += UCount
		const TCount = Req.ChunkTexCounts[ChunkIdx]
		scatterStreamWithTags(
			TCount,
			Req.ChunkTexTris[ChunkIdx],
			TEXTURED_STRIDE,
			TTags,
			TCursor,
			WriteTexOff,
			OutTexSlices
		)
		TCursor += TCount
	end
end

return WorkerScatterHelper
