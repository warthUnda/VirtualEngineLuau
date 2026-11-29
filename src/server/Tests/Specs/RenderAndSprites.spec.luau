--!strict
--!native
--!optimize 2

--[=[
	@class RenderAndSpritesSpec
	TestEZ specification for dual-stream geometry staging, front-to-back culling +
	virtual plane subdivision, `32x32` tile rasterization, and parallel `QuadRenderer`.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage")

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")
const RenderFolder = SystemsFolder:WaitForChild("Render")
const RenderCore = RenderFolder:WaitForChild("Core")
const RenderController = RenderFolder:WaitForChild("Controller")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const VerticeFile = require(RenderCore:WaitForChild("VerticeFile"))
const RenderMath = require(RenderCore:WaitForChild("RenderMath"))
const EntityBvh = require(RenderCore:WaitForChild("EntityBvh"))
const ViewCulling = require(RenderCore:WaitForChild("ViewCulling"))
const TileRasterizerMath = require(RenderCore:WaitForChild("TileRasterizerMath"))
const RenderEntityStageHelper = require(RenderController:WaitForChild("RenderEntityStageHelper"))
const WorkerPartitionHelper = require(RenderController:WaitForChild("WorkerPartitionHelper"))
const TextureTable = require(RenderFolder:WaitForChild("Texture"):WaitForChild("TextureTable"))
const QuadRenderer = require(RenderFolder:WaitForChild("QuadRenderer"))
const QuadRendererHelper = require(RenderFolder:WaitForChild("QuadRendererHelper"))
const SpriteGameObject = require(SubSystemsFolder:WaitForChild("GameObject"):WaitForChild("SpriteGameObject"))

local function buildTestCameraFrame(Width: number, Height: number): RenderEntityStageHelper.CameraFrame
	const Focal, GuardX, GuardY = RenderMath.GetProjectionParameters(70, Width, Height)
	const Frame: any = {
		Pos = vector.create(0, 0, 0), Right = vector.create(1, 0, 0), Up = vector.create(0, 1, 0), Look = vector.create(0, 0, -1),
		CamColX = vector.create(1, 0, 0), CamColY = vector.create(0, 1, 0), CamColZ = vector.create(0, 0, -1),
		FocalLength = Focal, GuardBandX = GuardX, GuardBandY = GuardY,
		Width = Width, Height = Height, HalfWidth = Width * 0.5, HalfHeight = Height * 0.5,
		PlaneLeft = vector.create(1, 0, GuardX), PlaneRight = vector.create(-1, 0, GuardX),
		PlaneBottom = vector.create(0, 1, GuardY), PlaneTop = vector.create(0, -1, GuardY),
		SunVec = vector.normalize(vector.create(-0.4, 0.85, -0.35)),
		AmbR = 0.3, AmbG = 0.3, AmbB = 0.3, DirR = 0.7, DirG = 0.7, DirB = 0.7,
	}
	return Frame :: RenderEntityStageHelper.CameraFrame
end

local function createStageBuffers(Height: number, MaxTris: number)
	const Scratch: RenderEntityStageHelper.StageScratch = {
		ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
		ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
		ProjectedVertices = buffer.create((RenderConfig.MaxClipPolygonVertices * 24)),
		ClipBufferA = buffer.create((RenderConfig.MaxClipPolygonVertices * 24)),
		ClipBufferB = buffer.create((RenderConfig.MaxClipPolygonVertices * 24)),
	}
	const Out: RenderEntityStageHelper.StageOutput = {
		UntexTris = buffer.create(MaxTris * 32), UntexBounds = buffer.create(MaxTris * 4), UntexCount = 0, MaxUntex = MaxTris,
		TexTris = buffer.create(MaxTris * 64), TexBounds = buffer.create(MaxTris * 4), TexCount = 0, MaxTex = MaxTris,
		RowWorkDiff = buffer.create((Height + 1) * 4),
	}
	return Scratch, Out
end

return function()
	describe("VerticeFile & RenderEntityStageHelper", function()
		it("precomputes PlaneDist on all shape faces", function()
			for ShapeId = 0, 4 do
				const Mesh = VerticeFile.GetShapeData(ShapeId)
				expect(#Mesh.Faces > 0).to.equal(true)
				for _, Face in ipairs(Mesh.Faces) do
					expect(type(Face.PlaneDist)).to.equal("number")
				end
			end
		end)

		it("routes untextured and textured entities via Settings TextureId bits", function()
			const Storage = SettingsComponent.CreateStorage(8)
			const Id1 = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(Id1, Storage)
			ComponentLibrary.SetShapeId(VerticeFile.ShapeToId.Cube, Id1, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(-3, 0, -12), Id1, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(4, 4, 4), Id1, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), Id1, Storage)
			ComponentLibrary.AddVisualComponent(220, 80, 60, Id1, Storage)

			const StudsId = TextureTable.TranslateNameToId("studs")
			const Id2 = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(Id2, Storage)
			ComponentLibrary.SetShapeId(VerticeFile.ShapeToId.Cube, Id2, Storage)
			ComponentLibrary.SetTextureId(StudsId, Id2, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(3, 0, -12), Id2, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(4, 4, 4), Id2, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), Id2, Storage)
			ComponentLibrary.AddVisualComponent(255, 255, 255, Id2, Storage)

			const Cam = buildTestCameraFrame(128, 128)
			const Scratch, Out = createStageBuffers(128, 64)
			const UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, Scratch, Out, 2)
			expect(UntexCount > 0).to.equal(true)
			expect(TexCount > 0).to.equal(true)
			expect(buffer.readu32(Out.TexTris, 52)).to.equal(StudsId)
		end)
	end)

	describe("ViewCulling front-to-back & virtual subdivision", function()
		it("sorts visible entities front-to-back and subdivides oversized Planes", function()
			const Storage = SettingsComponent.CreateStorage(16)
			for i = 1, 4 do
				const Id = SettingsComponent.AllocateEntity(Storage)
				ComponentLibrary.AddSettingsComponent(Id, Storage)
				ComponentLibrary.AddPositionComponent(Vector3.new((i - 2.5) * 3, 2, -30 + i * 5), Id, Storage)
				ComponentLibrary.AddSizeComponent(Vector3.new(2, 2, 2), Id, Storage)
				ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), Id, Storage)
				ComponentLibrary.AddVisualComponent(200, 200, 200, Id, Storage)
			end

			const PlaneId = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(PlaneId, Storage)
			ComponentLibrary.SetShapeId(VerticeFile.ShapeToId.Plane, PlaneId, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, -4, -25), PlaneId, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(60, 0.5, 60), PlaneId, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), PlaneId, Storage)
			ComponentLibrary.AddVisualComponent(90, 160, 90, PlaneId, Storage)

			const Cam = buildTestCameraFrame(128, 128)
			const BvhObj = EntityBvh.new(16)
			EntityBvh.Update(BvhObj, Storage, 5)
			const RawVisible = EntityBvh.Cull(BvhObj, Cam)
			expect(RawVisible).to.equal(5)

			const Packed, PackedCount = ViewCulling.PackFrontToBack(BvhObj, Storage, RawVisible, Cam)
			expect(PackedCount > RawVisible).to.equal(true)
			expect(-buffer.readf32(Packed.Position, 8) <= -buffer.readf32(Packed.Position, 20) + 4).to.equal(true)
		end)
	end)

	describe("WorkerPartitionHelper & TileRasterizerMath", function()
		it("preserves transparent sky clear (0) and renders textured + untextured bands with Z export", function()
			const Width, Height = 128, 128
			const Storage = SettingsComponent.CreateStorage(8)
			const StudsId = TextureTable.TranslateNameToId("studs")

			const FarId = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(FarId, Storage)
			ComponentLibrary.SetTextureId(StudsId, FarId, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, 0, -16), FarId, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(8, 8, 2), FarId, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), FarId, Storage)
			ComponentLibrary.AddVisualComponent(255, 255, 255, FarId, Storage)

			const NearId = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(NearId, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, 0, -8), NearId, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(2, 2, 2), NearId, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), NearId, Storage)
			ComponentLibrary.AddVisualComponent(255, 40, 40, NearId, Storage)

			const Cam = buildTestCameraFrame(Width, Height)
			const BvhObj = EntityBvh.new(8)
			EntityBvh.Update(BvhObj, Storage, 2)
			const Packed, PackedCount = ViewCulling.PackFrontToBack(BvhObj, Storage, EntityBvh.Cull(BvhObj, Cam), Cam)

			const Scratch, Out = createStageBuffers(Height, 64)
			const UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(Packed :: any, Cam, Scratch, Out, PackedCount)
			expect(UntexCount > 0 and TexCount > 0).to.equal(true)

			const BandStarts, BandEnds = { 0, 0 }, { 0, 0 }
			const CurMinY, CurMaxY = WorkerPartitionHelper.PartitionWorkerBands(
				Out.RowWorkDiff, buffer.create(Height * 4), buffer.create(Height), Height, 2, BandStarts, BandEnds, nil, 0, Height - 1, true
			)
			expect(CurMinY <= CurMaxY).to.equal(true)

			const PixelBuf, ZBuf = buffer.create(Width * Height * 4), buffer.create(Width * Height * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = UntexCount * 32,
				TexBuf = Out.TexTris, TexBytes = TexCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(),
				TextureWidth = RenderConfig.TextureSize, TextureHeight = RenderConfig.TextureSize,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = PixelBuf, BandZBuf = ZBuf, BandStartY = 0, BandEndY = Height - 1,
			})

			expect(buffer.readu32(PixelBuf, 0)).to.equal(0)
			const CenterOff = ((Height // 2) * Width + (Width // 2)) * 4
			expect(bit32.rshift(buffer.readu32(PixelBuf, CenterOff), 24)).to.equal(255)
			expect(buffer.readf32(ZBuf, CenterOff) > 0.1).to.equal(true)
		end)
	end)

	describe("Parallel QuadRenderer staging and band rasterization", function()
		it("stages sprites to flat buffer and depth-tests sprites across worker Y-bands", function()
			const Width, Height = 64, 64
			const Cam = buildTestCameraFrame(Width, Height)
			const FrontSprite = SpriteGameObject.new({
				Position = Vector3.new(0, 0, -5), Size = Vector3.new(4, 4, 1),
				TextureName = "studs", Color = Color3.fromRGB(50, 255, 80),
			})
			const OccludedSprite = SpriteGameObject.new({
				Position = Vector3.new(0, 0, -20), Size = Vector3.new(4, 4, 1),
				TextureName = "studs", Color = Color3.fromRGB(255, 20, 20),
			})

			const MockRenderer: any = {
				Width = Width, Height = Height, ActiveFrameWidth = Width, ActiveFrameHeight = Height,
				CurrentFrame = 1, FrameInFlight = false, CameraFrame = Cam,
			}
			const QRenderer = QuadRenderer.New()
			const SpriteSlice, SpriteCount = QRenderer:StageSpritesToBuffer(
				MockRenderer, buffer.create((Height + 1) * 4), { FrontSprite, OccludedSprite }
			)
			expect(SpriteCount).to.equal(2)
			expect(QuadRendererHelper.HasBandOverlap(SpriteSlice, SpriteCount, 16, 47)).to.equal(true)
			expect(QuadRendererHelper.HasBandOverlap(SpriteSlice, SpriteCount, 0, 2)).to.equal(false)

			const BandStartY, BandEndY = 16, 47
			const BandBytes = (BandEndY - BandStartY + 1) * Width * 4
			const BandPixels, BandZ = buffer.create(BandBytes), buffer.create(BandBytes)
			const WallInvZ = 1 / 10
			for Off = 0, BandBytes - 4, 4 do
				buffer.writef32(BandZ, Off, WallInvZ)
				buffer.writeu32(BandPixels, Off, 0xFF111111)
			end

			QuadRendererHelper.RasterizeSpriteBand(
				BandPixels, BandZ, Width, BandStartY, BandEndY,
				SpriteSlice, SpriteCount, TextureTable.GetAllCachedBuffers(), RenderConfig.TextureSize
			)

			const CenterOff = (((Height // 2) - BandStartY) * Width + (Width // 2)) * 4
			const DrawnPixel = buffer.readu32(BandPixels, CenterOff)
			expect(bit32.band(bit32.rshift(DrawnPixel, 8), 0xFF) > bit32.band(DrawnPixel, 0xFF)).to.equal(true)
			expect(buffer.readf32(BandZ, CenterOff) > WallInvZ).to.equal(true)
		end)
	end)
end
