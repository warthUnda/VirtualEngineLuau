--!strict
--!optimize 2

--[=[
	@class ShadowsWorldHelper
	Compact world-space shadow polygon serializer and current-frame projector.
	Packs sharded worker-baked shadow polygons into a resolution- and camera-independent
	byte stream so `RenderPrepWorker` can project them with the exact active camera.
]=]

-- Libraries --
const RenderEmitHelper =
	require(script.Parent.Parent:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
const StageHelper =
	require(script.Parent.Parent:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const ShadowsHullHelper = require(script.Parent:WaitForChild("ShadowsHullHelper"))
const PrecomputeHelper = require(script.Parent:WaitForChild("ShadowsPrecomputeHelper"))
const ShadowsMath = require(script.Parent:WaitForChild("ShadowsMath"))

-- Configs --
const WORLD_POLY_HEADER_BYTES = 36 :: number
const MAX_SLOT_VERTS = ShadowsHullHelper.MaxSlotVerts :: number
const INITIAL_PACK_CAPACITY = 4096 :: number

type Slot = PrecomputeHelper.Slot

-- Buffers
const ProjectPtsBuf = buffer.create(MAX_SLOT_VERTS * 8) :: buffer

-- Tables --
const ProjectSlot = PrecomputeHelper.NewSlot()
local ShadowsWorldHelper = {}

-- Functions --
-- ============================================================================
-- 1. WORLD-SPACE SHADOW POLYGON PACKING & PROJECTION
-- ============================================================================

--[=[
	Appends a single baked world-space receiver shadow polygon to `DstBuf`,
	growing the buffer on demand and returning `(DstBuf, NextWriteOff)`.
	@param DstBuf buffer -- Destination packed world-space shadow buffer.
	@param WriteOff number -- Current write byte cursor in `DstBuf`.
	@param S Slot -- Baked receiver slot descriptor with plane equation and bounding sphere.
	@param Pts buffer -- Contiguous `(X, Z)` `f32` vertex buffer.
	@param Count number -- Number of vertices in `Pts`.
	@param Illum number -- Darkened shadow scalar illumination factor.
	@return (buffer, number) -- `(DstBuf, NextWriteOff)`.
]=]
function ShadowsWorldHelper.AppendPolygon(
	DstBuf: buffer,
	WriteOff: number,
	S: Slot,
	Pts: buffer,
	Count: number,
	Illum: number
): (buffer, number)
	if Count < 3 or Count > MAX_SLOT_VERTS then
		return DstBuf, WriteOff
	end
	const RecordBytes = (WORLD_POLY_HEADER_BYTES + Count * 8) :: number
	local OutBuf = DstBuf :: buffer
	const CurCap = buffer.len(OutBuf) :: number
	if WriteOff + RecordBytes > CurCap then
		const NextCap = math.max(WriteOff + RecordBytes, math.max(INITIAL_PACK_CAPACITY, CurCap * 2)) :: number
		const Grown = buffer.create(NextCap)
		if WriteOff > 0 then
			buffer.copy(Grown, 0, OutBuf, 0, WriteOff)
		end
		OutBuf = Grown
	end
	const PackedColor = RenderEmitHelper.PackLitColor(S.ColR, S.ColG, S.ColB, Illum) :: number
	buffer.writef32(OutBuf, WriteOff, S.PlaneA)
	buffer.writef32(OutBuf, WriteOff + 4, S.PlaneBX)
	buffer.writef32(OutBuf, WriteOff + 8, S.PlaneBZ)
	buffer.writef32(OutBuf, WriteOff + 12, S.BoundX)
	buffer.writef32(OutBuf, WriteOff + 16, S.BoundY)
	buffer.writef32(OutBuf, WriteOff + 20, S.BoundZ)
	buffer.writef32(OutBuf, WriteOff + 24, S.BoundRadius)
	buffer.writeu32(OutBuf, WriteOff + 28, PackedColor)
	buffer.writeu32(OutBuf, WriteOff + 32, Count)
	buffer.copy(OutBuf, WriteOff + WORLD_POLY_HEADER_BYTES, Pts, 0, Count * 8)
	return OutBuf, WriteOff + RecordBytes
end

--[=[
	Projects a packed world-space shadow polygon buffer into screen-space triangles in `Out`
	using the exact active `Cam` and viewport dimensions.
	@param PackedBuf buffer -- Packed world-space shadow polygon stream.
	@param ByteLen number -- Active byte length inside `PackedBuf`.
	@param Cam StageHelper.CameraFrame -- Active current-frame camera.
	@param Scratch StageHelper.StageScratch -- Reusable stage scratch buffers.
	@param Out StageHelper.StageOutput -- Target untextured triangle stream.
]=]
function ShadowsWorldHelper.ProjectPolygons(
	PackedBuf: buffer,
	ByteLen: number,
	Cam: StageHelper.CameraFrame,
	Scratch: StageHelper.StageScratch,
	Out: StageHelper.StageOutput
)
	const Limit = math.min(ByteLen, buffer.len(PackedBuf)) :: number
	local ReadOff = 0 :: number
	while ReadOff + WORLD_POLY_HEADER_BYTES <= Limit do
		const Count = buffer.readu32(PackedBuf, ReadOff + 32) :: number
		const PolyBytes = (Count * 8) :: number
		if Count < 3 or Count > MAX_SLOT_VERTS or ReadOff + WORLD_POLY_HEADER_BYTES + PolyBytes > Limit then
			break
		end
		ProjectSlot.PlaneA = buffer.readf32(PackedBuf, ReadOff)
		ProjectSlot.PlaneBX = buffer.readf32(PackedBuf, ReadOff + 4)
		ProjectSlot.PlaneBZ = buffer.readf32(PackedBuf, ReadOff + 8)
		ProjectSlot.BoundX = buffer.readf32(PackedBuf, ReadOff + 12)
		ProjectSlot.BoundY = buffer.readf32(PackedBuf, ReadOff + 16)
		ProjectSlot.BoundZ = buffer.readf32(PackedBuf, ReadOff + 20)
		ProjectSlot.BoundRadius = buffer.readf32(PackedBuf, ReadOff + 24)
		const PackedColor = buffer.readu32(PackedBuf, ReadOff + 28) :: number
		buffer.copy(ProjectPtsBuf, 0, PackedBuf, ReadOff + WORLD_POLY_HEADER_BYTES, PolyBytes)
		ShadowsMath.EmitShadowPolygon(ProjectSlot, ProjectPtsBuf, Count, Cam, Scratch, Out, PackedColor)
		ReadOff += WORLD_POLY_HEADER_BYTES + PolyBytes
	end
end

return ShadowsWorldHelper
