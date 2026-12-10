--!strict
--!native
--!optimize 2

--[=[
	@class OptimizerActions
	Undo/redo-safe (`ChangeHistoryService`) builder actions for VirtualEngine parts:
	face toggling, presets, spatial neighbor auto-culling, shadow toggles, axis snapping,
	anchoring, shape overrides, texture stripping, and attribute reset.
]=]

-- Services --
const ChangeHistoryService = game:GetService("ChangeHistoryService") :: ChangeHistoryService

-- Libraries --
const EngineAttributes = require(script.Parent:WaitForChild("EngineAttributes"))

-- Configs --
const PROBE_DEPTH = 0.14 :: number
const PROBE_MARGIN = 0.08 :: number
const SAMPLE_INSET = 0.35 :: number
const COVER_EPSILON = 0.04 :: number

export type ActionResult = {
	ChangedParts: number,
	Message: string,
}

-- Tables --
const OptimizerActions = {}

-- Local Functions --
local function RunWithHistory(ActionName: string, Callback: () -> ActionResult): ActionResult
	local RecordingId: string? = nil
	const OkBegin, RawId = pcall(function()
		return ChangeHistoryService:TryBeginRecording("VirtualEngine_" .. ActionName, "VirtualEngine: " .. ActionName)
	end)
	if OkBegin and typeof(RawId) == "string" then
		RecordingId = RawId
	end

	const OkRun, ResultOrErr = pcall(Callback)
	if RecordingId ~= nil then
		const Op = if OkRun then Enum.FinishRecordingOperation.Commit else Enum.FinishRecordingOperation.Cancel
		pcall(function()
			ChangeHistoryService:FinishRecording(RecordingId, Op)
		end)
	elseif OkRun then
		pcall(function()
			ChangeHistoryService:SetWaypoint("VirtualEngine: " .. ActionName)
		end)
	end

	if not OkRun then
		warn("[VirtualEngine Builder Optimizer] Action failed:", ResultOrErr)
		return { ChangedParts = 0, Message = "Action failed (see Output)" }
	end
	return ResultOrErr :: ActionResult
end

local function IsPointInsidePart(Candidate: BasePart, WorldPoint: Vector3): boolean
	const Local = Candidate.CFrame:PointToObjectSpace(WorldPoint)
	const Half = Candidate.Size * 0.5
	return math.abs(Local.X) <= Half.X + COVER_EPSILON
		and math.abs(Local.Y) <= Half.Y + COVER_EPSILON
		and math.abs(Local.Z) <= Half.Z + COVER_EPSILON
end

local function BuildFaceProbe(Part: BasePart, FaceBit: number): (CFrame, Vector3, { Vector3 })
	const S = Part.Size
	const HX, HY, HZ = S.X * 0.5, S.Y * 0.5, S.Z * 0.5
	const OX = math.max(0, HX - math.min(SAMPLE_INSET, HX * 0.3)) :: number
	const OY = math.max(0, HY - math.min(SAMPLE_INSET, HY * 0.3)) :: number
	const OZ = math.max(0, HZ - math.min(SAMPLE_INSET, HZ * 0.3)) :: number
	const Step = PROBE_DEPTH * 0.5 :: number

	local LocalCenter: Vector3
	local ProbeSize: Vector3
	local TangentA: Vector3
	local TangentB: Vector3
	if FaceBit == 0x01 then
		LocalCenter = Vector3.new(0, 0, -(HZ + Step))
		ProbeSize = Vector3.new(math.max(0.05, S.X - PROBE_MARGIN), math.max(0.05, S.Y - PROBE_MARGIN), PROBE_DEPTH)
		TangentA, TangentB = Vector3.new(OX, 0, 0), Vector3.new(0, OY, 0)
	elseif FaceBit == 0x02 then
		LocalCenter = Vector3.new(0, 0, HZ + Step)
		ProbeSize = Vector3.new(math.max(0.05, S.X - PROBE_MARGIN), math.max(0.05, S.Y - PROBE_MARGIN), PROBE_DEPTH)
		TangentA, TangentB = Vector3.new(OX, 0, 0), Vector3.new(0, OY, 0)
	elseif FaceBit == 0x04 then
		LocalCenter = Vector3.new(0, HY + Step, 0)
		ProbeSize = Vector3.new(math.max(0.05, S.X - PROBE_MARGIN), PROBE_DEPTH, math.max(0.05, S.Z - PROBE_MARGIN))
		TangentA, TangentB = Vector3.new(OX, 0, 0), Vector3.new(0, 0, OZ)
	elseif FaceBit == 0x08 then
		LocalCenter = Vector3.new(0, -(HY + Step), 0)
		ProbeSize = Vector3.new(math.max(0.05, S.X - PROBE_MARGIN), PROBE_DEPTH, math.max(0.05, S.Z - PROBE_MARGIN))
		TangentA, TangentB = Vector3.new(OX, 0, 0), Vector3.new(0, 0, OZ)
	elseif FaceBit == 0x10 then
		LocalCenter = Vector3.new(HX + Step, 0, 0)
		ProbeSize = Vector3.new(PROBE_DEPTH, math.max(0.05, S.Y - PROBE_MARGIN), math.max(0.05, S.Z - PROBE_MARGIN))
		TangentA, TangentB = Vector3.new(0, OY, 0), Vector3.new(0, 0, OZ)
	else
		LocalCenter = Vector3.new(-(HX + Step), 0, 0)
		ProbeSize = Vector3.new(PROBE_DEPTH, math.max(0.05, S.Y - PROBE_MARGIN), math.max(0.05, S.Z - PROBE_MARGIN))
		TangentA, TangentB = Vector3.new(0, OY, 0), Vector3.new(0, 0, OZ)
	end

	const CF = Part.CFrame
	const Samples: { Vector3 } = {
		CF:PointToWorldSpace(LocalCenter),
		CF:PointToWorldSpace(LocalCenter + TangentA + TangentB),
		CF:PointToWorldSpace(LocalCenter + TangentA - TangentB),
		CF:PointToWorldSpace(LocalCenter - TangentA + TangentB),
		CF:PointToWorldSpace(LocalCenter - TangentA - TangentB),
	}
	return CF * CFrame.new(LocalCenter), ProbeSize, Samples
end

local function IsFaceCoveredByNeighbors(Part: BasePart, FaceBit: number, Overlap: OverlapParams): boolean
	const ProbeCF, ProbeSize, Samples = BuildFaceProbe(Part, FaceBit)
	const Hits = workspace:GetPartBoundsInBox(ProbeCF, ProbeSize, Overlap)
	if #Hits == 0 then
		return false
	end

	const OpaqueHits: { BasePart } = {}
	for _, Hit in ipairs(Hits) do
		if Hit ~= Part and Hit:IsA("BasePart") and not Hit:IsA("Terrain") and Hit.Transparency < 0.05 then
			if Hit:IsA("Part") and Hit.Shape ~= Enum.PartType.Block then
				continue
			end
			table.insert(OpaqueHits, Hit)
		end
	end
	if #OpaqueHits == 0 then
		return false
	end

	for _, SamplePt in ipairs(Samples) do
		local Covered = false
		for _, Neighbor in ipairs(OpaqueHits) do
			if IsPointInsidePart(Neighbor, SamplePt) then
				Covered = true
				break
			end
		end
		if not Covered then
			return false
		end
	end
	return true
end

-- Functions --
-- ============================================================================
-- 1. FACE VISIBILITY ACTIONS
-- ============================================================================

--[=[
	Toggles a single face bit across all selected parts. If any part currently has
	the face visible, hides it on all; otherwise shows it on all.
	@param Parts { BasePart } -- Selected parts.
	@param FaceBit number -- Single bit from `0x01..0x20`.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.ToggleFace(Parts: { BasePart }, FaceBit: number): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	local AnyVisible = false
	for _, Part in ipairs(Parts) do
		if bit32.btest(EngineAttributes.ReadFaceMask(Part), FaceBit) then
			AnyVisible = true
			break
		end
	end
	const NextVisible = not AnyVisible :: boolean
	return RunWithHistory("ToggleFace", function()
		for _, Part in ipairs(Parts) do
			const Current = EngineAttributes.ReadFaceMask(Part) :: number
			const Updated = if NextVisible
				then bit32.bor(Current, FaceBit)
				else bit32.band(Current, bit32.bnot(FaceBit))
			EngineAttributes.WriteFaceMask(Part, Updated)
		end
		const StateWord = if NextVisible then "Shown" else "Hidden"
		return { ChangedParts = #Parts, Message = string.format("%s face on %d part(s)", StateWord, #Parts) }
	end)
end

--[=[
	Applies an exact 6-bit face mask preset to all selected parts.
	@param Parts { BasePart } -- Selected parts.
	@param Mask number -- Target 6-bit mask (`0..63`).
	@param PresetLabel string -- Human-readable preset name for undo history.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.SetFaceMask(Parts: { BasePart }, Mask: number, PresetLabel: string): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("Preset_" .. PresetLabel, function()
		for _, Part in ipairs(Parts) do
			EngineAttributes.WriteFaceMask(Part, Mask)
		end
		return { ChangedParts = #Parts, Message = string.format("Applied '%s' to %d part(s)", PresetLabel, #Parts) }
	end)
end

--[=[
	Probes adjacent opaque solid parts around every face of each selected part and
	automatically hides faces that are fully covered by solid neighbors.
	@param Parts { BasePart } -- Selected parts.
	@return ActionResult -- Summary reporting how many faces were hidden.
]=]
function OptimizerActions.AutoCullCoveredFaces(Parts: { BasePart }): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("AutoCullCoveredFaces", function()
		const Overlap = OverlapParams.new()
		Overlap.FilterType = Enum.RaycastFilterType.Exclude
		local Changed = 0 :: number
		local HiddenCount = 0 :: number

		for _, Part in ipairs(Parts) do
			Overlap.FilterDescendantsInstances = { Part }
			const OldMask = EngineAttributes.ReadFaceMask(Part) :: number
			local NewMask = OldMask :: number
			for _, Face in ipairs(EngineAttributes.Faces) do
				if bit32.btest(NewMask, Face.Bit) and IsFaceCoveredByNeighbors(Part, Face.Bit, Overlap) then
					NewMask = bit32.band(NewMask, bit32.bnot(Face.Bit))
					HiddenCount += 1
				end
			end
			if NewMask ~= OldMask then
				EngineAttributes.WriteFaceMask(Part, NewMask)
				Changed += 1
			end
		end

		if HiddenCount == 0 then
			return { ChangedParts = 0, Message = "No newly covered faces detected" }
		end
		return {
			ChangedParts = Changed,
			Message = string.format("Auto-culled %d covered face(s) on %d part(s)", HiddenCount, Changed),
		}
	end)
end

-- ============================================================================
-- 2. ENGINE OPTIMIZATION PROPERTY ACTIONS
-- ============================================================================

--[=[
	Sets planar shadow casting (`ShadowToggle` + `Part.CastShadow`) across selected parts.
	@param Parts { BasePart } -- Selected parts.
	@param Enabled boolean -- Desired shadow state.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.SetCastShadow(Parts: { BasePart }, Enabled: boolean): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("SetShadowToggle", function()
		for _, Part in ipairs(Parts) do
			EngineAttributes.WriteCastShadow(Part, Enabled)
		end
		const Label = if Enabled then "Enabled" else "Disabled"
		return { ChangedParts = #Parts, Message = string.format("%s shadows on %d part(s)", Label, #Parts) }
	end)
end

--[=[
	Snaps selected parts to identity axis-aligned orientation (`0, 0, 0`) to unlock the AABB fast path.
	@param Parts { BasePart } -- Selected parts.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.SnapAxisAligned(Parts: { BasePart }): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("SnapAxisAligned", function()
		local Changed = 0 :: number
		for _, Part in ipairs(Parts) do
			if not EngineAttributes.IsAxisAligned(Part) then
				Part.CFrame = CFrame.new(Part.Position)
				Changed += 1
			end
		end
		if Changed == 0 then
			return { ChangedParts = 0, Message = "Selection is already axis-aligned (0, 0, 0)" }
		end
		return { ChangedParts = Changed, Message = string.format("Snapped %d part(s) to (0, 0, 0)", Changed) }
	end)
end

--[=[
	Sets `Anchored` on selected parts so static geometry stays on the cached BVH/shadow path.
	@param Parts { BasePart } -- Selected parts.
	@param Anchored boolean -- Desired anchored state.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.SetAnchored(Parts: { BasePart }, Anchored: boolean): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("SetAnchored", function()
		for _, Part in ipairs(Parts) do
			Part.Anchored = Anchored
		end
		const Label = if Anchored then "Anchored" else "Unanchored"
		return { ChangedParts = #Parts, Message = string.format("%s %d part(s)", Label, #Parts) }
	end)
end

--[=[
	Applies an explicit VirtualEngine shape override (`Auto`, `Cube`, `Plane`, `Triangle`, `Sphere`, `Cylinder`).
	@param Parts { BasePart } -- Selected parts.
	@param ShapeMode string -- Desired shape override.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.SetShapeOverride(Parts: { BasePart }, ShapeMode: string): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("SetShape_" .. ShapeMode, function()
		for _, Part in ipairs(Parts) do
			EngineAttributes.WriteShapeOverride(Part, ShapeMode)
		end
		return { ChangedParts = #Parts, Message = string.format("Set shape '%s' on %d part(s)", ShapeMode, #Parts) }
	end)
end

--[=[
	Strips texture attributes and child Decals so selected parts use the fast 32B untextured path.
	@param Parts { BasePart } -- Selected parts.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.StripTextures(Parts: { BasePart }): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("StripTextures", function()
		local Changed = 0 :: number
		for _, Part in ipairs(Parts) do
			if not EngineAttributes.HasTexture(Part) then
				continue
			end
			Part:SetAttribute("TextureId", nil)
			Part:SetAttribute("TextureName", nil)
			Part:SetAttribute("TextureUrl", nil)
			for _, Desc in ipairs(Part:GetDescendants()) do
				if Desc:IsA("Decal") then
					Desc:Destroy()
				end
			end
			Changed += 1
		end
		if Changed == 0 then
			return { ChangedParts = 0, Message = "Selection is already flat-colored (32B)" }
		end
		return { ChangedParts = Changed, Message = string.format("Stripped textures on %d part(s)", Changed) }
	end)
end

--[=[
	Resets all VirtualEngine builder optimization attributes and `"Plane"` tag on selected parts.
	@param Parts { BasePart } -- Selected parts.
	@return ActionResult -- Summary of applied changes.
]=]
function OptimizerActions.ResetAllAttributes(Parts: { BasePart }): ActionResult
	if #Parts == 0 then
		return { ChangedParts = 0, Message = "No parts selected" }
	end
	return RunWithHistory("ResetAllAttributes", function()
		for _, Part in ipairs(Parts) do
			EngineAttributes.WriteFaceMask(Part, EngineAttributes.AllFacesMask)
			Part:SetAttribute("ShadowToggle", nil)
			Part:SetAttribute("CastShadow", nil)
			Part.CastShadow = true
			EngineAttributes.WriteShapeOverride(Part, "Auto")
		end
		return { ChangedParts = #Parts, Message = string.format("Reset engine overrides on %d part(s)", #Parts) }
	end)
end

return OptimizerActions
