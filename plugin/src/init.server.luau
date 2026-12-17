--!strict
--!native
--!optimize 2

--[=[
	@class VirtualEngineBuilderOptimizer
	Roblox Studio plugin entrypoint providing a DockWidget Builder Optimization Menu
	and CoreGui through-walls X-ray visualization for VirtualEngine scenes.
]=]

-- Services --
const ChangeHistoryService = game:GetService("ChangeHistoryService") :: ChangeHistoryService
const CollectionService = game:GetService("CollectionService") :: CollectionService
const RunService = game:GetService("RunService") :: RunService
const Selection = game:GetService("Selection") :: Selection

if not RunService:IsEdit() then
	return
end

-- Libraries --
const EngineAttributes = require(script:WaitForChild("EngineAttributes"))
const EcsBridgeExporter = require(script:WaitForChild("EcsBridgeExporter"))
const FaceVisualizer = require(script:WaitForChild("FaceVisualizer"))
const OptimizerActions = require(script:WaitForChild("OptimizerActions"))
const MenuBuilder = require(script:WaitForChild("MenuBuilder"))

-- Configs --
const TOOLBAR_NAME = "VirtualEngine" :: string
const BUTTON_ID = "VirtualEngineBuilderOptimizerBtn" :: string
const WIDGET_ID = "VirtualEngineBuilderOptimizerWidget" :: string
const BUTTON_ICON = "rbxassetid://4458901886" :: string
const MAX_WATCHED_PARTS = 64 :: number

-- Variables --
local SelectedParts: { BasePart } = {}
local Menu: MenuBuilder.MenuController? = nil
local RefreshQueued = false :: boolean

-- Tables --
const PluginConnections: { RBXScriptConnection } = {}
const PartWatchConnections: { RBXScriptConnection } = {}

-- Local Functions --
local function CollectSelectedBaseParts(): { BasePart }
	const Result: { BasePart } = {}
	const Seen: { [BasePart]: boolean } = {}

	local function AddPart(Part: BasePart)
		if Part:IsA("Terrain") or Seen[Part] or not Part:IsDescendantOf(workspace) then
			return
		end
		Seen[Part] = true
		table.insert(Result, Part)
	end

	for _, Inst in ipairs(Selection:Get()) do
		if Inst:IsA("BasePart") then
			AddPart(Inst)
		elseif Inst:IsA("Model") or Inst:IsA("Folder") then
			for _, Desc in ipairs(Inst:GetDescendants()) do
				if Desc:IsA("BasePart") then
					AddPart(Desc)
				end
			end
		end
	end
	return Result
end

local function ClearPartWatchers()
	for _, Conn in ipairs(PartWatchConnections) do
		Conn:Disconnect()
	end
	table.clear(PartWatchConnections)
end

-- ============================================================================
-- 1. TOOLBAR & DOCK WIDGET SETUP
-- ============================================================================

const Toolbar = plugin:CreateToolbar(TOOLBAR_NAME)
const ToggleButton = Toolbar:CreateButton(
	BUTTON_ID,
	"Open VirtualEngine Builder Optimization Menu & Through-Walls Face Visualizer",
	BUTTON_ICON,
	"Builder Optimizer"
)
ToggleButton.ClickableWhenViewportHidden = true

const WidgetInfo = DockWidgetPluginGuiInfo.new(
	Enum.InitialDockState.Right,
	true,
	false,
	316,
	580,
	264,
	320
)
const DockWidget = plugin:CreateDockWidgetPluginGui(WIDGET_ID, WidgetInfo)
DockWidget.Title = "VirtualEngine Optimizer"
DockWidget.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

local function RefreshAll()
	RefreshQueued = false
	const ActiveMenu = Menu
	if ActiveMenu ~= nil then
		const Summary = EngineAttributes.SummarizeSelection(SelectedParts)
		ActiveMenu.Update(
			Summary,
			FaceVisualizer.GetMode(),
			FaceVisualizer.GetAlwaysOnTop(),
			FaceVisualizer.GetShowLabels()
		)
	end
	FaceVisualizer.SetVisible(DockWidget.Enabled)
	if DockWidget.Enabled then
		FaceVisualizer.Refresh(SelectedParts)
	end
end

local function QueueRefresh()
	if RefreshQueued then
		return
	end
	RefreshQueued = true
	task.defer(RefreshAll)
end

local function BindPartWatchers(Parts: { BasePart })
	ClearPartWatchers()
	const Limit = math.min(#Parts, MAX_WATCHED_PARTS) :: number
	for Idx = 1, Limit do
		const Part = Parts[Idx]
		table.insert(PartWatchConnections, Part.AttributeChanged:Connect(QueueRefresh))
		table.insert(PartWatchConnections, Part:GetPropertyChangedSignal("Orientation"):Connect(QueueRefresh))
		table.insert(PartWatchConnections, Part:GetPropertyChangedSignal("Size"):Connect(QueueRefresh))
		table.insert(PartWatchConnections, Part:GetPropertyChangedSignal("Anchored"):Connect(QueueRefresh))
		table.insert(PartWatchConnections, Part:GetPropertyChangedSignal("CastShadow"):Connect(QueueRefresh))
		table.insert(PartWatchConnections, Part.ChildAdded:Connect(QueueRefresh))
		table.insert(PartWatchConnections, Part.ChildRemoved:Connect(QueueRefresh))
	end
end

local function ApplyActionResult(Result: OptimizerActions.ActionResult)
	if Menu ~= nil then
		Menu.SetStatus(Result.Message)
	end
	RefreshAll()
end

local function MountMenu()
	if Menu ~= nil then
		Menu.Destroy()
		Menu = nil
	end
	Menu = MenuBuilder.Mount(DockWidget, {
		OnToggleFace = function(FaceBit: number)
			ApplyActionResult(OptimizerActions.ToggleFace(SelectedParts, FaceBit))
		end,
		OnHoverFace = function(FaceBit: number?)
			if DockWidget.Enabled then
				FaceVisualizer.SetHoveredFace(FaceBit)
			end
		end,
		OnPresetMask = function(Mask: number, Label: string)
			ApplyActionResult(OptimizerActions.SetFaceMask(SelectedParts, Mask, Label))
		end,
		OnAutoCullFaces = function()
			ApplyActionResult(OptimizerActions.AutoCullCoveredFaces(SelectedParts))
		end,
		OnSetVisualMode = function(Mode: FaceVisualizer.VisualMode)
			FaceVisualizer.SetMode(Mode)
			if Menu ~= nil then
				Menu.SetStatus("X-Ray visualizer mode: " .. Mode)
			end
			RefreshAll()
		end,
		OnSetAlwaysOnTop = function(Enabled: boolean)
			FaceVisualizer.SetAlwaysOnTop(Enabled)
			if Menu ~= nil then
				Menu.SetStatus(if Enabled then "X-Ray through walls: ON" else "X-Ray through walls: OFF (depth occluded)")
			end
			RefreshAll()
		end,
		OnSetShowLabels = function(Enabled: boolean)
			FaceVisualizer.SetShowLabels(Enabled)
			RefreshAll()
		end,
		OnSetShadow = function(Enabled: boolean)
			ApplyActionResult(OptimizerActions.SetCastShadow(SelectedParts, Enabled))
		end,
		OnSetAnchored = function(Enabled: boolean)
			ApplyActionResult(OptimizerActions.SetAnchored(SelectedParts, Enabled))
		end,
		OnSnapAxisAligned = function()
			ApplyActionResult(OptimizerActions.SnapAxisAligned(SelectedParts))
		end,
		OnStripTextures = function()
			ApplyActionResult(OptimizerActions.StripTextures(SelectedParts))
		end,
		OnSetShape = function(ShapeMode: string)
			ApplyActionResult(OptimizerActions.SetShapeOverride(SelectedParts, ShapeMode))
		end,
		OnResetAll = function()
			ApplyActionResult(OptimizerActions.ResetAllAttributes(SelectedParts))
		end,
		OnExportEcsToBridge = function()
			if Menu ~= nil then
				Menu.SetStatus("Sending ECS buffers to 127.0.0.1:8080...")
			end
			const Result = EcsBridgeExporter.SendWorkspaceToLocalhost()
			if Menu ~= nil then
				Menu.SetStatus(Result.Message)
			end
		end,
	})
	RefreshAll()
end

-- ============================================================================
-- 2. EVENT WIRING & CLEAN TEARDOWN
-- ============================================================================

local function OnSelectionChanged()
	SelectedParts = CollectSelectedBaseParts()
	BindPartWatchers(SelectedParts)
	FaceVisualizer.SetHoveredFace(nil)
	RefreshAll()
end

table.insert(PluginConnections, ToggleButton.Click:Connect(function()
	DockWidget.Enabled = not DockWidget.Enabled
end))

table.insert(PluginConnections, DockWidget:GetPropertyChangedSignal("Enabled"):Connect(function()
	ToggleButton:SetActive(DockWidget.Enabled)
	RefreshAll()
end))

table.insert(PluginConnections, Selection.SelectionChanged:Connect(OnSelectionChanged))
table.insert(PluginConnections, ChangeHistoryService.OnUndo:Connect(QueueRefresh))
table.insert(PluginConnections, ChangeHistoryService.OnRedo:Connect(QueueRefresh))
table.insert(PluginConnections, CollectionService:GetInstanceAddedSignal(EngineAttributes.PlaneTag):Connect(QueueRefresh))
table.insert(PluginConnections, CollectionService:GetInstanceRemovedSignal(EngineAttributes.PlaneTag):Connect(QueueRefresh))

pcall(function()
	const StudioSettings = settings() :: any
	table.insert(PluginConnections, StudioSettings.Studio.ThemeChanged:Connect(MountMenu))
end)

table.insert(PluginConnections, plugin.Unloading:Connect(function()
	ClearPartWatchers()
	for _, Conn in ipairs(PluginConnections) do
		Conn:Disconnect()
	end
	table.clear(PluginConnections)
	FaceVisualizer.Destroy()
	if Menu ~= nil then
		Menu.Destroy()
		Menu = nil
	end
end))

ToggleButton:SetActive(DockWidget.Enabled)
SelectedParts = CollectSelectedBaseParts()
BindPartWatchers(SelectedParts)
MountMenu()
