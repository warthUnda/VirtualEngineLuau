--!strict
--!native
--!optimize 2

--[=[
	@class EcsBridgeExporter
	Serializes workspace `BasePart`s using VirtualEngine's ECS buffer layout
	into the `{ "parts": [...] }` JSON schema and POSTs it to `http://127.0.0.1:8080/`.
]=]

-- Services --
const CollectionService = game:GetService("CollectionService") :: CollectionService
const HttpService = game:GetService("HttpService") :: HttpService

-- Libraries --
const EngineAttributes = require(script.Parent:WaitForChild("EngineAttributes"))

-- Configs --
const BRIDGE_URL = "http://127.0.0.1:8080/" :: string
const PLANE_TAG = EngineAttributes.PlaneTag :: string

export type ExportResult = {
	Ok: boolean,
	PartCount: number,
	Message: string,
}

type ExportPartRecord = {
	id: number,
	shape: string,
	active: boolean,
	renderable: boolean,
	position: { x: number, y: number, z: number },
	orientation: { pitch: number, yaw: number, roll: number },
	direction: { x: number, y: number, z: number },
	visual: { r: number, g: number, b: number },
	size: { x: number, y: number, z: number },
}

-- Tables --
const SHAPE_OVERRIDE_TO_SCHEMA: { [string]: string } = {
	Cube = "cube",
	Plane = "plane",
	Triangle = "triangle",
	Sphere = "sphere",
	Cylinder = "cube",
}

const EcsBridgeExporter = {}

-- Local Functions --
local function ResolveSchemaShape(Part: BasePart): (string, boolean)
	const Override = EngineAttributes.ReadShapeOverride(Part)
	if Override ~= "Auto" then
		const Mapped = SHAPE_OVERRIDE_TO_SCHEMA[Override] or "cube"
		return Mapped, Override == "Triangle"
	end

	if CollectionService:HasTag(Part, PLANE_TAG) then
		return "plane", false
	end

	if Part:IsA("WedgePart") or Part:IsA("CornerWedgePart") then
		return "triangle", true
	end

	if Part:IsA("Part") then
		const PartShape = Part.Shape
		if PartShape == Enum.PartType.Wedge or PartShape == Enum.PartType.CornerWedge then
			return "triangle", true
		end
		if PartShape == Enum.PartType.Ball then
			return "sphere", false
		end
	end

	return "cube", false
end

local function BuildPartRecord(Part: BasePart, Id: number): ExportPartRecord
	const ShapeName, IsWedge = ResolveSchemaShape(Part)
	const Pos = Part.Position
	const Ori = Part.Orientation
	const Size = Part.Size
	local Look = Part.CFrame.LookVector
	if IsWedge then
		Look = -Look
	end
	const Color = Part.Color

	return {
		id = Id,
		shape = ShapeName,
		active = true,
		renderable = Part.Transparency < 1,
		position = { x = Pos.X, y = Pos.Y, z = Pos.Z },
		orientation = { pitch = Ori.X, yaw = Ori.Y, roll = Ori.Z },
		direction = { x = Look.X, y = Look.Y, z = Look.Z },
		visual = {
			r = math.clamp(math.round(Color.R * 255), 0, 255),
			g = math.clamp(math.round(Color.G * 255), 0, 255),
			b = math.clamp(math.round(Color.B * 255), 0, 255),
		},
		size = { x = Size.X, y = Size.Y, z = Size.Z },
	}
end

-- Functions --
-- ============================================================================
-- 1. WORKSPACE TO ECS JSON BRIDGE EXPORT
-- ============================================================================

--[=[
	Collects all non-Terrain `BasePart`s from `workspace`, encodes them as
	`{ "parts": [...] }`, and POSTs the JSON payload to `http://127.0.0.1:8080/`.
	@return ExportResult -- Delivery status, part count, and status message.
]=]
function EcsBridgeExporter.SendWorkspaceToLocalhost(): ExportResult
	const Parts: { ExportPartRecord } = {}
	local NextId = 0 :: number

	for _, Descendant in ipairs(workspace:GetDescendants()) do
		if Descendant:IsA("BasePart") and not Descendant:IsA("Terrain") then
			table.insert(Parts, BuildPartRecord(Descendant, NextId))
			NextId += 1
		end
	end

	const Payload = HttpService:JSONEncode({
		parts = Parts,
	})

	const Ok, Err = pcall(function()
		HttpService:PostAsync(BRIDGE_URL, Payload, Enum.HttpContentType.ApplicationJson, false)
	end)

	if not Ok then
		const ErrText = tostring(Err)
		warn("[VirtualEngine] ECS bridge export failed:", ErrText)
		return {
			Ok = false,
			PartCount = #Parts,
			Message = string.format("Port 8080 failed (%d parts): %s", #Parts, ErrText),
		}
	end

	return {
		Ok = true,
		PartCount = #Parts,
		Message = string.format("Sent %d ECS part(s) to 127.0.0.1:8080", #Parts),
	}
end

return EcsBridgeExporter
