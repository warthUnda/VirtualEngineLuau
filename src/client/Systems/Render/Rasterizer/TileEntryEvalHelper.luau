--!strict
--!optimize 2

--[=[
	@class TileEntryEvalHelper
	Evaluates binned 64-byte triangle chunk chains per tile and dispatches direct-to-band
	or L1-tile-buffered scanline rasterization kernels.
]=]

-- Libraries --
const TileBinningHelper = require(script.Parent:WaitForChild("TileBinningHelper"))
const TileKernelHelper = require(script.Parent:WaitForChild("TileKernelHelper"))

-- Configs --
const TEXTURED_FLAG_BIT = TileBinningHelper.TexturedFlagBit :: number
const SETUP_FLAG_BIT = TileBinningHelper.SetupFlagBit :: number
const OFFSET_VALUE_MASK = TileBinningHelper.OffsetValueMask :: number
const CHUNK_STRIDE = TileBinningHelper.ChunkStride :: number

-- Tables --
local TileEntryEvalHelper = {}

-- Functions --
-- ============================================================================
-- 1. TILE CHAIN EVALUATION & RASTERIZATION
-- ============================================================================

--[=[
	Evaluates and rasterizes the 64-byte chunk chain of triangles binned into `[TileX0, TileY0]`.
	@param FirstEntry number -- Head chunk index from `TileHead` (`-1` if empty).
	@param TileX0 number -- Inclusive tile start X in pixels.
	@param TileY0 number -- Inclusive tile start Y in scanlines.
	@param TileW number -- Active tile width in pixels.
	@param TileH number -- Active tile height in scanlines.
	@param BandPixelBuf buffer -- Packed odd-row band pixel destination buffer.
	@param BandStripOff number -- Byte offset of this tile strip within `BandPixelBuf`.
	@param BandRowStride number -- Byte stride between consecutive packed odd rows.
	@param ExportZ boolean -- Whether to preserve and export tile depth into `TileZBuf`.
	@param UntexBuf buffer -- Staged untextured triangle stream.
	@param TexBuf buffer -- Staged textured triangle stream.
	@param TextureBuffers { [number]: buffer } -- Map of `TextureId -> RGBA buffer`.
	@param TexW number -- Texture width in texels.
	@param TexH number -- Texture height in texels.
	@param TexWMask number -- `TexW - 1` wrapping mask.
	@param TexHMask number -- `TexH - 1` wrapping mask.
	@param TilePixelBuf buffer -- L1-resident tile pixel scratch buffer.
	@param TileZBuf buffer -- L1-resident tile inverse-Z scratch buffer.
	@param FieldPhase number? -- Optional interlace field phase (`0` -> `Y % 4 == 1`, `1` -> `Y % 4 == 3`; `nil` -> all odd rows).
	@return (boolean, boolean) -- `(HasDrawnInTile, DirectWritten)`.
]=]
function TileEntryEvalHelper.RasterizeTileChain(
	FirstEntry: number,
	TileX0: number, TileY0: number,
	TileW: number, TileH: number,
	BandPixelBuf: buffer, BandStripOff: number, BandRowStride: number,
	ExportZ: boolean,
	UntexBuf: buffer, TexBuf: buffer,
	TextureBuffers: { [number]: buffer },
	TexW: number, TexH: number, TexWMask: number, TexHMask: number,
	TilePixelBuf: buffer, TileZBuf: buffer,
	FieldPhase: number?
): (boolean, boolean)
	const StepShift = (if FieldPhase ~= nil then 2 else 1) :: number
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const RowStep = (if FieldPhase ~= nil then 4 else 2) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number

	const DxMax = (TileW - 1) :: number
	const TileY1 = (TileY0 + TileH - 1) :: number
	const TileFirstOddY = (TileY0 + bit32.band(TargetRem - TileY0, StepMask)) :: number
	const TileLastOddY = (TileY1 - bit32.band(TileY1 - TargetRem, StepMask)) :: number
	if TileFirstOddY > TileLastOddY then
		return false, false
	end
	const TileOddH = (bit32.rshift(TileLastOddY - TileFirstOddY, StepShift) + 1) :: number
	const DyOddMax = (TileLastOddY - TileFirstOddY) :: number
	const TileX1 = (TileX0 + DxMax) :: number
	const TileBytes = (TileW * TileOddH * 4) :: number
	const BinEntries = TileBinningHelper.BinEntries
	const SetupUntexBuf = TileBinningHelper.SetupUntexBuf
	const SetupTexBuf = TileBinningHelper.SetupTexBuf
	local HasDrawnInTile, DirectWritten = false, false
	local DrawnCount, TileMinZ, TileMaxZ = 0, 0, 0
	local ChunkIdx = FirstEntry :: number

	while ChunkIdx >= 0 do
		const ChunkBase = ChunkIdx * CHUNK_STRIDE :: number
		const NextChunk = buffer.readi32(BinEntries, ChunkBase) :: number
		const SlotCount = buffer.readu32(BinEntries, ChunkBase + 4) :: number
		ChunkIdx = NextChunk

		for Slot = SlotCount - 1, 0, -1 do
			const PackedRef = buffer.readu32(BinEntries, ChunkBase + 8 + Slot * 4) :: number
			const IsTex = bit32.btest(PackedRef, TEXTURED_FLAG_BIT)
			const HasSetup = bit32.btest(PackedRef, SETUP_FLAG_BIT)
			const PayloadOff = bit32.band(PackedRef, OFFSET_VALUE_MASK) :: number

			local E0SX: number, E1SX: number, E2SX: number
			local E0SY: number, E1SY: number, E2SY: number
			local E0: number, E1: number, E2: number
			local InvZOrigin: number, InvZStepX: number, InvZStepY: number
			local TriMinX: number, TriMaxX: number, TriMinY: number, TriMaxY: number
			local PackedColor: number
			local ActiveTex: buffer? = nil
			local UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY = 0, 0, 0, 0, 0, 0

			if HasSetup and not IsTex then
				E0SX, E1SX, E2SX = buffer.readi16(SetupUntexBuf, PayloadOff), buffer.readi16(SetupUntexBuf, PayloadOff + 2), buffer.readi16(SetupUntexBuf, PayloadOff + 4)
				E0SY, E1SY, E2SY = buffer.readi16(SetupUntexBuf, PayloadOff + 6), buffer.readi16(SetupUntexBuf, PayloadOff + 8), buffer.readi16(SetupUntexBuf, PayloadOff + 10)
				E0 = TileX0 * E0SX + TileFirstOddY * E0SY + buffer.readi32(SetupUntexBuf, PayloadOff + 12)
				E1 = TileX0 * E1SX + TileFirstOddY * E1SY + buffer.readi32(SetupUntexBuf, PayloadOff + 16)
				E2 = TileX0 * E2SX + TileFirstOddY * E2SY + buffer.readi32(SetupUntexBuf, PayloadOff + 20)
				if
					E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyOddMax * E0SY else 0) < 0
					or E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyOddMax * E1SY else 0) < 0
					or E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyOddMax * E2SY else 0) < 0
				then
					continue
				end
				const Dx0, Dy0 = TileX0 - buffer.readi16(SetupUntexBuf, PayloadOff + 24), TileFirstOddY - buffer.readi16(SetupUntexBuf, PayloadOff + 26)
				InvZStepX, InvZStepY = buffer.readf64(SetupUntexBuf, PayloadOff + 48), buffer.readf64(SetupUntexBuf, PayloadOff + 56)
				InvZOrigin = buffer.readf64(SetupUntexBuf, PayloadOff + 40) + Dx0 * InvZStepX + Dy0 * InvZStepY
				if InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyOddMax * InvZStepY else 0) <= TileMinZ then
					continue
				end
				TriMinX, TriMaxX = buffer.readi16(SetupUntexBuf, PayloadOff + 28), buffer.readi16(SetupUntexBuf, PayloadOff + 30)
				TriMinY, TriMaxY = buffer.readi16(SetupUntexBuf, PayloadOff + 32), buffer.readi16(SetupUntexBuf, PayloadOff + 34)
				PackedColor = buffer.readu32(SetupUntexBuf, PayloadOff + 36)
			elseif HasSetup then
				E0SX, E1SX, E2SX = buffer.readi32(SetupTexBuf, PayloadOff), buffer.readi32(SetupTexBuf, PayloadOff + 4), buffer.readi32(SetupTexBuf, PayloadOff + 8)
				E0SY, E1SY, E2SY = buffer.readi32(SetupTexBuf, PayloadOff + 12), buffer.readi32(SetupTexBuf, PayloadOff + 16), buffer.readi32(SetupTexBuf, PayloadOff + 20)
				E0 = TileX0 * E0SX + TileFirstOddY * E0SY + buffer.readi32(SetupTexBuf, PayloadOff + 24)
				E1 = TileX0 * E1SX + TileFirstOddY * E1SY + buffer.readi32(SetupTexBuf, PayloadOff + 28)
				E2 = TileX0 * E2SX + TileFirstOddY * E2SY + buffer.readi32(SetupTexBuf, PayloadOff + 32)
				if
					E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyOddMax * E0SY else 0) < 0
					or E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyOddMax * E1SY else 0) < 0
					or E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyOddMax * E2SY else 0) < 0
				then
					continue
				end
				const Dx0, Dy0 = TileX0 - buffer.readi16(SetupTexBuf, PayloadOff + 36), TileFirstOddY - buffer.readi16(SetupTexBuf, PayloadOff + 38)
				InvZStepX, InvZStepY = buffer.readf64(SetupTexBuf, PayloadOff + 64), buffer.readf64(SetupTexBuf, PayloadOff + 72)
				InvZOrigin = buffer.readf64(SetupTexBuf, PayloadOff + 56) + Dx0 * InvZStepX + Dy0 * InvZStepY
				if InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyOddMax * InvZStepY else 0) <= TileMinZ then
					continue
				end
				TriMinX, TriMaxX = buffer.readi16(SetupTexBuf, PayloadOff + 40), buffer.readi16(SetupTexBuf, PayloadOff + 42)
				TriMinY, TriMaxY = buffer.readi16(SetupTexBuf, PayloadOff + 44), buffer.readi16(SetupTexBuf, PayloadOff + 46)
				PackedColor = buffer.readu32(SetupTexBuf, PayloadOff + 48)
				ActiveTex = TextureBuffers[buffer.readu32(SetupTexBuf, PayloadOff + 52)]
				if ActiveTex ~= nil then
					UStepX, UStepY = buffer.readf64(SetupTexBuf, PayloadOff + 88), buffer.readf64(SetupTexBuf, PayloadOff + 96)
					UOrigin = buffer.readf64(SetupTexBuf, PayloadOff + 80) + Dx0 * UStepX + Dy0 * UStepY
					VStepX, VStepY = buffer.readf64(SetupTexBuf, PayloadOff + 112), buffer.readf64(SetupTexBuf, PayloadOff + 120)
					VOrigin = buffer.readf64(SetupTexBuf, PayloadOff + 104) + Dx0 * VStepX + Dy0 * VStepY
				end
			else
				const SrcBuf = if IsTex then TexBuf else UntexBuf
				const V1Off, V2Off = if IsTex then PayloadOff + 16 else PayloadOff + 8, if IsTex then PayloadOff + 32 else PayloadOff + 16
				const V0X, V0Y, SInvZ0 = buffer.readi16(SrcBuf, PayloadOff), buffer.readi16(SrcBuf, PayloadOff + 2), buffer.readf32(SrcBuf, PayloadOff + 4)
				const V1X, V1Y, SInvZ1 = buffer.readi16(SrcBuf, V1Off), buffer.readi16(SrcBuf, V1Off + 2), buffer.readf32(SrcBuf, V1Off + 4)
				const V2X, V2Y, SInvZ2 = buffer.readi16(SrcBuf, V2Off), buffer.readi16(SrcBuf, V2Off + 2), buffer.readf32(SrcBuf, V2Off + 4)
				E0SX, E1SX, E2SX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
				E0SY, E1SY, E2SY = V1X - V2X, V2X - V0X, V0X - V1X
				E0 = (TileX0 - V1X) * E0SX + (TileFirstOddY - V1Y) * E0SY
				E1 = (TileX0 - V2X) * E1SX + (TileFirstOddY - V2Y) * E1SY
				E2 = (TileX0 - V0X) * E2SX + (TileFirstOddY - V0Y) * E2SY
				if
					E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyOddMax * E0SY else 0) < 0
					or E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyOddMax * E1SY else 0) < 0
					or E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyOddMax * E2SY else 0) < 0
				then
					continue
				end

				InvZOrigin = E0 * SInvZ0 + E1 * SInvZ1 + E2 * SInvZ2
				InvZStepX, InvZStepY = E0SX * SInvZ0 + E1SX * SInvZ1 + E2SX * SInvZ2, E0SY * SInvZ0 + E1SY * SInvZ1 + E2SY * SInvZ2
				if InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyOddMax * InvZStepY else 0) <= TileMinZ then
					continue
				end

				TriMinX, TriMaxX, TriMinY, TriMaxY = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X), math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
				if IsTex then
					PackedColor = buffer.readu32(TexBuf, PayloadOff + 48)
					ActiveTex = TextureBuffers[buffer.readu32(TexBuf, PayloadOff + 52)]
					if ActiveTex ~= nil then
						const SU0, SV0 = buffer.readf32(TexBuf, PayloadOff + 8) * TexW, buffer.readf32(TexBuf, PayloadOff + 12) * TexH
						const SU1, SV1 = buffer.readf32(TexBuf, PayloadOff + 24) * TexW, buffer.readf32(TexBuf, PayloadOff + 28) * TexH
						const SU2, SV2 = buffer.readf32(TexBuf, PayloadOff + 40) * TexW, buffer.readf32(TexBuf, PayloadOff + 44) * TexH
						UOrigin = E0 * SU0 + E1 * SU1 + E2 * SU2
						UStepX, UStepY = E0SX * SU0 + E1SX * SU1 + E2SX * SU2, E0SY * SU0 + E1SY * SU1 + E2SY * SU2
						VOrigin = E0 * SV0 + E1 * SV1 + E2 * SV2
						VStepX, VStepY = E0SX * SV0 + E1SX * SV1 + E2SX * SV2, E0SY * SV0 + E1SY * SV1 + E2SY * SV2
					end
				else
					PackedColor = buffer.readu32(UntexBuf, PayloadOff + 24)
				end
			end

			const ClampedMinY = math.max(TileFirstOddY, TriMinY) :: number
			const ClampedMaxY = math.min(TileLastOddY, TriMaxY) :: number
			const FirstTriOddY = (ClampedMinY + bit32.band(TargetRem - ClampedMinY, StepMask)) :: number
			if FirstTriOddY > ClampedMaxY then
				continue
			end

			local FullCover = false :: boolean
			if TriMinX <= TileX0 and TriMaxX >= TileX1 and TriMinY <= TileFirstOddY and TriMaxY >= TileLastOddY then
				FullCover = (
					E0 + (if E0SX < 0 then DxMax * E0SX else 0) + (if E0SY < 0 then DyOddMax * E0SY else 0) >= 0
					and E1 + (if E1SX < 0 then DxMax * E1SX else 0) + (if E1SY < 0 then DyOddMax * E1SY else 0) >= 0
					and E2 + (if E2SX < 0 then DxMax * E2SX else 0) + (if E2SY < 0 then DyOddMax * E2SY else 0) >= 0
				)
			end

			const InvZStepYRow = (InvZStepY * RowStep) :: number
			const HasMoreEntries = ((Slot > 0) or (NextChunk >= 0)) :: boolean
			if not ExportZ and not HasDrawnInTile and FullCover and not HasMoreEntries then
				const DstStartOff = (BandStripOff + TileX0 * 4) :: number
				if ActiveTex == nil then
					TileKernelHelper.WriteSolidTileDirectToBand(
						BandPixelBuf, DstStartOff, BandRowStride, TileW, TileOddH, PackedColor
					)
				else
					TileKernelHelper.WriteTexturedTileDirectToBand(
						BandPixelBuf, DstStartOff, BandRowStride, TileW, TileOddH,
						InvZOrigin, InvZStepX, InvZStepYRow, UOrigin, UStepX, UStepY * RowStep, VOrigin, VStepX, VStepY * RowStep,
						PackedColor, ActiveTex, TexW, TexH, TexWMask, TexHMask, TileZBuf
					)
				end
				DirectWritten = true
				ChunkIdx = -1
				break
			end

			const TriTileMaxZ = InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyOddMax * InvZStepY else 0) :: number
			const TriTileMinZ = if HasDrawnInTile or FullCover
				then (InvZOrigin + (if InvZStepX < 0 then DxMax * InvZStepX else 0) + (if InvZStepY < 0 then DyOddMax * InvZStepY else 0))
				else 0 :: number
			const SkipZTest = if not HasDrawnInTile then true else (TriTileMinZ > TileMaxZ)
			const SkipZWrite = (not HasMoreEntries) and (not ExportZ)
			if not HasDrawnInTile then
				if not FullCover then
					buffer.fill(TilePixelBuf, 0, 0, TileBytes)
				end
				if (HasMoreEntries or ExportZ) and not FullCover then
					buffer.fill(TileZBuf, 0, 0, TileBytes)
				end
				HasDrawnInTile = true
			end

			const RowMin = bit32.rshift(FirstTriOddY - TileFirstOddY, StepShift) :: number
			const RowMax = bit32.rshift(ClampedMaxY - TileFirstOddY, StepShift) :: number
			const ColMin, ColMax = math.max(0, TriMinX - TileX0), math.min(DxMax, TriMaxX - TileX0)
			if ActiveTex ~= nil then
				TileKernelHelper.RasterizeTexturedTileImpl(
					TileW, TileOddH, FullCover, SkipZTest, SkipZWrite, E0, E1, E2, E0SX, E1SX, E2SX,
					E0SY * RowStep, E1SY * RowStep, E2SY * RowStep,
					InvZOrigin, InvZStepX, InvZStepYRow, UOrigin, UStepX, UStepY * RowStep, VOrigin, VStepX, VStepY * RowStep,
					RowMin, RowMax, ColMin, ColMax, PackedColor, ActiveTex, TexW, TexH, TexWMask, TexHMask, TilePixelBuf, TileZBuf
				)
			else
				TileKernelHelper.RasterizeUntexturedTileImpl(
					TileW, TileOddH, FullCover, SkipZTest, SkipZWrite, E0, E1, E2, E0SX, E1SX, E2SX,
					E0SY * RowStep, E1SY * RowStep, E2SY * RowStep,
					InvZOrigin, InvZStepX, InvZStepYRow, RowMin, RowMax, ColMin, ColMax, PackedColor, TilePixelBuf, TileZBuf
				)
			end

			DrawnCount += 1
			if TriTileMaxZ > TileMaxZ then
				TileMaxZ = TriTileMaxZ
			end
			if FullCover and TriTileMinZ > TileMinZ then
				TileMinZ = TriTileMinZ
			elseif HasMoreEntries and TileMaxZ > TileMinZ and (DrawnCount == 2 or DrawnCount == 4) then
				const ScannedMin = TileKernelHelper.ComputeTileZMin(TileZBuf, TileBytes)
				if ScannedMin > TileMinZ then
					TileMinZ = ScannedMin
				end
			end
		end
	end

	return HasDrawnInTile, DirectWritten
end

return TileEntryEvalHelper
