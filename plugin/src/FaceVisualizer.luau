--!strict
--!native
--!optimize 2

--[=[
	@class FaceVisualizer
	CoreGui-hosted through-walls (X-ray) 3D visualizer for hidden cube faces
	and interactive hover highlights in Roblox Studio.
]=]

-- Services --
const CoreGui = game:GetService("CoreGui") :: CoreGui

-- Libraries --
const EngineAttributes = require(script.Parent:WaitForChild("EngineAttributes"))

-- Configs --
const OVERLAY_FOLDER_NAME = "VirtualEngineBuilderOptimizerOverlay" :: string
const HIDDEN_FACE_COLOR = Color3.fromRGB(255, 68, 78) :: Color3
const HIDDEN_BORDER_COLOR = Color3.fromRGB(255, 130, 135) :: Color3
const HOVER_VISIBLE_COLOR = Color3.fromRGB(56, 208, 255) :: Color3
const HOVER_HIDDEN_COLOR = Color3.fromRGB(255, 196, 54) :: Color3
const HIDDEN_TRANSPARENCY = 0.50 :: number
const HOVER_TRANSPARENCY = 0.28 :: number
const HIDDEN_ZINDEX = 4 :: number
const HOVER_ZINDEX = 9 :: number

export type VisualMode = "Selected" | "AllHidden" | "Off"

type PartEntry = {
	Folder: Folder,
	Connections: { RBXScriptConnection },
	HiddenBoxes: { [number]: BoxHandleAdornment },
	HiddenGuis: { [number]: SurfaceGui },
}

-- Variables --
local OverlayRoot: Folder? = nil
local HoverFolder: Folder? = nil
local CurrentMode: VisualMode = "Selected"
local IsVisualizerVisible = true :: boolean
local AlwaysOnTop = true :: boolean
local ShowFaceLabels = true :: boolean
local ActiveSelectedParts: { BasePart } = {}
local HoveredFaceBit: number? = nil

-- Tables --
const PartEntries: { [BasePart]: PartEntry } = {}
const FaceVisualizer = {}

-- Local Functions --
local function EnsureOverlayRoot(): Folder
	if OverlayRoot ~= nil and OverlayRoot.Parent ~= nil then
		return OverlayRoot
	end
	const Existing = CoreGui:FindFirstChild(OVERLAY_FOLDER_NAME)
	if Existing ~= nil then
		Existing:Destroy()
	end
	const Root = Instance.new("Folder")
	Root.Name = OVERLAY_FOLDER_NAME
	Root.Archivable = false
	Root.Parent = CoreGui
	OverlayRoot = Root
	return Root
end

local function ComputeFaceBoxTransform(Size: Vector3, FaceBit: number): (Vector3, CFrame)
	const MinAxis = math.min(Size.X, Size.Y, Size.Z) :: number
	const Thickness = math.clamp(MinAxis * 0.04, 0.04, 0.22) :: number
	const InsetX = math.max(0.04, Size.X - 0.04) :: number
	const InsetY = math.max(0.04, Size.Y - 0.04) :: number
	const InsetZ = math.max(0.04, Size.Z - 0.04) :: number

	if FaceBit == 0x01 then
		return Vector3.new(InsetX, InsetY, Thickness), CFrame.new(0, 0, -Size.Z * 0.5)
	elseif FaceBit == 0x02 then
		return Vector3.new(InsetX, InsetY, Thickness), CFrame.new(0, 0, Size.Z * 0.5)
	elseif FaceBit == 0x04 then
		return Vector3.new(InsetX, Thickness, InsetZ), CFrame.new(0, Size.Y * 0.5, 0)
	elseif FaceBit == 0x08 then
		return Vector3.new(InsetX, Thickness, InsetZ), CFrame.new(0, -Size.Y * 0.5, 0)
	elseif FaceBit == 0x10 then
		return Vector3.new(Thickness, InsetY, InsetZ), CFrame.new(Size.X * 0.5, 0, 0)
	end
	return Vector3.new(Thickness, InsetY, InsetZ), CFrame.new(-Size.X * 0.5, 0, 0)
end

local function ComputeFaceLocalCenter(Size: Vector3, FaceBit: number): Vector3
	if FaceBit == 0x01 then return Vector3.new(0, 0, -Size.Z * 0.5) end
	if FaceBit == 0x02 then return Vector3.new(0, 0, Size.Z * 0.5) end
	if FaceBit == 0x04 then return Vector3.new(0, Size.Y * 0.5, 0) end
	if FaceBit == 0x08 then return Vector3.new(0, -Size.Y * 0.5, 0) end
	if FaceBit == 0x10 then return Vector3.new(Size.X * 0.5, 0, 0) end
	return Vector3.new(-Size.X * 0.5, 0, 0)
end

local function CreateHiddenSurfaceGui(Part: BasePart, Face: EngineAttributes.FaceDescriptor, Parent: Instance): SurfaceGui
	const Gui = Instance.new("SurfaceGui")
	Gui.Name = "HiddenGui_" .. Face.Key
	Gui.Adornee = Part
	Gui.Face = Face.NormalId
	Gui.AlwaysOnTop = AlwaysOnTop
	Gui.LightInfluence = 0
	Gui.SizingMode = Enum.SurfaceGuiSizingMode.PixelsPerStud
	Gui.PixelsPerStud = 32
	Gui.Archivable = false

	const Frame = Instance.new("Frame")
	Frame.Size = UDim2.fromScale(1, 1)
	Frame.BackgroundColor3 = HIDDEN_FACE_COLOR
	Frame.BackgroundTransparency = 0.72
	Frame.BorderSizePixel = 0
	Frame.Parent = Gui

	const Stroke = Instance.new("UIStroke")
	Stroke.Color = HIDDEN_BORDER_COLOR
	Stroke.Thickness = 4
	Stroke.Transparency = 0.12
	Stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	Stroke.Parent = Frame

	const Badge = Instance.new("TextLabel")
	Badge.Name = "Badge"
	Badge.AnchorPoint = Vector2.new(0.5, 0.5)
	Badge.Position = UDim2.fromScale(0.5, 0.5)
	Badge.Size = UDim2.fromScale(0.86, 0.42)
	Badge.BackgroundColor3 = Color3.fromRGB(28, 12, 14)
	Badge.BackgroundTransparency = 0.25
	Badge.Text = "HIDDEN · " .. Face.ShortLabel
	Badge.TextColor3 = Color3.fromRGB(255, 232, 232)
	Badge.Font = Enum.Font.GothamBold
	Badge.TextScaled = true
	Badge.Visible = ShowFaceLabels
	Badge.Parent = Frame

	const SizeConstraint = Instance.new("UITextSizeConstraint")
	SizeConstraint.MinTextSize = 8
	SizeConstraint.MaxTextSize = 44
	SizeConstraint.Parent = Badge

	const Corner = Instance.new("UICorner")
	Corner.CornerRadius = UDim.new(0.18, 0)
	Corner.Parent = Badge

	Gui.Parent = Parent
	return Gui
end

local function RemovePartEntry(Part: BasePart)
	const Entry = PartEntries[Part]
	if Entry == nil then
		return
	end
	for _, Conn in ipairs(Entry.Connections) do
		Conn:Disconnect()
	end
	Entry.Folder:Destroy()
	PartEntries[Part] = nil
end

local function SyncPartVisuals(Part: BasePart)
	const Entry = PartEntries[Part]
	if Entry == nil then
		return
	end
	if Part.Parent == nil or not Part:IsDescendantOf(workspace) then
		RemovePartEntry(Part)
		return
	end

	const Mask = EngineAttributes.ReadFaceMask(Part) :: number
	const Size = Part.Size
	for _, Face in ipairs(EngineAttributes.Faces) do
		const IsHidden = not bit32.btest(Mask, Face.Bit) :: boolean
		const ExistingBox = Entry.HiddenBoxes[Face.Bit]
		const ExistingGui = Entry.HiddenGuis[Face.Bit]

		if not IsHidden then
			if ExistingBox ~= nil then
				ExistingBox:Destroy()
				Entry.HiddenBoxes[Face.Bit] = nil
			end
			if ExistingGui ~= nil then
				ExistingGui:Destroy()
				Entry.HiddenGuis[Face.Bit] = nil
			end
			continue
		end

		const BoxSize, BoxCFrame = ComputeFaceBoxTransform(Size, Face.Bit)
		local Box = ExistingBox
		if Box == nil then
			const Created = Instance.new("BoxHandleAdornment")
			Created.Name = "HiddenBox_" .. Face.Key
			Created.Adornee = Part
			Created.Color3 = HIDDEN_FACE_COLOR
			Created.Transparency = HIDDEN_TRANSPARENCY
			Created.ZIndex = HIDDEN_ZINDEX
			Created.Archivable = false
			Created.Parent = Entry.Folder
			Entry.HiddenBoxes[Face.Bit] = Created
			Box = Created
		end
		if Box ~= nil then
			Box.AlwaysOnTop = AlwaysOnTop
			Box.Size = BoxSize
			Box.CFrame = BoxCFrame
		end

		local Gui = ExistingGui
		if Gui == nil then
			Gui = CreateHiddenSurfaceGui(Part, Face, Entry.Folder)
			Entry.HiddenGuis[Face.Bit] = Gui
		end
		if Gui ~= nil then
			Gui.AlwaysOnTop = AlwaysOnTop
			const Frame = Gui:FindFirstChildOfClass("Frame")
			const Badge = if Frame ~= nil then Frame:FindFirstChild("Badge") :: TextLabel? else nil
			if Badge ~= nil then
				Badge.Visible = ShowFaceLabels
			end
		end
	end
end

local function EnsurePartEntry(Part: BasePart)
	if PartEntries[Part] ~= nil then
		SyncPartVisuals(Part)
		return
	end
	const Root = EnsureOverlayRoot()
	const PartFolder = Instance.new("Folder")
	PartFolder.Name = "PartOverlay_" .. Part.Name
	PartFolder.Archivable = false
	PartFolder.Parent = Root

	const Conns: { RBXScriptConnection } = {}
	table.insert(Conns, Part:GetPropertyChangedSignal("Size"):Connect(function()
		SyncPartVisuals(Part)
	end))
	table.insert(Conns, Part.AttributeChanged:Connect(function()
		SyncPartVisuals(Part)
	end))
	table.insert(Conns, Part.AncestryChanged:Connect(function(_, NewParent: Instance?)
		if NewParent == nil then
			RemovePartEntry(Part)
		end
	end))

	PartEntries[Part] = {
		Folder = PartFolder,
		Connections = Conns,
		HiddenBoxes = {},
		HiddenGuis = {},
	}
	SyncPartVisuals(Part)
end

local function RebuildHoverOverlay()
	if HoverFolder ~= nil then
		HoverFolder:Destroy()
		HoverFolder = nil
	end
	const FaceBit = HoveredFaceBit
	if not IsVisualizerVisible or FaceBit == nil or CurrentMode == "Off" or #ActiveSelectedParts == 0 then
		return
	end

	local TargetFace: EngineAttributes.FaceDescriptor? = nil
	for _, Face in ipairs(EngineAttributes.Faces) do
		if Face.Bit == FaceBit then
			TargetFace = Face
			break
		end
	end
	if TargetFace == nil then
		return
	end

	const Root = EnsureOverlayRoot()
	const Folder = Instance.new("Folder")
	Folder.Name = "HoverPreview"
	Folder.Archivable = false
	Folder.Parent = Root
	HoverFolder = Folder

	const MaxPreviewParts = math.min(#ActiveSelectedParts, 24) :: number
	for Idx = 1, MaxPreviewParts do
		const Part = ActiveSelectedParts[Idx]
		if Part.Parent == nil then
			continue
		end
		const Mask = EngineAttributes.ReadFaceMask(Part) :: number
		const IsVisible = bit32.btest(Mask, FaceBit) :: boolean
		const Accent = if IsVisible then HOVER_VISIBLE_COLOR else HOVER_HIDDEN_COLOR
		const BoxSize, BoxCFrame = ComputeFaceBoxTransform(Part.Size, FaceBit)

		const HoverBox = Instance.new("BoxHandleAdornment")
		HoverBox.Name = "HoverBox"
		HoverBox.Adornee = Part
		HoverBox.AlwaysOnTop = AlwaysOnTop
		HoverBox.Color3 = Accent
		HoverBox.Transparency = HOVER_TRANSPARENCY
		HoverBox.ZIndex = HOVER_ZINDEX
		HoverBox.Size = BoxSize + Vector3.new(0.05, 0.05, 0.05)
		HoverBox.CFrame = BoxCFrame
		HoverBox.Archivable = false
		HoverBox.Parent = Folder

		if Idx <= 6 then
			const Billboard = Instance.new("BillboardGui")
			Billboard.Name = "HoverTag"
			Billboard.Adornee = Part
			Billboard.AlwaysOnTop = true
			Billboard.Size = UDim2.fromOffset(116, 26)
			Billboard.StudsOffsetWorldSpace = Part.CFrame:VectorToWorldSpace(ComputeFaceLocalCenter(Part.Size, FaceBit))
			Billboard.Archivable = false

			const Pill = Instance.new("TextLabel")
			Pill.Size = UDim2.fromScale(1, 1)
			Pill.BackgroundColor3 = Color3.fromRGB(20, 24, 30)
			Pill.BackgroundTransparency = 0.12
			Pill.Text = TargetFace.ShortLabel .. " (" .. TargetFace.AxisLabel .. ")"
			Pill.TextColor3 = Accent
			Pill.Font = Enum.Font.GothamBold
			Pill.TextSize = 12
			Pill.Parent = Billboard

			const Corner = Instance.new("UICorner")
			Corner.CornerRadius = UDim.new(0, 6)
			Corner.Parent = Pill

			const Stroke = Instance.new("UIStroke")
			Stroke.Color = Accent
			Stroke.Thickness = 1.5
			Stroke.Parent = Pill

			Billboard.Parent = Folder
		end
	end
end

-- Functions --
-- ============================================================================
-- 1. PUBLIC VISUALIZER LIFECYCLE & REFRESH
-- ============================================================================

--[=[
	Updates the visualizer target parts and rebuilds CoreGui through-walls overlays.
	@param SelectedParts { BasePart } -- Currently selected workspace parts.
]=]
function FaceVisualizer.Refresh(SelectedParts: { BasePart })
	ActiveSelectedParts = SelectedParts
	if not IsVisualizerVisible or CurrentMode == "Off" then
		for Part in pairs(PartEntries) do
			RemovePartEntry(Part)
		end
		RebuildHoverOverlay()
		return
	end

	const KeepMap: { [BasePart]: boolean } = {}
	if CurrentMode == "Selected" then
		for _, Part in ipairs(SelectedParts) do
			if Part.Parent ~= nil and Part:IsDescendantOf(workspace) then
				KeepMap[Part] = true
			end
		end
	else
		for _, Inst in ipairs(workspace:GetDescendants()) do
			if Inst:IsA("BasePart") and not Inst:IsA("Terrain") then
				if EngineAttributes.ReadFaceMask(Inst) ~= EngineAttributes.AllFacesMask then
					KeepMap[Inst] = true
				end
			end
		end
		for _, Part in ipairs(SelectedParts) do
			if Part.Parent ~= nil and Part:IsDescendantOf(workspace) then
				KeepMap[Part] = true
			end
		end
	end

	for Part in pairs(PartEntries) do
		if not KeepMap[Part] then
			RemovePartEntry(Part)
		end
	end
	for Part in pairs(KeepMap) do
		EnsurePartEntry(Part)
	end
	RebuildHoverOverlay()
end

--[=[
	Shows or hides all CoreGui overlays without altering the selected visualization mode.
	@param Visible boolean -- True when the plugin DockWidget is open.
]=]
function FaceVisualizer.SetVisible(Visible: boolean)
	if IsVisualizerVisible == Visible then
		return
	end
	IsVisualizerVisible = Visible
	if not Visible then
		HoveredFaceBit = nil
	end
	FaceVisualizer.Refresh(ActiveSelectedParts)
end

--[=[
	Sets the visualization scope (`"Selected"`, `"AllHidden"`, or `"Off"`).
	@param Mode VisualMode -- Desired visualization scope.
]=]
function FaceVisualizer.SetMode(Mode: VisualMode)
	CurrentMode = Mode
	FaceVisualizer.Refresh(ActiveSelectedParts)
end

--[=[
	Returns the active visualization scope.
	@return VisualMode -- Current visualization scope.
]=]
function FaceVisualizer.GetMode(): VisualMode
	return CurrentMode
end

--[=[
	Controls whether hidden-face overlays render through walls (`AlwaysOnTop`).
	@param Enabled boolean -- True to see hidden faces through walls.
]=]
function FaceVisualizer.SetAlwaysOnTop(Enabled: boolean)
	AlwaysOnTop = Enabled
	for Part in pairs(PartEntries) do
		SyncPartVisuals(Part)
	end
	RebuildHoverOverlay()
end

--[=[
	Returns whether through-walls (`AlwaysOnTop`) mode is active.
	@return boolean -- True when visible through walls.
]=]
function FaceVisualizer.GetAlwaysOnTop(): boolean
	return AlwaysOnTop
end

--[=[
	Controls whether `"HIDDEN"` text labels appear on culled faces.
	@param Enabled boolean -- True to show face labels.
]=]
function FaceVisualizer.SetShowLabels(Enabled: boolean)
	ShowFaceLabels = Enabled
	for Part in pairs(PartEntries) do
		SyncPartVisuals(Part)
	end
end

--[=[
	Returns whether culled-face labels are enabled.
	@return boolean -- True when face labels are visible.
]=]
function FaceVisualizer.GetShowLabels(): boolean
	return ShowFaceLabels
end

--[=[
	Highlights a specific face bit in 3D while the builder hovers a face button in the menu.
	@param FaceBit number? -- Face bit (`0x01..0x20`) or `nil` to clear hover highlight.
]=]
function FaceVisualizer.SetHoveredFace(FaceBit: number?)
	if HoveredFaceBit == FaceBit then
		return
	end
	HoveredFaceBit = FaceBit
	RebuildHoverOverlay()
end

--[=[
	Destroys all CoreGui overlays and disconnects all part listeners cleanly.
]=]
function FaceVisualizer.Destroy()
	HoveredFaceBit = nil
	ActiveSelectedParts = {}
	for Part in pairs(PartEntries) do
		RemovePartEntry(Part)
	end
	if HoverFolder ~= nil then
		HoverFolder:Destroy()
		HoverFolder = nil
	end
	if OverlayRoot ~= nil then
		OverlayRoot:Destroy()
		OverlayRoot = nil
	end
end

return FaceVisualizer
