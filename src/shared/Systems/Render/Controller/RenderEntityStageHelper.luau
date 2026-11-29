--!strict
--!native
--!optimize 2

--[=[
	@class RenderEntityStageHelper
	Transforms ECS entity slices into dual-stream (`32B` untextured / `64B` textured)
	screen-space triangles with `RenderCubeStageHelper` fast-path and `Night` RGB lighting.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const RenderMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("RenderMath"))
const RenderCubeStageHelper = require(script.Parent:WaitForChild("RenderCubeStageHelper"))
const RenderEmitHelper = require(script.Parent:WaitForChild("RenderEmitHelper"))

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
const MAX_TEXTURE_TILE_REPEAT = (RenderConfig.MaxTextureTileRepeat or 8) :: number
const DEFAULT_SUN_VEC = vector.create(RenderConfig.SunDirection.X, RenderConfig.SunDirection.Y, RenderConfig.SunDirection.Z)

export type CameraFrame = RenderMath.CameraFrame

type LitCameraFrame = CameraFrame & {
	SunVec: vector?,
	AmbR: number?, AmbG: number?, AmbB: number?,
	DirR: number?, DirG: number?, DirB: number?,
}

export type EntitySlice = {
	Count: number,
	PosBuf: buffer,
	SizeBuf: buffer,
	DirBuf: buffer,
	VisBuf: buffer,
	PropBuf: buffer,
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

const DefaultProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12) :: buffer
const DefaultEntitySlice: EntitySlice = {
	Count = 0,
	PosBuf = buffer.create(0),
	SizeBuf = buffer.create(0),
	DirBuf = buffer.create(0),
	VisBuf = buffer.create(0),
	PropBuf = buffer.create(0),
}

const CubeCallbacks = {
	PackLitColor = RenderEmitHelper.PackLitColor,
	EmitProjectedQuad = RenderEmitHelper.EmitProjectedQuad,
	SubmitClippedFace = RenderEmitHelper.SubmitClippedFace,
}

local RenderEntityStageHelper = {
	SubmitClippedFace = RenderEmitHelper.SubmitClippedFace,
	PackLitColor = RenderEmitHelper.PackLitColor,
}

function RenderEntityStageHelper.StageEntitySlice(
	Slice: EntitySlice, Cam: CameraFrame, Scratch: StageScratch, Out: StageOutput
): (number, number)
	Out.UntexCount, Out.TexCount = 0, 0
	const EntityCount = Slice.Count
	if EntityCount <= 0 then return 0, 0 end

	const Lit = Cam :: LitCameraFrame
	const SunVec = Lit.SunVec or DEFAULT_SUN_VEC
	RenderEmitHelper.SetLightColors(
		Lit.AmbR or AMBIENT_LIGHT, Lit.AmbG or AMBIENT_LIGHT, Lit.AmbB or AMBIENT_LIGHT,
		Lit.DirR or DIFFUSE_LIGHT, Lit.DirG or DIFFUSE_LIGHT, Lit.DirB or DIFFUSE_LIGHT
	)

	const PosBuf, SizeBuf, DirBuf, VisBuf, PropBuf =
		Slice.PosBuf, Slice.SizeBuf, Slice.DirBuf, Slice.VisBuf, Slice.PropBuf
	const ScreenVerts = Scratch.ScreenVertices
	const ProjShapeVerts = Scratch.ProjectedShapeVerts or DefaultProjectedShapeVerts
	const HalfW, HalfH, MaxW, MaxH = Cam.HalfWidth, Cam.HalfHeight, Cam.Width - 1, Cam.Height - 1
	const ShapeTable = VerticeFile.ShapeData
	const DefaultShape = ShapeTable[0]

	for idx = 0, EntityCount - 1 do
		const PropReg = buffer.readu32(PropBuf, idx * ECS_PROPERTIES_STRIDE) :: number
		if bit32.band(PropReg, RENDER_MASK) ~= RENDER_MASK then continue end

		const CompOff, DirOff, VisOff = idx * ECS_COMPONENT_STRIDE, idx * ECS_DIRECTION_STRIDE, idx * ECS_VISUAL_STRIDE
		const ShapeId = bit32.band(bit32.rshift(PropReg, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID) :: number
		const TextureId = bit32.band(bit32.rshift(PropReg, TEXTURE_ID_BIT_OFFSET), MAX_TEXTURE_ID) :: number
		const PartR = if TextureId == 0 then buffer.readu8(VisBuf, VisOff) else 255 :: number
		const PartG = if TextureId == 0 then buffer.readu8(VisBuf, VisOff + 1) else 255 :: number
		const PartB = if TextureId == 0 then buffer.readu8(VisBuf, VisOff + 2) else 255 :: number

		const HasTiling = TextureId > 0 and INV_TEXTURE_STUDS_PER_TILE > 0
		const TileX = if HasTiling then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT) else 1 :: number
		const TileY = if HasTiling then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff + 4) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT) else 1 :: number
		const TileZ = if HasTiling then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff + 8) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT) else 1 :: number

		if ShapeId == 0 then
			RenderCubeStageHelper.StageCubeEntity(
				PosBuf, SizeBuf, DirBuf, CompOff, DirOff,
				PartR, PartG, PartB, TextureId, TileX, TileY, TileZ,
				Cam, SunVec, Scratch, Out, CubeCallbacks
			)
			continue
		end

		const ShapeMesh = ShapeTable[ShapeId] or DefaultShape
		const IsVisible, LocalCam, HalfSize, LocalSun, AllInside = RenderMath.TransformShapeCameraVertices(
			PosBuf, DirBuf, SizeBuf, CompOff, DirOff,
			ShapeMesh.LocalVertices, ShapeMesh.VertexCount, ScreenVerts,
			Cam.Pos, Cam.Right, Cam.Up, Cam.Look, SunVec, Cam.GuardBandX, Cam.GuardBandY,
			ProjShapeVerts, Cam.FocalLength, HalfW, HalfH
		)
		if not IsVisible then continue end

		const IsTrulyUniform = (math.abs(HalfSize.x - HalfSize.y) < 1e-4 and math.abs(HalfSize.y - HalfSize.z) < 1e-4) :: boolean
		const IsAxisAligned = ShapeMesh.IsAxisAligned :: boolean
		const IsUniform = IsAxisAligned or IsTrulyUniform :: boolean
		const HasPositiveAxes = (HalfSize.x > 1e-4 and HalfSize.y > 1e-4 and HalfSize.z > 1e-4) :: boolean
		const InvHalfSize = if not IsUniform
			then vector.create(if HalfSize.x > 1e-4 then 1 / HalfSize.x else 1, if HalfSize.y > 1e-4 then 1 / HalfSize.y else 1, if HalfSize.z > 1e-4 then 1 / HalfSize.z else 1)
			else vector.zero
		const ScaledLocalCam = if (not IsUniform and HasPositiveAxes) then LocalCam * InvHalfSize else LocalCam
		const Faces = ShapeMesh.Faces

		for f = 1, #Faces do
			const Face = Faces[f]
			const FaceNormal = Face.Normal
			local FaceVisible: boolean
			if IsTrulyUniform then
				FaceVisible = vector.dot(LocalCam, FaceNormal) > Face.PlaneDist * HalfSize.x - 1e-3
			elseif IsAxisAligned then
				FaceVisible = if Face.PlaneDist == 0 then vector.dot(LocalCam, FaceNormal) > -1e-3 else vector.dot(LocalCam - Face.PointOnFace * HalfSize, FaceNormal) > -1e-3
			elseif HasPositiveAxes then
				FaceVisible = vector.dot(ScaledLocalCam, FaceNormal) > Face.PlaneDist - 1e-3
			else
				FaceVisible = vector.dot(LocalCam - Face.PointOnFace * HalfSize, FaceNormal * InvHalfSize) > -1e-3
			end
			if not FaceVisible then continue end

			const UnitNormal = if IsUniform then FaceNormal else vector.normalize(FaceNormal * InvHalfSize)
			const PackedColor = RenderEmitHelper.PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, vector.dot(UnitNormal, LocalSun)))
			const ScaleU = if Face.UAxisIndex == 1 then TileX elseif Face.UAxisIndex == 2 then TileY else TileZ :: number
			const ScaleV = if Face.VAxisIndex == 1 then TileX elseif Face.VAxisIndex == 2 then TileY else TileZ :: number

			local O0, O1, O2, O3 = Face.V0ByteOffset, Face.V1ByteOffset, Face.V2ByteOffset, Face.V3ByteOffset
			if O3 >= 0 then O1, O3 = O3, O1 else O1, O2 = O2, O1 end

			if AllInside then
				const X0, Y0, IZ0 = buffer.readf32(ProjShapeVerts, O0), buffer.readf32(ProjShapeVerts, O0 + 4), buffer.readf32(ProjShapeVerts, O0 + 8)
				const X1, Y1, IZ1 = buffer.readf32(ProjShapeVerts, O1), buffer.readf32(ProjShapeVerts, O1 + 4), buffer.readf32(ProjShapeVerts, O1 + 8)
				const X2, Y2, IZ2 = buffer.readf32(ProjShapeVerts, O2), buffer.readf32(ProjShapeVerts, O2 + 4), buffer.readf32(ProjShapeVerts, O2 + 8)
				if O3 >= 0 then
					RenderEmitHelper.EmitProjectedQuad(
						Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2,
						buffer.readf32(ProjShapeVerts, O3), buffer.readf32(ProjShapeVerts, O3 + 4), buffer.readf32(ProjShapeVerts, O3 + 8),
						ScaleU, ScaleV, PackedColor, TextureId
					)
				elseif TextureId == 0 then
					RenderEmitHelper.EmitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, PackedColor)
				else
					RenderEmitHelper.EmitTexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X1, Y1, IZ1, 0, 0, X2, Y2, IZ2, ScaleU, ScaleV, PackedColor, TextureId)
				end
			else
				RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, O0, O1, O2, O3, ScaleU, ScaleV, PackedColor, TextureId)
			end
		end
	end
	return Out.UntexCount, Out.TexCount
end

function RenderEntityStageHelper.StageEntitiesDual(
	Storage: EcsTypes.EcsStorageTable,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput,
	EntityCountOverride: number?
): (number, number)
	const MaxSlots = buffer.len(Storage.Settings) // ECS_PROPERTIES_STRIDE :: number
	const EntityCount = if EntityCountOverride ~= nil then math.clamp(EntityCountOverride, 0, MaxSlots) else MaxSlots :: number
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
