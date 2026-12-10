--!strict
--!optimize 2

--[=[
	@class RenderAndSpritesSpec
	TestEZ specification for dual-stream geometry staging, front-to-back culling +
	virtual plane subdivision, `32x32` tile rasterization, and parallel `QuadRenderer`.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SharedRenderFolder = SystemsFolder:WaitForChild("Render")
const SharedRenderCulling = SharedRenderFolder:WaitForChild("Culling")
const SharedRenderVertice = SharedRenderFolder:WaitForChild("Geometry"):WaitForChild("Vertice")
const ClientFolder = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("Client")
const RenderFolder = ClientFolder:WaitForChild("Systems"):WaitForChild("Render")
const RenderGeometry = RenderFolder:WaitForChild("Geometry")
const RenderRasterizer = RenderFolder:WaitForChild("Rasterizer")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const VerticeFile = require(SharedRenderVertice:WaitForChild("VerticeFile"))
const RenderMath = require(RenderGeometry:WaitForChild("RenderMath"))
const EntityBvh = require(SharedRenderCulling:WaitForChild("EntityBvh"))
const ViewCulling = require(SharedRenderCulling:WaitForChild("ViewCulling"))
const TileRasterizerMath = require(RenderRasterizer:WaitForChild("TileRasterizerMath"))
const RenderEntityStageHelper = require(RenderGeometry:WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const WorkerPartitionHelper = require(RenderRasterizer:WaitForChild("WorkerPartitionHelper"))
const TextureTable = require(SharedRenderFolder:WaitForChild("Texture"):WaitForChild("TextureTable"))
const QuadRenderer = require(RenderFolder:WaitForChild("QuadRenderer"))
const QuadRendererHelper = require(RenderFolder:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))
const Shadows = require(RenderFolder:WaitForChild("Shadows"))
const RenderingRep = require(SharedRenderFolder:WaitForChild("RenderingRep"))
const SpriteGameObject =
	require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("GameObject"):WaitForChild("SpriteGameObject"))

-- Local Functions --
local function BuildTestCameraFrame(Width: number, Height: number): RenderEntityStageHelper.CameraFrame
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

local function CreateStageBuffers(Height: number, MaxTris: number)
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

-- Functions --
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

		it("exposes procedural mesh and face builders through VerticeFileHelper", function()
			const HelperModule = SharedRenderVertice:FindFirstChild("VerticeFileHelper") :: ModuleScript?
			expect(HelperModule ~= nil).to.equal(true)
			if not HelperModule then
				return
			end

			const VerticeFileHelper = require(HelperModule)
			const TestVerts = {
				vector.create(0, 0, 0),
				vector.create(1, 0, 0),
				vector.create(0, 1, 0),
			}
			const Face = VerticeFileHelper.CreateFace(TestVerts, 1, 2, 3, nil, vector.create(0, 0, 1))
			expect(Face.Normal).to.equal(vector.create(0, 0, 1))
			expect(Face.V3ByteOffset).to.equal(-1)

			expect(VerticeFileHelper.BuildSphereMesh().ShapeId).to.equal(1)
			expect(VerticeFileHelper.BuildCylinderMesh().ShapeId).to.equal(2)
			expect(VerticeFileHelper.BuildTriangleMesh().ShapeId).to.equal(3)
			expect(VerticeFileHelper.BuildPlaneMesh().ShapeId).to.equal(4)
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

			const Cam = BuildTestCameraFrame(128, 128)
			const Scratch, Out = CreateStageBuffers(128, 64)
			const UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, Scratch, Out, 2)
			expect(UntexCount > 0).to.equal(true)
			expect(TexCount > 0).to.equal(true)
			expect(buffer.readu32(Out.TexTris, 52)).to.equal(StudsId)
		end)

		it("syncs CameraFrame unconditionally without caching camera or projection fields", function()
			const State: any = {
				CameraFrame = BuildTestCameraFrame(64, 64),
			}
			const CamCf = CFrame.new(1, 2, 3)
			RenderMath.SyncCameraFrame(State, CamCf, 70, 128, 96)
			expect(State.CachedCameraCFrame).to.equal(nil)
			expect(State.CachedCameraFOV).to.equal(nil)
			expect(State.CachedProjWidth).to.equal(nil)
			expect(State.CachedProjHeight).to.equal(nil)
			expect(State.CameraFrame.Pos).to.equal(vector.create(1, 2, 3))
			expect(State.CameraFrame.Width).to.equal(128)
			expect(State.CameraFrame.Height).to.equal(96)
			const ExpectedFocal: number = RenderMath.GetProjectionParameters(70, 128, 96)
			expect(math.abs(State.CameraFrame.FocalLength - ExpectedFocal) < 1e-4).to.equal(true)

			State.CameraFrame.Pos = vector.zero
			State.CameraFrame.FocalLength = 0
			RenderMath.SyncCameraFrame(State, CamCf, 70, 128, 96)
			expect(State.CameraFrame.Pos).to.equal(vector.create(1, 2, 3))
			expect(math.abs(State.CameraFrame.FocalLength - ExpectedFocal) < 1e-4).to.equal(true)
		end)

		it("computes outcodes and clips 12B XYZ / 24B XYZUV polygons via PolygonMath", function()
			const PolygonMathModule = RenderGeometry:WaitForChild("Polygon"):FindFirstChild("PolygonMath") :: ModuleScript?
			expect(PolygonMathModule ~= nil).to.equal(true)
			if not PolygonMathModule then
				return
			end

			const PolygonMath = require(PolygonMathModule)
			expect(PolygonMath.ComputeOutcode(0, 0, 5, 1.2, 1.2)).to.equal(0)
			expect(bit32.btest(PolygonMath.ComputeOutcode(0, 0, 0.01, 1.2, 1.2), 1)).to.equal(true)
			expect(bit32.btest(PolygonMath.ComputeOutcode(-10, 0, 5, 1.2, 1.2), 4)).to.equal(true)

			const InXYZ, OutXYZ = buffer.create(48), buffer.create(96)
			buffer.writef32(InXYZ, 0, 0); buffer.writef32(InXYZ, 4, 0); buffer.writef32(InXYZ, 8, 0)
			buffer.writef32(InXYZ, 12, 2); buffer.writef32(InXYZ, 16, 0); buffer.writef32(InXYZ, 20, 4)
			buffer.writef32(InXYZ, 24, -2); buffer.writef32(InXYZ, 28, 0); buffer.writef32(InXYZ, 32, 4)
			const ClippedXYZ = PolygonMath.ClipPlaneXYZ(InXYZ, 3, OutXYZ, 1, 1) :: number
			expect(ClippedXYZ).to.equal(4)
			expect(math.abs(buffer.readf32(OutXYZ, 8) - 1) < 1e-4).to.equal(true)

			const InUV, OutUV = buffer.create(96), buffer.create(192)
			buffer.writef32(InUV, 0, 0); buffer.writef32(InUV, 4, 0); buffer.writef32(InUV, 8, 0)
			buffer.writef32(InUV, 12, 0); buffer.writef32(InUV, 16, 0)
			buffer.writef32(InUV, 24, 2); buffer.writef32(InUV, 28, 0); buffer.writef32(InUV, 32, 4)
			buffer.writef32(InUV, 36, 1); buffer.writef32(InUV, 40, 0)
			buffer.writef32(InUV, 48, -2); buffer.writef32(InUV, 52, 0); buffer.writef32(InUV, 56, 4)
			buffer.writef32(InUV, 60, 0); buffer.writef32(InUV, 64, 1)
			const ClippedUV = PolygonMath.ClipPlaneXYZUV(InUV, 3, OutUV, 1, 1) :: number
			expect(ClippedUV).to.equal(4)
			expect(math.abs(buffer.readf32(OutUV, 8) - 1) < 1e-4).to.equal(true)
			expect(math.abs(buffer.readf32(OutUV, 16) - 0.25) < 1e-4).to.equal(true)
			expect(math.abs(buffer.readf32(OutUV, 36) - 0.25) < 1e-4).to.equal(true)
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

			const Cam = BuildTestCameraFrame(128, 128)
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

			const Cam = BuildTestCameraFrame(Width, Height)
			const BvhObj = EntityBvh.new(8)
			EntityBvh.Update(BvhObj, Storage, 2)
			const Packed, PackedCount = ViewCulling.PackFrontToBack(BvhObj, Storage, EntityBvh.Cull(BvhObj, Cam), Cam)

			const Scratch, Out = CreateStageBuffers(Height, 64)
			const UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(Packed :: any, Cam, Scratch, Out, PackedCount)
			expect(UntexCount > 0 and TexCount > 0).to.equal(true)

			const BandStarts, BandEnds = { 0, 0 }, { 0, 0 }
			const CurMinY, CurMaxY = WorkerPartitionHelper.PartitionWorkerBands(
				Out.RowWorkDiff, buffer.create(Height * 4), buffer.create(Height), Height, 2, BandStarts, BandEnds, nil, 0, Height - 1, true
			)
			expect(CurMinY <= CurMaxY).to.equal(true)

			const PackedHeight = Height // 2
			const PixelBuf, ZBuf = buffer.create(Width * PackedHeight * 4), buffer.create(Width * PackedHeight * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = UntexCount * 32,
				TexBuf = Out.TexTris, TexBytes = TexCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(),
				TextureWidth = RenderConfig.TextureSize, TextureHeight = RenderConfig.TextureSize,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = PixelBuf, BandZBuf = ZBuf, BandStartY = 0, BandEndY = Height - 1,
			})

			expect(buffer.readu32(PixelBuf, 0)).to.equal(0)
			const CenterOff = ((PackedHeight // 2) * Width + (Width // 2)) * 4
			expect(bit32.rshift(buffer.readu32(PixelBuf, CenterOff), 24)).to.equal(255)
			expect(buffer.readf32(ZBuf, CenterOff) > 0.1).to.equal(true)
		end)
	end)

	describe("Parallel QuadRenderer staging and band rasterization", function()
		it("stages sprites to flat buffer and depth-tests sprites across worker Y-bands", function()
			const Width, Height = 64, 64
			const Cam = BuildTestCameraFrame(Width, Height)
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
			const PackedBandRows = ((BandEndY - 1) // 2) - (BandStartY // 2) + 1
			const BandBytes = PackedBandRows * Width * 4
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

			const CenterOddRow = bit32.rshift(bit32.bor(Height // 2, 1) - bit32.bor(BandStartY, 1), 1)
			const CenterOff = (CenterOddRow * Width + (Width // 2)) * 4
			const DrawnPixel = buffer.readu32(BandPixels, CenterOff)
			expect(bit32.band(bit32.rshift(DrawnPixel, 8), 0xFF) > bit32.band(DrawnPixel, 0xFF)).to.equal(true)
			expect(buffer.readf32(BandZ, CenterOff) > WallInvZ).to.equal(true)
		end)
	end)

	describe("Precomputed Time-of-Day Shadows & RenderingRep Ambassador", function()
		it("precomputes time-of-day shadow bins and updates moved parts via Shadows.Rebuild", function()
			Shadows.Clear()
			const Storage = SettingsComponent.CreateStorage(8)
			const GroundId = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(GroundId, Storage)
			ComponentLibrary.SetShapeId(VerticeFile.ShapeToId.Cube, GroundId, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, -4, -12), GroundId, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(40, 2, 40), GroundId, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), GroundId, Storage)
			ComponentLibrary.AddVisualComponent(120, 180, 120, GroundId, Storage)

			const PillarId = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(PillarId, Storage)
			ComponentLibrary.SetShapeId(VerticeFile.ShapeToId.Cube, PillarId, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, -1, -12), PillarId, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(2, 4, 2), PillarId, Storage)
			ComponentLibrary.AddDirectionComponent(Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, -1), PillarId, Storage)
			ComponentLibrary.AddVisualComponent(200, 120, 80, PillarId, Storage)

			const BvhObj = EntityBvh.new(8)
			EntityBvh.Update(BvhObj, Storage, 2)
			const PrecomputedCount = Shadows.Precompute(BvhObj, Storage, 2)
			expect(PrecomputedCount >= 1).to.equal(true)

			ComponentLibrary.AddPositionComponent(Vector3.new(2, -1, -12), PillarId, Storage)
			EntityBvh.Update(BvhObj, Storage, 2)
			const RebuiltCount = Shadows.Rebuild(BvhObj, Storage, { PillarId })
			expect(RebuiltCount).to.equal(1)

			const Cam = BuildTestCameraFrame(128, 128)
			const RawVisible = EntityBvh.Cull(BvhObj, Cam)
			const Scratch, Out = CreateStageBuffers(128, 128)
			Shadows.Stage(BvhObj, Storage, RawVisible, Cam, Scratch, Out)
			expect(Out.UntexCount > 0).to.equal(true)
			expect(type(RenderingRep.OrganizeForParallelism)).to.equal("function")
			Shadows.Clear()
		end)

		it("exposes planar caster and illumination math through ShadowsMath", function()
			const ShadowsMathModule = RenderFolder:WaitForChild("Shadows"):FindFirstChild("ShadowsMath") :: ModuleScript?
			expect(ShadowsMathModule ~= nil).to.equal(true)
			if not ShadowsMathModule then
				return
			end

			const ShadowsMath = require(ShadowsMathModule)
			const IdentityDir = buffer.create(36)
			buffer.writef32(IdentityDir, 0, 1)
			buffer.writef32(IdentityDir, 16, 1)
			buffer.writef32(IdentityDir, 32, 1)

			expect(ShadowsMath.IsValidCasterExtent(2, 4, 2, IdentityDir, 0)).to.equal(true)
			expect(ShadowsMath.IsValidCasterExtent(2, 0.5, 2, IdentityDir, 0)).to.equal(false)
			expect(ShadowsMath.IsValidCasterExtent(200, 4, 2, IdentityDir, 0)).to.equal(false)

			const IllumLow = ShadowsMath.ComputeIllumination(0.1) :: number
			const IllumHigh = ShadowsMath.ComputeIllumination(1.0) :: number
			expect(IllumHigh > IllumLow).to.equal(true)

			const Storage = SettingsComponent.CreateStorage(4)
			const Id = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(Id, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, 0, -10), Id, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(2, 4, 2), Id, Storage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				Id,
				Storage
			)
			const BvhObj = EntityBvh.new(4)
			EntityBvh.Update(BvhObj, Storage, 1)
			const VisibleCount = EntityBvh.Cull(BvhObj, BuildTestCameraFrame(128, 128))
			const Casters = table.create(4, 0)
			const CasterCount = ShadowsMath.CollectVisibleCasters(
				BvhObj, Storage, VisibleCount, vector.zero, Casters, 4
			)
			expect(CasterCount).to.equal(1)
			expect(Casters[1]).to.equal(Id - 1)
		end)
	end)

	describe("ParallelWorkerHelper", function()
		it("allocates, prepares, packs, and pools worker buffers cleanly", function()
			const WorkerFolder = RenderFolder:WaitForChild("Worker")
			const HelperModule = WorkerFolder:FindFirstChild("ParallelWorkerHelper") :: ModuleScript?
			expect(HelperModule ~= nil).to.equal(true)
			if not HelperModule then
				return
			end

			const ParallelWorkerHelper = require(HelperModule)
			const State = ParallelWorkerHelper.CreateState()
			expect(State.StageBuffersAllocated).to.equal(false)

			const EmptySlice = buffer.create(12)
			ParallelWorkerHelper.PrepareStageInput(
				State, EmptySlice, EmptySlice, EmptySlice, EmptySlice, EmptySlice, 1, 64
			)
			expect(State.StageBuffersAllocated).to.equal(true)
			expect(State.SliceCtx.Count).to.equal(1)
			expect(buffer.len(State.StageRowWorkDiff) >= 65 * 4).to.equal(true)

			buffer.writei32(State.StageRowWorkDiff, 0, 42)
			const UntexOut, UntexBoundsOut, TexOut, TexBoundsOut, DiffOut =
				ParallelWorkerHelper.PackStageOutput(State, 0, 0, 65 * 4)
			expect(buffer.len(UntexOut)).to.equal(0)
			expect(buffer.len(UntexBoundsOut)).to.equal(0)
			expect(buffer.len(TexOut)).to.equal(0)
			expect(buffer.len(TexBoundsOut)).to.equal(0)
			expect(buffer.readi32(DiffOut, 0)).to.equal(42)

			const BandA, BandZA = ParallelWorkerHelper.AcquireBandBuffers(State, 256, false)
			const BandB, BandZB = ParallelWorkerHelper.AcquireBandBuffers(State, 256, true)
			expect(BandA).to.equal(BandB)
			expect(BandZA).to.equal(nil)
			expect(BandZB ~= nil).to.equal(true)
		end)
	end)
end
