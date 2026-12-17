--!strict
--!native
--!optimize 2

--[=[
	@class MenuBuilder
	Builds and updates the VirtualEngine Builder Optimization Menu inside a Studio DockWidget,
	wiring face visibility toggles, 3D hover previews, X-ray controls, and engine fast-path tools.
]=]

-- Libraries --
const EngineAttributes = require(script.Parent:WaitForChild("EngineAttributes"))
const FaceVisualizer = require(script.Parent:WaitForChild("FaceVisualizer"))
const MenuWidgets = require(script.Parent:WaitForChild("MenuWidgets"))

-- Configs --
export type MenuCallbacks = {
	OnToggleFace: (FaceBit: number) -> (),
	OnHoverFace: (FaceBit: number?) -> (),
	OnPresetMask: (Mask: number, Label: string) -> (),
	OnAutoCullFaces: () -> (),
	OnSetVisualMode: (Mode: FaceVisualizer.VisualMode) -> (),
	OnSetAlwaysOnTop: (Enabled: boolean) -> (),
	OnSetShowLabels: (Enabled: boolean) -> (),
	OnSetShadow: (Enabled: boolean) -> (),
	OnSetAnchored: (Enabled: boolean) -> (),
	OnSnapAxisAligned: () -> (),
	OnStripTextures: () -> (),
	OnSetShape: (ShapeMode: string) -> (),
	OnResetAll: () -> (),
	OnExportEcsToBridge: () -> (),
}

export type MenuController = {
	Root: Frame,
	Update: (
		Summary: EngineAttributes.SelectionSummary,
		VisualMode: FaceVisualizer.VisualMode,
		AlwaysOnTop: boolean,
		ShowLabels: boolean
	) -> (),
	SetStatus: (Message: string) -> (),
	Destroy: () -> (),
}

-- Tables --
const FACE_PRESETS: { { Label: string, Mask: number } } = {
	{ Label = "All (6)", Mask = 0x3F },
	{ Label = "Floor (Top)", Mask = 0x04 },
	{ Label = "No Bottom", Mask = 0x37 },
	{ Label = "Ceiling", Mask = 0x08 },
	{ Label = "Sides Only", Mask = 0x33 },
	{ Label = "None (0)", Mask = 0x00 },
}

const SHAPE_GRID: { { Key: string, Label: string } } = {
	{ Key = "Auto", Label = "Auto" },
	{ Key = "Cube", Label = "Cube" },
	{ Key = "Plane", Label = "Plane (2 tris)" },
	{ Key = "Triangle", Label = "Wedge" },
	{ Key = "Sphere", Label = "Sphere" },
	{ Key = "Cylinder", Label = "Cylinder" },
}

const MenuBuilder = {}

-- Local Functions --
local function CreateGridContainer(Parent: Instance, Columns: number, CellHeight: number, Order: number): Frame
	const Grid = Instance.new("Frame")
	Grid.Size = UDim2.new(1, 0, 0, 0)
	Grid.AutomaticSize = Enum.AutomaticSize.Y
	Grid.BackgroundTransparency = 1
	Grid.LayoutOrder = Order

	const Layout = Instance.new("UIGridLayout")
	Layout.CellSize = UDim2.new(1 / Columns, -5, 0, CellHeight)
	Layout.CellPadding = UDim2.fromOffset(6, 6)
	Layout.SortOrder = Enum.SortOrder.LayoutOrder
	Layout.Parent = Grid

	Grid.Parent = Parent
	return Grid
end

local function CreateHintLabel(Parent: Instance, Text: string, Order: number, Palette: MenuWidgets.ThemePalette): TextLabel
	const Lbl = Instance.new("TextLabel")
	Lbl.Size = UDim2.new(1, 0, 0, 0)
	Lbl.AutomaticSize = Enum.AutomaticSize.Y
	Lbl.BackgroundTransparency = 1
	Lbl.Text = Text
	Lbl.TextColor3 = Palette.SubText
	Lbl.Font = Enum.Font.Gotham
	Lbl.TextSize = 11
	Lbl.TextWrapped = true
	Lbl.TextXAlignment = Enum.TextXAlignment.Left
	Lbl.LayoutOrder = Order
	Lbl.Parent = Parent
	return Lbl
end

-- Functions --
-- ============================================================================
-- 1. MENU CONSTRUCTION & LIVE STATE REFRESH
-- ============================================================================

--[=[
	Mounts the full Builder Optimization Menu inside `Host` and returns an update controller.
	@param Host Instance -- DockWidgetPluginGui or parent Frame.
	@param Callbacks MenuCallbacks -- Action callbacks wired to `OptimizerActions` and `FaceVisualizer`.
	@return MenuController -- Controller with `Update`, `SetStatus`, and `Destroy`.
]=]
function MenuBuilder.Mount(Host: Instance, Callbacks: MenuCallbacks): MenuController
	const Palette = MenuWidgets.GetPalette()

	const Root = Instance.new("Frame")
	Root.Name = "VirtualEngineOptimizerRoot"
	Root.Size = UDim2.fromScale(1, 1)
	Root.BackgroundColor3 = Palette.Bg
	Root.BorderSizePixel = 0
	Root.Parent = Host

	-- Top Header
	const TopBar = Instance.new("Frame")
	TopBar.Size = UDim2.new(1, 0, 0, 50)
	TopBar.BackgroundColor3 = Palette.Panel
	TopBar.BorderSizePixel = 0
	TopBar.Parent = Root

	const TopPad = Instance.new("UIPadding")
	TopPad.PaddingLeft = UDim.new(0, 12)
	TopPad.PaddingRight = UDim.new(0, 12)
	TopPad.PaddingTop = UDim.new(0, 7)
	TopPad.Parent = TopBar

	const AppTitle = Instance.new("TextLabel")
	AppTitle.Size = UDim2.new(1, 0, 0, 19)
	AppTitle.BackgroundTransparency = 1
	AppTitle.Text = "VirtualEngine Builder Optimizer"
	AppTitle.TextColor3 = Palette.Text
	AppTitle.Font = Enum.Font.GothamBold
	AppTitle.TextSize = 14
	AppTitle.TextXAlignment = Enum.TextXAlignment.Left
	AppTitle.Parent = TopBar

	const SelectionSub = Instance.new("TextLabel")
	SelectionSub.Size = UDim2.new(1, 0, 0, 16)
	SelectionSub.Position = UDim2.fromOffset(0, 21)
	SelectionSub.BackgroundTransparency = 1
	SelectionSub.Text = "No BasePart selected"
	SelectionSub.TextColor3 = Palette.SubText
	SelectionSub.Font = Enum.Font.Gotham
	SelectionSub.TextSize = 11
	SelectionSub.TextXAlignment = Enum.TextXAlignment.Left
	SelectionSub.Parent = TopBar

	-- Scrollable Content
	const Scroll = Instance.new("ScrollingFrame")
	Scroll.Name = "ContentScroll"
	Scroll.Position = UDim2.fromOffset(0, 50)
	Scroll.Size = UDim2.new(1, 0, 1, -78)
	Scroll.CanvasSize = UDim2.fromOffset(0, 0)
	Scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	Scroll.ScrollBarThickness = 6
	Scroll.BackgroundTransparency = 1
	Scroll.BorderSizePixel = 0
	Scroll.Parent = Root

	const ScrollPad = Instance.new("UIPadding")
	ScrollPad.PaddingTop = UDim.new(0, 10)
	ScrollPad.PaddingBottom = UDim.new(0, 12)
	ScrollPad.PaddingLeft = UDim.new(0, 10)
	ScrollPad.PaddingRight = UDim.new(0, 12)
	ScrollPad.Parent = Scroll

	const ScrollLayout = Instance.new("UIListLayout")
	ScrollLayout.SortOrder = Enum.SortOrder.LayoutOrder
	ScrollLayout.Padding = UDim.new(0, 10)
	ScrollLayout.Parent = Scroll

	-- Section 1: Through-Walls Visualization (Always Visible)
	const _, VisBody = MenuWidgets.CreateSection(Scroll, "Hidden Face X-Ray Visualizer", 1, Palette)
	const VisModeBar = MenuWidgets.CreateSegmentedBar(VisBody, {
		{ Key = "Selected", Label = "Selected" },
		{ Key = "AllHidden", Label = "All Scene" },
		{ Key = "Off", Label = "Off" },
	}, 1, Palette, function(Key: string)
		Callbacks.OnSetVisualMode(Key :: FaceVisualizer.VisualMode)
	end)
	const XRayToggle = MenuWidgets.CreateToggleRow(
		VisBody, "See Through Walls", "AlwaysOnTop X-ray red overlay on culled faces", 2, Palette, Callbacks.OnSetAlwaysOnTop
	)
	const LabelsToggle = MenuWidgets.CreateToggleRow(
		VisBody, "Face Labels", "Show 'HIDDEN' face tag on culled surfaces", 3, Palette, Callbacks.OnSetShowLabels
	)

	-- Section 2: ECS Bridge Export (Always Visible)
	const _, ExportBody = MenuWidgets.CreateSection(Scroll, "ECS Bridge Export (Port 8080)", 2, Palette)
	CreateHintLabel(
		ExportBody,
		"Serializes workspace parts into the ECS JSON schema and POSTs to http://127.0.0.1:8080/",
		1,
		Palette
	)
	const ExportBridgeBtn = MenuWidgets.CreateButton(
		ExportBody,
		"Send ECS Buffers -> 127.0.0.1:8080",
		32,
		2,
		Palette,
		Callbacks.OnExportEcsToBridge
	)
	ExportBridgeBtn.BackgroundColor3 = Palette.Accent
	ExportBridgeBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	ExportBridgeBtn.Font = Enum.Font.GothamBold

	-- Empty Selection Prompt
	const EmptyCard, EmptyBody = MenuWidgets.CreateSection(Scroll, "Select a Part to Optimize", 3, Palette)
	CreateHintLabel(
		EmptyBody,
		"Select one or more BaseParts or Models in the Viewport or Explorer. Culled faces render in red straight through walls, and hovering any face button highlights that face in 3D.",
		1,
		Palette
	)

	-- Selected-Part Container
	const SelectedStack = Instance.new("Frame")
	SelectedStack.Name = "SelectedStack"
	SelectedStack.Size = UDim2.new(1, 0, 0, 0)
	SelectedStack.AutomaticSize = Enum.AutomaticSize.Y
	SelectedStack.BackgroundTransparency = 1
	SelectedStack.LayoutOrder = 4
	SelectedStack.Visible = false
	SelectedStack.Parent = Scroll

	const StackLayout = Instance.new("UIListLayout")
	StackLayout.SortOrder = Enum.SortOrder.LayoutOrder
	StackLayout.Padding = UDim.new(0, 10)
	StackLayout.Parent = SelectedStack

	-- Diagnostics Section
	const _, DiagBody = MenuWidgets.CreateSection(SelectedStack, "Engine Diagnostics", 1, Palette)
	const BadgeBox = Instance.new("Frame")
	BadgeBox.Size = UDim2.new(1, 0, 0, 0)
	BadgeBox.AutomaticSize = Enum.AutomaticSize.Y
	BadgeBox.BackgroundTransparency = 1
	BadgeBox.LayoutOrder = 1
	BadgeBox.Parent = DiagBody

	const BadgeLayout = Instance.new("UIListLayout")
	BadgeLayout.FillDirection = Enum.FillDirection.Horizontal
	BadgeLayout.Wraps = true
	BadgeLayout.SortOrder = Enum.SortOrder.LayoutOrder
	BadgeLayout.Padding = UDim.new(0, 5)
	BadgeLayout.Parent = BadgeBox

	-- Face Culling Section
	const _, FaceBody = MenuWidgets.CreateSection(SelectedStack, "Face Visibility Culling (VisibleFaces)", 2, Palette)
	CreateHintLabel(FaceBody, "Click to toggle face · Hover to highlight face in 3D through walls", 1, Palette)

	const FaceGrid = CreateGridContainer(FaceBody, 2, 34, 2)
	const FaceButtons: { [number]: TextButton } = {}
	for Idx, Face in ipairs(EngineAttributes.Faces) do
		const FaceBit = Face.Bit
		const Btn = MenuWidgets.CreateButton(FaceGrid, Face.Label, 34, Idx, Palette, function()
			Callbacks.OnToggleFace(FaceBit)
		end)
		Btn.MouseEnter:Connect(function()
			Callbacks.OnHoverFace(FaceBit)
		end)
		Btn.MouseLeave:Connect(function()
			Callbacks.OnHoverFace(nil)
		end)
		FaceButtons[FaceBit] = Btn
	end

	const PresetGrid = CreateGridContainer(FaceBody, 3, 26, 3)
	for Idx, Preset in ipairs(FACE_PRESETS) do
		MenuWidgets.CreateButton(PresetGrid, Preset.Label, 26, Idx, Palette, function()
			Callbacks.OnPresetMask(Preset.Mask, Preset.Label)
		end)
	end

	const AutoCullBtn = MenuWidgets.CreateButton(
		FaceBody, "Auto-Cull Covered Neighbor Faces", 30, 4, Palette, Callbacks.OnAutoCullFaces
	)
	AutoCullBtn.BackgroundColor3 = Palette.Accent
	AutoCullBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	AutoCullBtn.Font = Enum.Font.GothamBold

	-- Fast Paths Section (Shadows, Anchored, AABB, Textures)
	const _, FastBody = MenuWidgets.CreateSection(SelectedStack, "Render & Physics Fast Paths", 3, Palette)
	const ShadowToggle = MenuWidgets.CreateToggleRow(
		FastBody, "Cast Planar Shadows", "ShadowToggle bit 21 (disable on floors/trim)", 1, Palette, Callbacks.OnSetShadow
	)
	const AnchoredToggle = MenuWidgets.CreateToggleRow(
		FastBody, "Static Geometry (Anchored)", "Keeps BVH & shadows on O(1) cached fast path", 2, Palette, Callbacks.OnSetAnchored
	)
	const SnapAxisBtn = MenuWidgets.CreateButton(
		FastBody, "Snap Axis-Aligned (0, 0, 0) -> AABB Fast Path", 30, 3, Palette, Callbacks.OnSnapAxisAligned
	)
	const StripTexBtn = MenuWidgets.CreateButton(
		FastBody, "Strip Textures -> Flat Color (32B Fast Path)", 30, 4, Palette, Callbacks.OnStripTextures
	)

	-- Shape Override Section
	const _, ShapeBody = MenuWidgets.CreateSection(SelectedStack, "Engine Shape Override", 4, Palette)
	CreateHintLabel(ShapeBody, "Use Plane (2 tris) for flat floors/walls instead of 6-face Cubes", 1, Palette)
	const ShapeGrid = CreateGridContainer(ShapeBody, 3, 28, 2)
	const ShapeButtons: { [string]: TextButton } = {}
	for Idx, ShapeOpt in ipairs(SHAPE_GRID) do
		const Key = ShapeOpt.Key
		const Btn = MenuWidgets.CreateButton(ShapeGrid, ShapeOpt.Label, 28, Idx, Palette, function()
			Callbacks.OnSetShape(Key)
		end)
		ShapeButtons[Key] = Btn
	end

	-- Reset Section
	const _, ResetBody = MenuWidgets.CreateSection(SelectedStack, "Cleanup", 5, Palette)
	const ResetBtn = MenuWidgets.CreateButton(ResetBody, "Reset All VirtualEngine Overrides", 30, 1, Palette, Callbacks.OnResetAll)
	ResetBtn.TextColor3 = Color3.fromRGB(255, 160, 160)

	-- Footer Status Bar
	const Footer = Instance.new("TextLabel")
	Footer.Name = "StatusFooter"
	Footer.AnchorPoint = Vector2.new(0, 1)
	Footer.Position = UDim2.fromScale(0, 1)
	Footer.Size = UDim2.new(1, 0, 0, 28)
	Footer.BackgroundColor3 = Palette.Panel
	Footer.BorderSizePixel = 0
	Footer.Text = "Ready · Undo/Redo supported (Ctrl+Z)"
	Footer.TextColor3 = Palette.SubText
	Footer.Font = Enum.Font.Gotham
	Footer.TextSize = 11
	Footer.TextXAlignment = Enum.TextXAlignment.Left
	Footer.TextTruncate = Enum.TextTruncate.AtEnd
	Footer.Parent = Root

	const FooterPad = Instance.new("UIPadding")
	FooterPad.PaddingLeft = UDim.new(0, 10)
	FooterPad.PaddingRight = UDim.new(0, 10)
	FooterPad.Parent = Footer

	local function RebuildBadges(Summary: EngineAttributes.SelectionSummary)
		for _, Child in ipairs(BadgeBox:GetChildren()) do
			if Child:IsA("TextLabel") then
				Child:Destroy()
			end
		end
		local Order = 1 :: number
		const VisibleTotal = Summary.PossibleFaceTotal - Summary.HiddenFaceTotal :: number
		MenuWidgets.CreateBadge(
			BadgeBox,
			string.format("Faces: %d/%d", VisibleTotal, Summary.PossibleFaceTotal),
			if Summary.HiddenFaceTotal > 0 then Palette.Success else Palette.Accent,
			Order
		)
		Order += 1

		if Summary.RotatedCount == 0 then
			MenuWidgets.CreateBadge(BadgeBox, "AABB Fast Path", Palette.Success, Order)
		else
			MenuWidgets.CreateBadge(BadgeBox, string.format("Rotated OBB (%d)", Summary.RotatedCount), Palette.Warning, Order)
		end
		Order += 1

		if Summary.TexturedCount == 0 then
			MenuWidgets.CreateBadge(BadgeBox, "Flat 32B", Palette.Success, Order)
		else
			MenuWidgets.CreateBadge(BadgeBox, string.format("Textured 64B (%d)", Summary.TexturedCount), Palette.Accent, Order)
		end
		Order += 1

		if Summary.ShadowAutoSkipCount > 0 then
			MenuWidgets.CreateBadge(BadgeBox, string.format("Auto-NoShadow (%d)", Summary.ShadowAutoSkipCount), Palette.SubText, Order)
			Order += 1
		end
		if Summary.ThinWallCount > 0 then
			MenuWidgets.CreateBadge(BadgeBox, string.format("Thin Occluder (%d)", Summary.ThinWallCount), Palette.Warning, Order)
			Order += 1
		end
		if Summary.OversizedCount > 0 then
			MenuWidgets.CreateBadge(BadgeBox, string.format("Chunk >48s (%d)", Summary.OversizedCount), Palette.Warning, Order)
		end
	end

	local function Update(
		Summary: EngineAttributes.SelectionSummary,
		VisualMode: FaceVisualizer.VisualMode,
		AlwaysOnTop: boolean,
		ShowLabels: boolean
	)
		VisModeBar.SetActive(VisualMode)
		XRayToggle.SetState(if AlwaysOnTop then 1 else 0, nil)
		LabelsToggle.SetState(if ShowLabels then 1 else 0, nil)

		const HasSelection = Summary.Count > 0 :: boolean
		EmptyCard.Visible = not HasSelection
		SelectedStack.Visible = HasSelection

		if not HasSelection then
			SelectionSub.Text = "No BasePart selected"
			return
		end

		const Noun = if Summary.Count == 1 then "BasePart" else "BaseParts"
		SelectionSub.Text = string.format("%d %s selected · %d face(s) culled", Summary.Count, Noun, Summary.HiddenFaceTotal)
		RebuildBadges(Summary)

		for _, Face in ipairs(EngineAttributes.Faces) do
			const Btn = FaceButtons[Face.Bit]
			const State = Summary.FaceStates[Face.Bit]
			if State == 1 then
				Btn.Text = Face.Label .. " · ON"
				Btn.BackgroundColor3 = Palette.ButtonBg
				Btn.TextColor3 = Palette.Text
			elseif State == 0 then
				Btn.Text = Face.Label .. " · HIDDEN"
				Btn.BackgroundColor3 = Palette.Danger
				Btn.TextColor3 = Color3.fromRGB(255, 255, 255)
			else
				Btn.Text = Face.Label .. " · MIXED"
				Btn.BackgroundColor3 = Palette.Mixed
				Btn.TextColor3 = Color3.fromRGB(255, 255, 255)
			end
		end

		const ShadowSub = if Summary.ShadowAutoSkipCount == Summary.Count
			then "Auto-skipped by engine (<1.2h or >150w)"
			else "ShadowToggle bit 21 (disable on floors/trim)"
		ShadowToggle.SetState(Summary.ShadowState, ShadowSub)
		AnchoredToggle.SetState(Summary.AnchoredState, nil)

		SnapAxisBtn.BackgroundColor3 = if Summary.RotatedCount > 0 then Palette.Warning else Palette.ButtonBg
		SnapAxisBtn.TextColor3 = if Summary.RotatedCount > 0 then Color3.fromRGB(22, 22, 26) else Palette.SubText
		StripTexBtn.BackgroundColor3 = if Summary.TexturedCount > 0 then Palette.ButtonBg else Palette.Bg
		StripTexBtn.TextColor3 = if Summary.TexturedCount > 0 then Palette.Text else Palette.SubText

		for Key, Btn in pairs(ShapeButtons) do
			const IsMatch = (Summary.ShapeMode == Key)
			Btn.BackgroundColor3 = if IsMatch then Palette.Accent else Palette.ButtonBg
			Btn.TextColor3 = if IsMatch then Color3.fromRGB(255, 255, 255) else Palette.Text
			Btn.Font = if IsMatch then Enum.Font.GothamBold else Enum.Font.GothamMedium
		end
	end

	local function SetStatus(Message: string)
		Footer.Text = Message
	end

	local function Destroy()
		Root:Destroy()
	end

	return {
		Root = Root,
		Update = Update,
		SetStatus = SetStatus,
		Destroy = Destroy,
	}
end

return MenuBuilder
