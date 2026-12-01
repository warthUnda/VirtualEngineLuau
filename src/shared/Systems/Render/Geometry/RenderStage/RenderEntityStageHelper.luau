--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const VerticeFile = require(script.Parent.Parent:WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const RenderMath = require(script.Parent.Parent:WaitForChild("RenderMath"))
const RenderCubeStageHelper = require(script.Parent:WaitForChild("RenderCubeStageHelper"))
const RenderShapeStageHelper = require(script.Parent:WaitForChild("RenderShapeStageHelper"))
const RenderEmitHelper = require(script.Parent:WaitForChild("RenderEmitHelper"))

-- Settings --
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const ECS_COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const ECS_DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const ECS_VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const ECS_PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const TEXTURE_STUDS_PER_TILE = RenderConfig.TextureStudsPerTile :: number
const INV_TEXTURE_STUDS_PER_TILE = if TEXTURE_STUDS_PER_TILE > 0 then 1 / TEXTURE_STUDS_PER_TILE else 0 :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_BIT_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const TEXTURE_ID_BIT_OFFSET = SettingsComponent.TextureIdBitOffset :: number
const MAX_TEXTURE_ID = SettingsComponent.MaxTextureId :: number
const MAX_TEXTURE_TILE_REPEAT = RenderConfig.MaxTextureTileRepeat :: number
const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number
const DEFAULT_SUN_VEC =
	vector.create(RenderConfig.SunDirection.X, RenderConfig.SunDirection.Y, RenderConfig.SunDirection.Z)

export type CameraFrame = RenderMath.CameraFrame

type LitCameraFrame = CameraFrame & {
	SunVec: vector?, AmbR: number?, AmbG: number?, AmbB: number?, DirR: number?, DirG: number?, DirB: number?,
}

export type EntitySlice = {
	Count: number, PosBuf: buffer, SizeBuf: buffer, DirBuf: buffer, VisBuf: buffer, PropBuf: buffer,
}

export type StageScratch = RenderMath.ClipScratch & {
	ProjectedShapeVerts: buffer,
}

export type StageOutput = {
	UntexTris: buffer,
	UntexBounds: buffer,
	UntexCount: number,
	MaxUntex: number,
	TexTris: buffer,
	TexBounds: buffer,
	TexCount: number,
	MaxTex: number,
	RowWorkDiff: buffer,
}

-- Variables --
const DefaultProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12) :: buffer
const DefaultEntitySlice: EntitySlice = {
	Count = 0,
	PosBuf = buffer.create(0),
	SizeBuf = buffer.create(0),
	DirBuf = buffer.create(0),
	VisBuf = buffer.create(0),
	PropBuf = buffer.create(0),
}
const ShapeTable = VerticeFile.ShapeData
const DefaultShape = ShapeTable[0]

local RenderEntityStageHelper = {
	SubmitClippedFace = RenderEmitHelper.SubmitClippedFace,
	PackLitColor = RenderEmitHelper.PackLitColor,
}

-- Functions --

local function syncLightState(Cam: CameraFrame): vector
	const Lit = Cam :: LitCameraFrame
	const SunVec = Lit.SunVec or DEFAULT_SUN_VEC
	RenderEmitHelper.SetLightColors(
		Lit.AmbR or AMBIENT_LIGHT,
		Lit.AmbG or AMBIENT_LIGHT,
		Lit.AmbB or AMBIENT_LIGHT,
		Lit.DirR or DIFFUSE_LIGHT,
		Lit.DirG or DIFFUSE_LIGHT,
		Lit.DirB or DIFFUSE_LIGHT
	)
	RenderEmitHelper.SyncIdentityCubeLight(SunVec)
	return SunVec
end

local function stageOneEntity(
	PosBuf: buffer,
	SizeBuf: buffer,
	DirBuf: buffer,
	VisBuf: buffer,
	CompOff: number,
	DirOff: number,
	VisOff: number,
	PropReg: number,
	Cam: CameraFrame,
	SunVec: vector,
	Scratch: StageScratch,
	ProjShapeVerts: buffer,
	Out: StageOutput
)
	if bit32.band(PropReg, RENDER_MASK) ~= RENDER_MASK then
		return
	end
	const ShapeId = bit32.band(bit32.rshift(PropReg, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID) :: number
	const TextureId = bit32.band(bit32.rshift(PropReg, TEXTURE_ID_BIT_OFFSET), MAX_TEXTURE_ID) :: number
	const PartR = if TextureId == 0 then buffer.readu8(VisBuf, VisOff) else 255 :: number
	const PartG = if TextureId == 0 then buffer.readu8(VisBuf, VisOff + 1) else 255 :: number
	const PartB = if TextureId == 0 then buffer.readu8(VisBuf, VisOff + 2) else 255 :: number

	const HasTiling = (TextureId > 0 and INV_TEXTURE_STUDS_PER_TILE > 0) :: boolean
	const TileX = if HasTiling
		then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT)
		else 1 :: number
	const TileY = if HasTiling
		then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff + 4) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT)
		else 1 :: number
	const TileZ = if HasTiling
		then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff + 8) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT)
		else 1 :: number

	if ShapeId == 0 then
		RenderCubeStageHelper.StageCubeEntity(
			PosBuf, SizeBuf, DirBuf, CompOff, DirOff,
			PartR, PartG, PartB, TextureId, TileX, TileY, TileZ, Cam, SunVec, Scratch, Out, nil
		)
	else
		RenderShapeStageHelper.StageShapeEntity(
			ShapeTable[ShapeId] or DefaultShape,
			PosBuf, SizeBuf, DirBuf, CompOff, DirOff,
			PartR, PartG, PartB, TextureId, TileX, TileY, TileZ, Cam, SunVec, Scratch, ProjShapeVerts, Out
		)
	end
end

--[=[
	Stages a contiguous `EntitySlice` into `Out` (`UntexTris` + `TexTris`).
]=]
function RenderEntityStageHelper.StageEntitySlice(
	Slice: EntitySlice,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput
): (number, number)
	Out.UntexCount, Out.TexCount = 0, 0
	const EntityCount = Slice.Count :: number
	if EntityCount <= 0 then
		return 0, 0
	end
	const SunVec = syncLightState(Cam)
	const PosBuf, SizeBuf, DirBuf, VisBuf, PropBuf =
		Slice.PosBuf, Slice.SizeBuf, Slice.DirBuf, Slice.VisBuf, Slice.PropBuf
	const ProjShapeVerts = Scratch.ProjectedShapeVerts or DefaultProjectedShapeVerts

	for Idx = 0, EntityCount - 1 do
		stageOneEntity(
			PosBuf,
			SizeBuf,
			DirBuf,
			VisBuf,
			Idx * ECS_COMPONENT_STRIDE,
			Idx * ECS_DIRECTION_STRIDE,
			Idx * ECS_VISUAL_STRIDE,
			buffer.readu32(PropBuf, Idx * ECS_PROPERTIES_STRIDE),
			Cam,
			SunVec,
			Scratch,
			ProjShapeVerts,
			Out
		)
	end
	return Out.UntexCount, Out.TexCount
end

--[=[
	Stages sorted front-to-back entity keys (`SortedIds` + `SubScratch`) directly from `Storage` without `Obj.Packed` copies.
]=]
function RenderEntityStageHelper.StageIndexedEntities(
	Storage: EcsTypes.EcsStorageTable,
	SortedIds: buffer,
	Count: number,
	SubScratch: any?,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput
): (number, number)
	Out.UntexCount, Out.TexCount = 0, 0
	if Count <= 0 then
		return 0, 0
	end
	const SunVec = syncLightState(Cam)
	const SrcPos, SrcSize, SrcDir, SrcVis, SrcSet =
		Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings
	const ProjShapeVerts = Scratch.ProjectedShapeVerts or DefaultProjectedShapeVerts
	const SubPos: buffer? = if SubScratch then SubScratch.SubPositions else nil
	const SubSize: buffer? = if SubScratch then SubScratch.SubSizes else nil
	const SubParents: buffer? = if SubScratch then SubScratch.SubParentIdxs else nil

	for Slot = 0, Count - 1 do
		const Key = buffer.readu32(SortedIds, Slot * 4) :: number
		if SubParents ~= nil and SubPos ~= nil and SubSize ~= nil and bit32.btest(Key, VIRTUAL_SUB_BIT) then
			const SubIdx = bit32.band(Key, SUB_INDEX_MASK) - 1 :: number
			const ParentIdx = buffer.readu32(SubParents, SubIdx * 4) :: number
			stageOneEntity(
				SubPos,
				SubSize,
				SrcDir,
				SrcVis,
				SubIdx * ECS_COMPONENT_STRIDE,
				ParentIdx * ECS_DIRECTION_STRIDE,
				ParentIdx * ECS_VISUAL_STRIDE,
				buffer.readu32(SrcSet, ParentIdx * ECS_PROPERTIES_STRIDE),
				Cam,
				SunVec,
				Scratch,
				ProjShapeVerts,
				Out
			)
		else
			stageOneEntity(
				SrcPos,
				SrcSize,
				SrcDir,
				SrcVis,
				Key * ECS_COMPONENT_STRIDE,
				Key * ECS_DIRECTION_STRIDE,
				Key * ECS_VISUAL_STRIDE,
				buffer.readu32(SrcSet, Key * ECS_PROPERTIES_STRIDE),
				Cam,
				SunVec,
				Scratch,
				ProjShapeVerts,
				Out
			)
		end
	end
	return Out.UntexCount, Out.TexCount
end

--[=[
	Stages `[1 .. EntityCountOverride]` linearly from `Storage` into `Out`.
]=]
function RenderEntityStageHelper.StageEntitiesDual(
	Storage: EcsTypes.EcsStorageTable,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput,
	EntityCountOverride: number?
): (number, number)
	const MaxSlots = buffer.len(Storage.Settings) // ECS_PROPERTIES_STRIDE :: number
	const EntityCount = if EntityCountOverride ~= nil
		then math.clamp(EntityCountOverride, 0, MaxSlots)
		else MaxSlots :: number
	if EntityCount <= 0 then
		Out.UntexCount, Out.TexCount = 0, 0
		return 0, 0
	end
	DefaultEntitySlice.Count = EntityCount
	DefaultEntitySlice.PosBuf, DefaultEntitySlice.SizeBuf = Storage.Position, Storage.Size
	DefaultEntitySlice.DirBuf, DefaultEntitySlice.VisBuf, DefaultEntitySlice.PropBuf =
		Storage.Direction, Storage.Visual, Storage.Settings
	return RenderEntityStageHelper.StageEntitySlice(DefaultEntitySlice, Cam, Scratch, Out)
end

return RenderEntityStageHelper
