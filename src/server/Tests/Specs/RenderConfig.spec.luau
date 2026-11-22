--!strict
--!native
--!optimize 2

--[=[
	@class RenderConfig.spec
	TestEZ specifications verifying tunable RenderConfig parameters, SystemsConfigs re-exports,
	derived buffer capacities, procedural shape tessellation, and subsystem config wiring.
]=]

return function()
	const SpecEnv = getfenv() :: {
		describe: (string, () -> ()) -> (),
		it: (string, () -> ()) -> (),
		expect: (any) -> any,
	}
	const describe = SpecEnv.describe
	const it = SpecEnv.it
	const expect = SpecEnv.expect

	-- Services --
	const ReplicatedStorage = game:GetService("ReplicatedStorage")

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const ConfigsFolder = SharedFolder:WaitForChild("Configs")
	const RenderRoot = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render")

	-- Libraries --
	const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
	const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
	const ECSMain = require(SharedFolder:WaitForChild("ECSMain"))
	const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
	const Renderer = require(RenderRoot)
	const RenderWorkerGateway = require(RenderRoot:WaitForChild("Controller"):WaitForChild("RenderWorkerGateway"))
	const WorkerPartitionHelper = require(RenderRoot:WaitForChild("Controller"):WaitForChild("WorkerPartitionHelper"))
	const CleanerHelper = require(RenderRoot:WaitForChild("Scene"):WaitForChild("CleanerHelper"))
	const RenderBVHHelper = require(RenderRoot:WaitForChild("Scene"):WaitForChild("RenderBVHHelper"))

	describe("1. RenderConfig Tunables & SystemsConfigs Re-Exports", function()
		it("should expose all buffer capacity, rasterizer, heuristic, cleaner, and observer tunables", function()
			const RequiredNumericKeys = {
				"RenderWidth",
				"RenderHeight",
				"RenderTotalPixels",
				"UpscaleHysteresisPixels",
				"FrameInFlightTimeout",
				"ActorCount",
				"MaxWorkerSlots",
				"WorkerBufferMultiplier",
				"RenderBufferLayoutSize",
				"UntexturedBufferLayoutSize",
				"MinRenderStagedCapacity",
				"MinWorkerStagedTriangles",
				"StagedTriangleCapacity",
				"WorkerStagedTriangleCapacity",
				"MaxClipPolygonVertices",
				"ClipScratchBufferBytes",
				"MaxShapeVertices",
				"RasterTileSize",
				"MaxTileBinEntries",
				"SpanFarSubdivisionPixels",
				"SpanNearSubdivisionPixels",
				"SpanPerspectiveSlopeThreshold",
				"StageWeightedMinEntities",
				"StageFirstWorkerShare",
				"ParallelStageEntityThreshold",
				"UntexturedRowSpanWeight",
				"UntexturedRowBaseCost",
				"TexturedRowSpanWeight",
				"TexturedRowBaseCost",
				"EmptyRowWorkDivisor",
				"AdaptiveBandGain",
				"AdaptiveBandErrorClamp",
				"AdaptiveBandMinWeight",
				"AdaptiveBandMaxWeight",
				"TextureSize",
				"TextureStudsPerTile",
				"MaxTextureTileRepeat",
				"MaxTextureRegistryId",
				"ShadedTextureCacheSlots",
				"ShadedTextureSlotBytes",
				"TextureSyncBroadcastFrames",
				"SphereLatitudeRings",
				"SphereLongitudeSegments",
				"CylinderSegments",
				"CullingReferenceFOV",
				"ObserverHeartbeatInterval",
				"ObserverMinPositionDeltaSq",
				"ObserverMinLookDeltaSq",
				"ObserverMinFovDelta",
				"CleanerTickInterval",
				"CleanerPlayerMoveThreshold",
				"CleanerDefaultMeanPartSize",
				"CleanerSortStackDepth",
				"CleanerInsertionSortThreshold",
				"SubdividePlaneTriggerMultiplier",
				"SubdividePlaneMaxAxisSplits",
				"SubdivideCubeTriggerMultiplier",
				"SubdivideCubeMaxAxisSplits",
				"SubdivideAxisMinMultiplier",
				"RenderBVHNodeMultiplier",
				"RenderBVHDynamicDemoteBudget",
			}

			const ConfigTable = RenderConfig :: { [string]: any }
			for _, Key: string in ipairs(RequiredNumericKeys) do
				expect(type(ConfigTable[Key])).to.equal("number")
				expect(SystemsConfigs[Key]).to.equal(ConfigTable[Key])
			end

			expect(RenderConfig.ClipScratchBufferBytes).to.equal(RenderConfig.MaxClipPolygonVertices * 24)
			expect(RenderConfig.ShadedTextureSlotBytes).to.equal(RenderConfig.TextureSize * RenderConfig.TextureSize * 4)
		end)

		it("should wire RenderConfig capacities and heuristics into Renderer, VerticeFile, CleanerHelper, RenderBVHHelper, and WorkerPartitionHelper", function()
			const SphereMesh = VerticeFile.GetShapeData(1)
			const ExpectedSphereVerts = 2 + (RenderConfig.SphereLatitudeRings - 1) * RenderConfig.SphereLongitudeSegments
			expect(SphereMesh.VertexCount).to.equal(ExpectedSphereVerts)

			const CylinderMesh = VerticeFile.GetShapeData(2)
			expect(CylinderMesh.VertexCount).to.equal(RenderConfig.CylinderSegments * 2)
			expect(VerticeFile.MaxShapeVertices >= RenderConfig.MaxShapeVertices).to.equal(true)
			expect(VerticeFile.MaxShapeVertices >= SphereMesh.VertexCount).to.equal(true)
			expect(VerticeFile.MaxShapeVertices >= CylinderMesh.VertexCount).to.equal(true)

			const ObjStorage = ECSMain.CreateStorage(false)
			const RenStorage = ECSMain.CreateStorage(false)
			const CleanerState = CleanerHelper.CreateCleanerState(ObjStorage, RenStorage)
			expect(buffer.len(CleanerState.SortStack)).to.equal(RenderConfig.CleanerSortStackDepth * 8)
			expect(CleanerState.Subdivide.MeanPartSize).to.equal(RenderConfig.CleanerDefaultMeanPartSize)

			const BVHState = RenderBVHHelper.CreateState(16)
			expect(buffer.len(BVHState.NodeBuffer)).to.equal(16 * RenderConfig.RenderBVHNodeMultiplier * 32)

			const DiffBuf = buffer.create(10 * 4)
			WorkerPartitionHelper.RecordTriangleRowWork(DiffBuf, 0, 19, 2, 4, 0)
			const ExpectedUntexCost = math.floor(10 * RenderConfig.UntexturedRowSpanWeight + RenderConfig.UntexturedRowBaseCost)
			expect(buffer.readi32(DiffBuf, 2 * 4)).to.equal(ExpectedUntexCost)

			buffer.fill(DiffBuf, 0, 0, 10 * 4)
			WorkerPartitionHelper.RecordTriangleRowWork(DiffBuf, 0, 19, 2, 4, 1)
			const ExpectedTexCost = math.floor(10 * RenderConfig.TexturedRowSpanWeight + RenderConfig.TexturedRowBaseCost)
			expect(buffer.readi32(DiffBuf, 2 * 4)).to.equal(ExpectedTexCost)

			const RendererObj = Renderer.New({
				Width = 64,
				Height = 64,
				Storage = RenStorage,
			})
			expect(RendererObj.StagedTriangleCapacity).to.equal(RenderConfig.StagedTriangleCapacity)
			expect(buffer.len(RendererObj.StageScratch.ClipBufferA)).to.equal(RenderConfig.ClipScratchBufferBytes)
			expect(type(RenderWorkerGateway.BroadcastTargetImage)).to.equal("function")
			RendererObj:Destroy()
		end)
	end)
end
