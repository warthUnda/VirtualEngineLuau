--!strict
--!native
--!optimize 2

--[=[
	@class MenuWidgets
	Studio-theme-aware UI building blocks for the VirtualEngine Builder Optimizer DockWidget.
]=]

-- Configs --
export type ThemePalette = {
	Bg: Color3,
	Panel: Color3,
	Border: Color3,
	Text: Color3,
	SubText: Color3,
	ButtonBg: Color3,
	ButtonHover: Color3,
	Accent: Color3,
	Success: Color3,
	Danger: Color3,
	Warning: Color3,
	Mixed: Color3,
}

export type ToggleRowHandle = {
	Frame: Frame,
	SetState: (State: number, SubOverride: string?) -> (),
}

export type SegmentedBarHandle = {
	Frame: Frame,
	SetActive: (Key: string) -> (),
}

-- Tables --
const MenuWidgets = {}

-- Local Functions --
local function SafeThemeColor(GuideColor: Enum.StudioStyleGuideColor, Fallback: Color3, Modifier: Enum.StudioStyleGuideModifier?): Color3
	const Ok, Color = pcall(function()
		const StudioSettings = settings() :: any
		const Theme = StudioSettings.Studio.Theme
		if Modifier ~= nil then
			return Theme:GetColor(GuideColor, Modifier)
		end
		return Theme:GetColor(GuideColor)
	end)
	if Ok and typeof(Color) == "Color3" then
		return Color
	end
	return Fallback
end

local function ApplyCorner(Target: GuiObject, Radius: number)
	const Corner = Instance.new("UICorner")
	Corner.CornerRadius = UDim.new(0, Radius)
	Corner.Parent = Target
end

local function ApplyStroke(Target: GuiObject, Color: Color3, Thickness: number): UIStroke
	const Stroke = Instance.new("UIStroke")
	Stroke.Color = Color
	Stroke.Thickness = Thickness
	Stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	Stroke.Parent = Target
	return Stroke
end

-- Functions --
-- ============================================================================
-- 1. STUDIO THEME PALETTE
-- ============================================================================

--[=[
	Samples the active Roblox Studio Dark/Light theme into a consistent color palette.
	@return ThemePalette -- Resolved palette colors.
]=]
function MenuWidgets.GetPalette(): ThemePalette
	return {
		Bg = SafeThemeColor(Enum.StudioStyleGuideColor.MainBackground, Color3.fromRGB(36, 36, 40)),
		Panel = SafeThemeColor(Enum.StudioStyleGuideColor.Titlebar, Color3.fromRGB(46, 46, 52)),
		Border = SafeThemeColor(Enum.StudioStyleGuideColor.Border, Color3.fromRGB(68, 68, 76)),
		Text = SafeThemeColor(Enum.StudioStyleGuideColor.MainText, Color3.fromRGB(235, 237, 242)),
		SubText = SafeThemeColor(Enum.StudioStyleGuideColor.DimmedText, Color3.fromRGB(160, 165, 176)),
		ButtonBg = SafeThemeColor(Enum.StudioStyleGuideColor.Button, Color3.fromRGB(58, 58, 66)),
		ButtonHover = SafeThemeColor(Enum.StudioStyleGuideColor.Button, Color3.fromRGB(74, 74, 84), Enum.StudioStyleGuideModifier.Hover),
		Accent = Color3.fromRGB(48, 152, 245),
		Success = Color3.fromRGB(46, 178, 112),
		Danger = Color3.fromRGB(224, 68, 78),
		Warning = Color3.fromRGB(232, 164, 46),
		Mixed = Color3.fromRGB(196, 142, 48),
	}
end

-- ============================================================================
-- 2. LAYOUT SECTIONS, BUTTONS & TOGGLES
-- ============================================================================

--[=[
	Creates a rounded card section with a bold header and vertically stacked body.
	@param Parent Instance -- Parent scrolling container.
	@param Title string -- Card title.
	@param Order number -- `LayoutOrder`.
	@param Palette ThemePalette -- Active Studio theme palette.
	@return (Frame, Frame) -- `(SectionFrame, BodyFrame)`.
]=]
function MenuWidgets.CreateSection(Parent: Instance, Title: string, Order: number, Palette: ThemePalette): (Frame, Frame)
	const Card = Instance.new("Frame")
	Card.Name = "Section_" .. Title
	Card.Size = UDim2.new(1, 0, 0, 0)
	Card.AutomaticSize = Enum.AutomaticSize.Y
	Card.BackgroundColor3 = Palette.Panel
	Card.BorderSizePixel = 0
	Card.LayoutOrder = Order
	ApplyCorner(Card, 8)
	ApplyStroke(Card, Palette.Border, 1)

	const Pad = Instance.new("UIPadding")
	Pad.PaddingTop = UDim.new(0, 9)
	Pad.PaddingBottom = UDim.new(0, 9)
	Pad.PaddingLeft = UDim.new(0, 10)
	Pad.PaddingRight = UDim.new(0, 10)
	Pad.Parent = Card

	const Layout = Instance.new("UIListLayout")
	Layout.SortOrder = Enum.SortOrder.LayoutOrder
	Layout.Padding = UDim.new(0, 7)
	Layout.Parent = Card

	const Header = Instance.new("TextLabel")
	Header.Name = "Header"
	Header.Size = UDim2.new(1, 0, 0, 18)
	Header.BackgroundTransparency = 1
	Header.Text = Title
	Header.TextColor3 = Palette.Text
	Header.Font = Enum.Font.GothamBold
	Header.TextSize = 13
	Header.TextXAlignment = Enum.TextXAlignment.Left
	Header.LayoutOrder = 0
	Header.Parent = Card

	const Body = Instance.new("Frame")
	Body.Name = "Body"
	Body.Size = UDim2.new(1, 0, 0, 0)
	Body.AutomaticSize = Enum.AutomaticSize.Y
	Body.BackgroundTransparency = 1
	Body.LayoutOrder = 1
	Body.Parent = Card

	const BodyLayout = Instance.new("UIListLayout")
	BodyLayout.SortOrder = Enum.SortOrder.LayoutOrder
	BodyLayout.Padding = UDim.new(0, 6)
	BodyLayout.Parent = Body

	Card.Parent = Parent
	return Card, Body
end

--[=[
	Creates a rounded interactive button with subtle border and click callback.
	@param Parent Instance -- Parent container.
	@param Label string -- Button caption.
	@param Height number -- Fixed pixel height.
	@param Order number -- `LayoutOrder`.
	@param Palette ThemePalette -- Active Studio theme palette.
	@param OnClick () -> () -- Click handler.
	@return TextButton -- Created button.
]=]
function MenuWidgets.CreateButton(
	Parent: Instance, Label: string, Height: number, Order: number, Palette: ThemePalette, OnClick: () -> ()
): TextButton
	const Btn = Instance.new("TextButton")
	Btn.Name = "Btn_" .. Label
	Btn.Size = UDim2.new(1, 0, 0, Height)
	Btn.BackgroundColor3 = Palette.ButtonBg
	Btn.BorderSizePixel = 0
	Btn.AutoButtonColor = true
	Btn.Text = Label
	Btn.TextColor3 = Palette.Text
	Btn.Font = Enum.Font.GothamMedium
	Btn.TextSize = 12
	Btn.LayoutOrder = Order
	ApplyCorner(Btn, 6)
	ApplyStroke(Btn, Palette.Border, 1)

	Btn.MouseButton1Click:Connect(OnClick)
	Btn.Parent = Parent
	return Btn
end

--[=[
	Creates a two-column tri-state toggle row supporting OFF (`0`), ON (`1`), and MIXED (`2`).
	@param Parent Instance -- Parent container.
	@param Label string -- Primary setting label.
	@param SubLabel string -- Helper description.
	@param Order number -- `LayoutOrder`.
	@param Palette ThemePalette -- Active Studio theme palette.
	@param OnToggle (NextEnabled: boolean) -> () -- Triggered when clicked.
	@return ToggleRowHandle -- Row handle with `SetState`.
]=]
function MenuWidgets.CreateToggleRow(
	Parent: Instance, Label: string, SubLabel: string, Order: number, Palette: ThemePalette, OnToggle: (boolean) -> ()
): ToggleRowHandle
	local CurrentState = 1 :: number

	const Row = Instance.new("Frame")
	Row.Name = "Toggle_" .. Label
	Row.Size = UDim2.new(1, 0, 0, 36)
	Row.BackgroundTransparency = 1
	Row.LayoutOrder = Order

	const TitleLbl = Instance.new("TextLabel")
	TitleLbl.Size = UDim2.new(1, -78, 0, 18)
	TitleLbl.BackgroundTransparency = 1
	TitleLbl.Text = Label
	TitleLbl.TextColor3 = Palette.Text
	TitleLbl.Font = Enum.Font.GothamMedium
	TitleLbl.TextSize = 12
	TitleLbl.TextXAlignment = Enum.TextXAlignment.Left
	TitleLbl.Parent = Row

	const SubLbl = Instance.new("TextLabel")
	SubLbl.Size = UDim2.new(1, -78, 0, 15)
	SubLbl.Position = UDim2.fromOffset(0, 18)
	SubLbl.BackgroundTransparency = 1
	SubLbl.Text = SubLabel
	SubLbl.TextColor3 = Palette.SubText
	SubLbl.Font = Enum.Font.Gotham
	SubLbl.TextSize = 11
	SubLbl.TextXAlignment = Enum.TextXAlignment.Left
	SubLbl.TextTruncate = Enum.TextTruncate.AtEnd
	SubLbl.Parent = Row

	const Pill = Instance.new("TextButton")
	Pill.AnchorPoint = Vector2.new(1, 0.5)
	Pill.Position = UDim2.new(1, 0, 0.5, 0)
	Pill.Size = UDim2.fromOffset(70, 26)
	Pill.BorderSizePixel = 0
	Pill.TextColor3 = Color3.fromRGB(255, 255, 255)
	Pill.Font = Enum.Font.GothamBold
	Pill.TextSize = 11
	ApplyCorner(Pill, 6)
	Pill.Parent = Row

	local function SetState(State: number, SubOverride: string?)
		CurrentState = State
		if SubOverride ~= nil then
			SubLbl.Text = SubOverride
		end
		if State == 1 then
			Pill.Text = "ON"
			Pill.BackgroundColor3 = Palette.Success
		elseif State == 0 then
			Pill.Text = "OFF"
			Pill.BackgroundColor3 = Palette.Danger
		else
			Pill.Text = "MIXED"
			Pill.BackgroundColor3 = Palette.Mixed
		end
	end

	Pill.MouseButton1Click:Connect(function()
		OnToggle(CurrentState ~= 1)
	end)

	SetState(1, nil)
	Row.Parent = Parent
	return { Frame = Row, SetState = SetState }
end

--[=[
	Creates a horizontal segmented selector bar.
	@param Parent Instance -- Parent container.
	@param Options { { Key: string, Label: string } } -- Segment descriptors.
	@param Order number -- `LayoutOrder`.
	@param Palette ThemePalette -- Active Studio theme palette.
	@param OnSelect (Key: string) -> () -- Selection callback.
	@return SegmentedBarHandle -- Handle with `SetActive`.
]=]
function MenuWidgets.CreateSegmentedBar(
	Parent: Instance,
	Options: { { Key: string, Label: string } },
	Order: number,
	Palette: ThemePalette,
	OnSelect: (string) -> ()
): SegmentedBarHandle
	const Bar = Instance.new("Frame")
	Bar.Name = "SegmentedBar"
	Bar.Size = UDim2.new(1, 0, 0, 28)
	Bar.BackgroundColor3 = Palette.Bg
	Bar.BorderSizePixel = 0
	Bar.LayoutOrder = Order
	ApplyCorner(Bar, 6)
	ApplyStroke(Bar, Palette.Border, 1)

	const Layout = Instance.new("UIListLayout")
	Layout.FillDirection = Enum.FillDirection.Horizontal
	Layout.SortOrder = Enum.SortOrder.LayoutOrder
	Layout.Padding = UDim.new(0, 3)
	Layout.Parent = Bar

	const Pad = Instance.new("UIPadding")
	Pad.PaddingTop = UDim.new(0, 3)
	Pad.PaddingBottom = UDim.new(0, 3)
	Pad.PaddingLeft = UDim.new(0, 3)
	Pad.PaddingRight = UDim.new(0, 3)
	Pad.Parent = Bar

	const Buttons: { [string]: TextButton } = {}
	const Count = math.max(1, #Options) :: number
	const WidthScale = 1 / Count :: number

	for Idx, Opt in ipairs(Options) do
		const Btn = Instance.new("TextButton")
		Btn.Name = "Seg_" .. Opt.Key
		Btn.Size = UDim2.new(WidthScale, -2, 1, 0)
		Btn.BackgroundColor3 = Palette.ButtonBg
		Btn.BackgroundTransparency = 1
		Btn.BorderSizePixel = 0
		Btn.Text = Opt.Label
		Btn.TextColor3 = Palette.SubText
		Btn.Font = Enum.Font.GothamMedium
		Btn.TextSize = 11
		Btn.LayoutOrder = Idx
		ApplyCorner(Btn, 4)
		Btn.MouseButton1Click:Connect(function()
			OnSelect(Opt.Key)
		end)
		Btn.Parent = Bar
		Buttons[Opt.Key] = Btn
	end

	local function SetActive(ActiveKey: string)
		for Key, Btn in pairs(Buttons) do
			const IsActive = (Key == ActiveKey)
			Btn.BackgroundTransparency = if IsActive then 0 else 1
			Btn.BackgroundColor3 = if IsActive then Palette.Accent else Palette.ButtonBg
			Btn.TextColor3 = if IsActive then Color3.fromRGB(255, 255, 255) else Palette.SubText
			Btn.Font = if IsActive then Enum.Font.GothamBold else Enum.Font.GothamMedium
		end
	end

	Bar.Parent = Parent
	return { Frame = Bar, SetActive = SetActive }
end

--[=[
	Creates a compact diagnostic status pill badge inside a wrapping badge container.
	@param Parent Instance -- Badge container.
	@param Text string -- Short badge caption.
	@param AccentColor Color3 -- Pill background tint.
	@param Order number -- `LayoutOrder`.
	@return TextLabel -- Created badge label.
]=]
function MenuWidgets.CreateBadge(Parent: Instance, Text: string, AccentColor: Color3, Order: number): TextLabel
	const Badge = Instance.new("TextLabel")
	Badge.Size = UDim2.fromOffset(0, 22)
	Badge.AutomaticSize = Enum.AutomaticSize.X
	Badge.BackgroundColor3 = AccentColor
	Badge.BackgroundTransparency = 0.16
	Badge.BorderSizePixel = 0
	Badge.Text = Text
	Badge.TextColor3 = Color3.fromRGB(255, 255, 255)
	Badge.Font = Enum.Font.GothamBold
	Badge.TextSize = 11
	Badge.LayoutOrder = Order
	ApplyCorner(Badge, 5)

	const Pad = Instance.new("UIPadding")
	Pad.PaddingLeft = UDim.new(0, 8)
	Pad.PaddingRight = UDim.new(0, 8)
	Pad.Parent = Badge

	Badge.Parent = Parent
	return Badge
end

return MenuWidgets
