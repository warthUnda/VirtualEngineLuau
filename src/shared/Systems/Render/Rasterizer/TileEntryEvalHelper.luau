--!strict
--!native
--!optimize 2

-- Imports --
const TileBinningHelper = require(script.Parent:WaitForChild("TileBinningHelper"))
const TileKernelHelper = require(script.Parent:WaitForChild("TileKernelHelper"))

-- Settings --
const TEXTURED_FLAG_BIT = TileBinningHelper.TexturedFlagBit :: number
const SETUP_FLAG_BIT = TileBinningHelper.SetupFlagBit :: number
const OFFSET_VALUE_MASK = TileBinningHelper.OffsetValueMask :: number

-- Variables --
const BinEntries = TileBinningHelper.BinEntries
const SetupUntexBuf = TileBinningHelper.SetupUntexBuf
const SetupTexBuf = TileBinningHelper.SetupTexBuf

local TileEntryEvalHelper = {}

-- Functions --

--[=[
	Evaluates and rasterizes the linked list of triangles binned into `[TileX0, TileY0]`.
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
	TilePixelBuf: buffer, TileZBuf: buffer
): (boolean, boolean)
	const DxMax, DyMax = TileW - 1, TileH - 1
	const TileX1, TileY1 = TileX0 + DxMax, TileY0 + DyMax
	const TileBytes = TileW * TileH * 4 :: number
	local HasDrawnInTile, DirectWritten = false, false
	local DrawnCount, TileMinZ, TileMaxZ = 0, 0, 0
	local EntryIdx = FirstEntry :: number

	while EntryIdx >= 0 do
		const EntryOff = EntryIdx * 8 :: number
		const PackedRef = buffer.readu32(BinEntries, EntryOff) :: number
		EntryIdx = buffer.readi32(BinEntries, EntryOff + 4)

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

		if HasSetup then
			const SBuf = if IsTex then SetupTexBuf else SetupUntexBuf
			E0SX, E1SX, E2SX = buffer.readi32(SBuf, PayloadOff), buffer.readi32(SBuf, PayloadOff + 4), buffer.readi32(SBuf, PayloadOff + 8)
			E0SY, E1SY, E2SY = buffer.readi32(SBuf, PayloadOff + 12), buffer.readi32(SBuf, PayloadOff + 16), buffer.readi32(SBuf, PayloadOff + 20)
			E0 = TileX0 * E0SX + TileY0 * E0SY + buffer.readi32(SBuf, PayloadOff + 24)
			E1 = TileX0 * E1SX + TileY0 * E1SY + buffer.readi32(SBuf, PayloadOff + 28)
			E2 = TileX0 * E2SX + TileY0 * E2SY + buffer.readi32(SBuf, PayloadOff + 32)
			if
				E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyMax * E0SY else 0) < 0
				or E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyMax * E1SY else 0) < 0
				or E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyMax * E2SY else 0) < 0
			then
				continue
			end

			const Dx0, Dy0 = TileX0 - buffer.readi16(SBuf, PayloadOff + 36), TileY0 - buffer.readi16(SBuf, PayloadOff + 38)
			InvZStepX, InvZStepY = buffer.readf64(SBuf, PayloadOff + 64), buffer.readf64(SBuf, PayloadOff + 72)
			InvZOrigin = buffer.readf64(SBuf, PayloadOff + 56) + Dx0 * InvZStepX + Dy0 * InvZStepY
			if InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyMax * InvZStepY else 0) <= TileMinZ then
				continue
			end

			TriMinX, TriMaxX = buffer.readi16(SBuf, PayloadOff + 40), buffer.readi16(SBuf, PayloadOff + 42)
			TriMinY, TriMaxY = buffer.readi16(SBuf, PayloadOff + 44), buffer.readi16(SBuf, PayloadOff + 46)
			PackedColor = buffer.readu32(SBuf, PayloadOff + 48)
			if IsTex then
				ActiveTex = TextureBuffers[buffer.readu32(SBuf, PayloadOff + 52)]
				if ActiveTex ~= nil then
					UStepX, UStepY = buffer.readf64(SBuf, PayloadOff + 88), buffer.readf64(SBuf, PayloadOff + 96)
					UOrigin = buffer.readf64(SBuf, PayloadOff + 80) + Dx0 * UStepX + Dy0 * UStepY
					VStepX, VStepY = buffer.readf64(SBuf, PayloadOff + 112), buffer.readf64(SBuf, PayloadOff + 120)
					VOrigin = buffer.readf64(SBuf, PayloadOff + 104) + Dx0 * VStepX + Dy0 * VStepY
				end
			end
		else
			const SrcBuf = if IsTex then TexBuf else UntexBuf
			const V1Off, V2Off = if IsTex then PayloadOff + 16 else PayloadOff + 8, if IsTex then PayloadOff + 32 else PayloadOff + 16
			const V0X, V0Y, SInvZ0 = buffer.readi16(SrcBuf, PayloadOff), buffer.readi16(SrcBuf, PayloadOff + 2), buffer.readf32(SrcBuf, PayloadOff + 4)
			const V1X, V1Y, SInvZ1 = buffer.readi16(SrcBuf, V1Off), buffer.readi16(SrcBuf, V1Off + 2), buffer.readf32(SrcBuf, V1Off + 4)
			const V2X, V2Y, SInvZ2 = buffer.readi16(SrcBuf, V2Off), buffer.readi16(SrcBuf, V2Off + 2), buffer.readf32(SrcBuf, V2Off + 4)
			E0SX, E1SX, E2SX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
			E0SY, E1SY, E2SY = V1X - V2X, V2X - V0X, V0X - V1X
			E0 = (TileX0 - V1X) * E0SX + (TileY0 - V1Y) * E0SY
			E1 = (TileX0 - V2X) * E1SX + (TileY0 - V2Y) * E1SY
			E2 = (TileX0 - V0X) * E2SX + (TileY0 - V0Y) * E2SY
			if
				E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyMax * E0SY else 0) < 0
				or E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyMax * E1SY else 0) < 0
				or E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyMax * E2SY else 0) < 0
			then
				continue
			end

			InvZOrigin = E0 * SInvZ0 + E1 * SInvZ1 + E2 * SInvZ2
			InvZStepX, InvZStepY = E0SX * SInvZ0 + E1SX * SInvZ1 + E2SX * SInvZ2, E0SY * SInvZ0 + E1SY * SInvZ1 + E2SY * SInvZ2
			if InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyMax * InvZStepY else 0) <= TileMinZ then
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

		local FullCover = false :: boolean
		if TriMinX <= TileX0 and TriMaxX >= TileX1 and TriMinY <= TileY0 and TriMaxY >= TileY1 then
			FullCover = (
				E0 + (if E0SX < 0 then DxMax * E0SX else 0) + (if E0SY < 0 then DyMax * E0SY else 0) >= 0
				and E1 + (if E1SX < 0 then DxMax * E1SX else 0) + (if E1SY < 0 then DyMax * E1SY else 0) >= 0
				and E2 + (if E2SX < 0 then DxMax * E2SX else 0) + (if E2SY < 0 then DyMax * E2SY else 0) >= 0
			)
		end

		const HasMoreEntries = (EntryIdx >= 0) :: boolean
		if not ExportZ and not HasDrawnInTile and FullCover and not HasMoreEntries then
			const DstStartOff = BandStripOff + TileX0 * 4 :: number
			if ActiveTex == nil then
				TileKernelHelper.WriteSolidTileDirectToBand(
					BandPixelBuf, DstStartOff, BandRowStride, TileW, TileH, PackedColor
				)
			else
				TileKernelHelper.WriteTexturedTileDirectToBand(
					BandPixelBuf, DstStartOff, BandRowStride, TileW, TileH,
					InvZOrigin, InvZStepX, InvZStepY, UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY,
					PackedColor, ActiveTex, TexW, TexH, TexWMask, TexHMask, TileZBuf
				)
			end
			DirectWritten = true
			break
		end

		const TriTileMaxZ = InvZOrigin + (if InvZStepX > 0 then DxMax * InvZStepX else 0) + (if InvZStepY > 0 then DyMax * InvZStepY else 0) :: number
		const TriTileMinZ = if HasDrawnInTile or FullCover
			then (InvZOrigin + (if InvZStepX < 0 then DxMax * InvZStepX else 0) + (if InvZStepY < 0 then DyMax * InvZStepY else 0))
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

		const RowMin, RowMax = math.max(0, TriMinY - TileY0), math.min(DyMax, TriMaxY - TileY0)
		const ColMin, ColMax = math.max(0, TriMinX - TileX0), math.min(DxMax, TriMaxX - TileX0)
		if ActiveTex ~= nil then
			TileKernelHelper.RasterizeTexturedTileImpl(
				TileW, TileH, FullCover, SkipZTest, SkipZWrite, E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY,
				InvZOrigin, InvZStepX, InvZStepY, UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY,
				RowMin, RowMax, ColMin, ColMax, PackedColor, ActiveTex, TexW, TexH, TexWMask, TexHMask, TilePixelBuf, TileZBuf
			)
		else
			TileKernelHelper.RasterizeUntexturedTileImpl(
				TileW, TileH, FullCover, SkipZTest, SkipZWrite, E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY,
				InvZOrigin, InvZStepX, InvZStepY, RowMin, RowMax, ColMin, ColMax, PackedColor, TilePixelBuf, TileZBuf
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

	return HasDrawnInTile, DirectWritten
end

return TileEntryEvalHelper
