--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Settings --
local INSERTION_SORT_THRESHOLD = RenderConfig.CleanerInsertionSortThreshold :: number

-- Variables --
local ViewSortHelper = {}

-- Functions --

local function insertionSortAscending(DepthsBuffer: buffer, IdsBuffer: buffer, Low: number, High: number)
	for i = Low + 1, High do
		const KeyOffset = i * 4 :: number
		const KeyDepth = buffer.readf32(DepthsBuffer, KeyOffset) :: number
		const PrevDepth = buffer.readf32(DepthsBuffer, KeyOffset - 4) :: number
		if PrevDepth < KeyDepth then
			continue
		end
		const KeyId = buffer.readu32(IdsBuffer, KeyOffset) :: number
		if PrevDepth == KeyDepth and buffer.readu32(IdsBuffer, KeyOffset - 4) <= KeyId then
			continue
		end
		local ScanIdx = i - 1 :: number
		while ScanIdx >= Low do
			const ScanOffset = ScanIdx * 4 :: number
			const ScanDepth = buffer.readf32(DepthsBuffer, ScanOffset) :: number
			if ScanDepth < KeyDepth then
				break
			end
			const ScanId = buffer.readu32(IdsBuffer, ScanOffset) :: number
			if ScanDepth == KeyDepth and ScanId <= KeyId then
				break
			end
			buffer.writef32(DepthsBuffer, ScanOffset + 4, ScanDepth)
			buffer.writeu32(IdsBuffer, ScanOffset + 4, ScanId)
			ScanIdx -= 1
		end
		const InsertOffset = (ScanIdx + 1) * 4 :: number
		buffer.writef32(DepthsBuffer, InsertOffset, KeyDepth)
		buffer.writeu32(IdsBuffer, InsertOffset, KeyId)
	end
end

local function partitionAscending(DepthsBuffer: buffer, IdsBuffer: buffer, Low: number, High: number): (number, number)
	const Mid = (Low + High) // 2 :: number
	const LowOff, MidOff, HighOff = Low * 4, Mid * 4, High * 4
	local dL, idL = buffer.readf32(DepthsBuffer, LowOff), buffer.readu32(IdsBuffer, LowOff)
	local dM, idM = buffer.readf32(DepthsBuffer, MidOff), buffer.readu32(IdsBuffer, MidOff)
	if dL > dM or (dL == dM and idL > idM) then dL, dM, idL, idM = dM, dL, idM, idL end
	local dH, idH = buffer.readf32(DepthsBuffer, HighOff), buffer.readu32(IdsBuffer, HighOff)
	if dL > dH or (dL == dH and idL > idH) then dL, dH, idL, idH = dH, dL, idH, idL end
	if dM > dH or (dM == dH and idM > idH) then dM, dH, idM, idH = dH, dM, idH, idM end
	buffer.writef32(DepthsBuffer, LowOff, dL); buffer.writeu32(IdsBuffer, LowOff, idL)
	buffer.writef32(DepthsBuffer, MidOff, dM); buffer.writeu32(IdsBuffer, MidOff, idM)
	buffer.writef32(DepthsBuffer, HighOff, dH); buffer.writeu32(IdsBuffer, HighOff, idH)

	const PivotDepth, PivotId = dM, idM
	local Left, Right = Low, High
	while Left <= Right do
		local LeftD = 0 :: number
		while Left <= High do
			LeftD = buffer.readf32(DepthsBuffer, Left * 4)
			if LeftD > PivotDepth or (LeftD == PivotDepth and buffer.readu32(IdsBuffer, Left * 4) >= PivotId) then break end
			Left += 1
		end
		local RightD = 0 :: number
		while Right >= Low do
			RightD = buffer.readf32(DepthsBuffer, Right * 4)
			if RightD < PivotDepth or (RightD == PivotDepth and buffer.readu32(IdsBuffer, Right * 4) <= PivotId) then break end
			Right -= 1
		end
		if Left <= Right then
			const LOff, ROff = Left * 4, Right * 4
			const LeftId, RightId = buffer.readu32(IdsBuffer, LOff), buffer.readu32(IdsBuffer, ROff)
			buffer.writef32(DepthsBuffer, LOff, RightD); buffer.writeu32(IdsBuffer, LOff, RightId)
			buffer.writef32(DepthsBuffer, ROff, LeftD); buffer.writeu32(IdsBuffer, ROff, LeftId)
			Left += 1; Right -= 1
		end
	end
	return Left, Right
end

--[=[
	In-place hybrid quicksort + insertion sort of `(DepthsBuffer, IdsBuffer)` in ascending depth order.
]=]
function ViewSortHelper.SortAscendingByDepth(
	DepthsBuffer: buffer, IdsBuffer: buffer, Count: number, StackBuffer: buffer
)
	if Count <= 1 then return end
	const MaxStackPairs = buffer.len(StackBuffer) // 8 :: number
	local Low, High, StackTop = 0, Count - 1, 0
	while true do
		if High - Low < INSERTION_SORT_THRESHOLD then
			if Low < High then insertionSortAscending(DepthsBuffer, IdsBuffer, Low, High) end
			if StackTop == 0 then return end
			StackTop -= 1
			const PopOff = StackTop * 8 :: number
			Low, High = buffer.readu32(StackBuffer, PopOff), buffer.readu32(StackBuffer, PopOff + 4)
			continue
		end
		const NextLeft, NextRight = partitionAscending(DepthsBuffer, IdsBuffer, Low, High)
		if (NextRight - Low) > (High - NextLeft) then
			if Low < NextRight and StackTop < MaxStackPairs then
				const PushOff = StackTop * 8 :: number
				buffer.writeu32(StackBuffer, PushOff, Low); buffer.writeu32(StackBuffer, PushOff + 4, NextRight)
				StackTop += 1
			end
			Low = NextLeft
		else
			if NextLeft < High and StackTop < MaxStackPairs then
				const PushOff = StackTop * 8 :: number
				buffer.writeu32(StackBuffer, PushOff, NextLeft); buffer.writeu32(StackBuffer, PushOff + 4, High)
				StackTop += 1
			end
			High = NextRight
		end
	end
end

--[=[
	Reloads `CleanerInsertionSortThreshold` from `RenderConfig`.
]=]
function ViewSortHelper.Reconfigure()
	INSERTION_SORT_THRESHOLD = RenderConfig.CleanerInsertionSortThreshold :: number
end

return ViewSortHelper
