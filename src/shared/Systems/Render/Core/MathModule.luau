--!strict
--!native
--!optimize 2

--[=[
	@class MathModule
	Low-level edge evaluation, Sutherland-Hodgman UV clipping, vertex projection,
	and scanline triangle rasterization helpers.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const TileRasterizerMath = require(script.Parent:WaitForChild("TileRasterizerMath"))

const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

const CachedSpanInput: TileRasterizerMath.SpanDrawInput = {
	StartOffset = 0,
	EndOffset = 0,
	StartInvZ = 0,
	StartUOverZ = 0,
	StartVOverZ = 0,
	InvZStepX = 0,
	UOverZStepX = 0,
	VOverZStepX = 0,
	ShadedTex = buffer.create(0),
	TexW = 1,
	TexH = 1,
	TexWMask = 0,
	TexHMask = 0,
	SkipZTest = false,
	SkipZWrite = false,
	PixelBuf = buffer.create(0),
	ZBuf = buffer.create(0),
}

local MathModule = {}

function MathModule.EdgeFunction(
	VertexAX: number, VertexAY: number,
	VertexBX: number, VertexBY: number,
	PointX: number, PointY: number
): number
	return (PointX - VertexAX) * (VertexBY - VertexAY) - (PointY - VertexAY) * (VertexBX - VertexAX)
end

function MathModule.IsVertexInside(Vertex: vector, GuardBandX: number, GuardBandY: number): boolean
	const DepthZ = Vertex.z :: number
	if DepthZ < NEAR_CLIP or DepthZ > FAR_CLIP then
		return false
	end
	return math.abs(Vertex.x) <= GuardBandX * DepthZ and math.abs(Vertex.y) <= GuardBandY * DepthZ
end

function MathModule.ProjectVertexUV(
	ProjectedVertices: buffer,
	Offset: number,
	Vertex: vector,
	TexCoordU: number,
	TexCoordV: number,
	FocalLength: number,
	HalfWidth: number,
	HalfHeight: number
)
	const InverseZ = 1 / Vertex.z :: number
	const Scale = InverseZ * FocalLength :: number
	buffer.writef32(ProjectedVertices, Offset, math.floor(Vertex.x * Scale + HalfWidth))
	buffer.writef32(ProjectedVertices, Offset + 4, math.floor(-Vertex.y * Scale + HalfHeight))
	buffer.writef32(ProjectedVertices, Offset + 8, InverseZ)
	buffer.writef32(ProjectedVertices, Offset + 12, TexCoordU)
	buffer.writef32(ProjectedVertices, Offset + 16, TexCoordV)
end

function MathModule.ClipPolygonUV(
	Input: buffer,
	InputCount: number,
	Output: buffer,
	PlaneNormal: vector,
	PlaneOffset: number
): number
	if InputCount == 0 then
		return 0
	end

	const Nx, Ny, Nz = PlaneNormal.x, PlaneNormal.y, PlaneNormal.z
	local OutputCount = 0 :: number
	const LastOffset = (InputCount - 1) * 24 :: number
	local PrevX = buffer.readf32(Input, LastOffset) :: number
	local PrevY = buffer.readf32(Input, LastOffset + 4) :: number
	local PrevZ = buffer.readf32(Input, LastOffset + 8) :: number
	local PrevU = buffer.readf32(Input, LastOffset + 12) :: number
	local PrevV = buffer.readf32(Input, LastOffset + 16) :: number
	local PrevDist = PrevX * Nx + PrevY * Ny + PrevZ * Nz + PlaneOffset :: number

	for i = 0, InputCount - 1 do
		const ReadOff = i * 24 :: number
		const CurX = buffer.readf32(Input, ReadOff) :: number
		const CurY = buffer.readf32(Input, ReadOff + 4) :: number
		const CurZ = buffer.readf32(Input, ReadOff + 8) :: number
		const CurU = buffer.readf32(Input, ReadOff + 12) :: number
		const CurV = buffer.readf32(Input, ReadOff + 16) :: number
		const CurDist = CurX * Nx + CurY * Ny + CurZ * Nz + PlaneOffset :: number
		const PrevIn = PrevDist >= 0 :: boolean
		const CurIn = CurDist >= 0 :: boolean

		if PrevIn ~= CurIn then
			const T = PrevDist / (PrevDist - CurDist) :: number
			const WriteOff = OutputCount * 24 :: number
			buffer.writef32(Output, WriteOff, PrevX + (CurX - PrevX) * T)
			buffer.writef32(Output, WriteOff + 4, PrevY + (CurY - PrevY) * T)
			buffer.writef32(Output, WriteOff + 8, PrevZ + (CurZ - PrevZ) * T)
			buffer.writef32(Output, WriteOff + 12, PrevU + (CurU - PrevU) * T)
			buffer.writef32(Output, WriteOff + 16, PrevV + (CurV - PrevV) * T)
			OutputCount += 1
		end
		if CurIn then
			const WriteOff = OutputCount * 24 :: number
			buffer.writef32(Output, WriteOff, CurX)
			buffer.writef32(Output, WriteOff + 4, CurY)
			buffer.writef32(Output, WriteOff + 8, CurZ)
			buffer.writef32(Output, WriteOff + 12, CurU)
			buffer.writef32(Output, WriteOff + 16, CurV)
			OutputCount += 1
		end
		PrevX, PrevY, PrevZ, PrevU, PrevV, PrevDist = CurX, CurY, CurZ, CurU, CurV, CurDist
	end

	return OutputCount
end

local function clipSpanEdge(RowEdgeWeight: number, EdgeStepX: number, SpanS: number, SpanE: number): (number, number)
	if EdgeStepX == 0 then
		if RowEdgeWeight < 0 then return 1, 0 end
		return SpanS, SpanE
	end
	if EdgeStepX > 0 then
		if RowEdgeWeight < 0 then
			return math.max(SpanS, (-RowEdgeWeight + EdgeStepX - 1) // EdgeStepX), SpanE
		end
		return SpanS, SpanE
	end
	if RowEdgeWeight < 0 then
		return 1, 0
	end
	return SpanS, math.min(SpanE, RowEdgeWeight // -EdgeStepX)
end

local function clipScanlineEdges(
	E0: number, E1: number, E2: number,
	E0StepX: number, E1StepX: number, E2StepX: number,
	MaxSpanOffsetX: number
): (number, number)
	local SpanS, SpanE = clipSpanEdge(E0, E0StepX, 0, MaxSpanOffsetX)
	if SpanS <= SpanE then SpanS, SpanE = clipSpanEdge(E1, E1StepX, SpanS, SpanE) end
	if SpanS <= SpanE then SpanS, SpanE = clipSpanEdge(E2, E2StepX, SpanS, SpanE) end
	return SpanS, SpanE
end

function MathModule.RasterizeTriangleSpan(
	Vertex0X: number, Vertex0Y: number, ScaledInverseZ0: number, ScaledUOverZ0: number, ScaledVOverZ0: number,
	Vertex1X: number, Vertex1Y: number, ScaledInverseZ1: number, ScaledUOverZ1: number, ScaledVOverZ1: number,
	Vertex2X: number, Vertex2Y: number, ScaledInverseZ2: number, ScaledUOverZ2: number, ScaledVOverZ2: number,
	PackedColor: number, TextureBuffer: buffer?, TextureWidth: number, TextureHeight: number,
	WIDTH: number, HEIGHT: number, RowStride: number, PixelBuffer: buffer, ZBuffer: buffer,
	BandStartY: number?, BandEndY: number?
): (number, number)
	const EffectiveBandStartY = BandStartY or 0 :: number
	const EffectiveBandEndY = BandEndY or (HEIGHT - 1) :: number
	const MinX = math.max(0, math.min(Vertex0X, Vertex1X, Vertex2X)) :: number
	const MaxX = math.min(WIDTH - 1, math.max(Vertex0X, Vertex1X, Vertex2X)) :: number
	const MinY = math.max(EffectiveBandStartY, math.min(Vertex0Y, Vertex1Y, Vertex2Y)) :: number
	const MaxY = math.min(EffectiveBandEndY, math.max(Vertex0Y, Vertex1Y, Vertex2Y)) :: number
	if MinX > MaxX or MinY > MaxY then
		return HEIGHT, -1
	end

	const E0StepX, E1StepX, E2StepX = Vertex2Y - Vertex1Y, Vertex0Y - Vertex2Y, Vertex1Y - Vertex0Y
	const E0StepY, E1StepY, E2StepY = Vertex1X - Vertex2X, Vertex2X - Vertex0X, Vertex0X - Vertex1X
	const InverseZStepX = E0StepX * ScaledInverseZ0 + E1StepX * ScaledInverseZ1 + E2StepX * ScaledInverseZ2 :: number

	local E0 = (MinX - Vertex1X) * E0StepX + (MinY - Vertex1Y) * E0StepY :: number
	local E1 = (MinX - Vertex2X) * E1StepX + (MinY - Vertex2Y) * E1StepY :: number
	local E2 = (MinX - Vertex0X) * E2StepX + (MinY - Vertex0Y) * E2StepY :: number
	const MaxSpanOffsetX = MaxX - MinX :: number
	local RowOffset = ((MinY - EffectiveBandStartY) * WIDTH + MinX) * 4 :: number

	if TextureBuffer then
		const SU0, SV0 = ScaledUOverZ0 * TextureWidth, ScaledVOverZ0 * TextureHeight
		const SU1, SV1 = ScaledUOverZ1 * TextureWidth, ScaledVOverZ1 * TextureHeight
		const SU2, SV2 = ScaledUOverZ2 * TextureWidth, ScaledVOverZ2 * TextureHeight
		const Span = CachedSpanInput
		Span.InvZStepX = InverseZStepX
		Span.UOverZStepX = E0StepX * SU0 + E1StepX * SU1 + E2StepX * SU2
		Span.VOverZStepX = E0StepX * SV0 + E1StepX * SV1 + E2StepX * SV2
		Span.ShadedTex = TileRasterizerMath.GetShadedTexture(TextureBuffer, PackedColor, TextureWidth, TextureHeight)
		Span.TexW, Span.TexH = TextureWidth, TextureHeight
		Span.TexWMask, Span.TexHMask = TextureWidth - 1, TextureHeight - 1
		Span.SkipZTest, Span.SkipZWrite = false, false
		Span.PixelBuf, Span.ZBuf = PixelBuffer, ZBuffer

		for _ = MinY, MaxY do
			const SpanS, SpanE = clipScanlineEdges(E0, E1, E2, E0StepX, E1StepX, E2StepX, MaxSpanOffsetX)
			if SpanS <= SpanE then
				Span.StartOffset = RowOffset + SpanS * 4
				Span.EndOffset = RowOffset + SpanE * 4
				Span.StartInvZ = E0 * ScaledInverseZ0 + E1 * ScaledInverseZ1 + E2 * ScaledInverseZ2 + SpanS * InverseZStepX
				Span.StartUOverZ = E0 * SU0 + E1 * SU1 + E2 * SU2 + SpanS * Span.UOverZStepX
				Span.StartVOverZ = E0 * SV0 + E1 * SV1 + E2 * SV2 + SpanS * Span.VOverZStepX
				TileRasterizerMath.DrawPreShadedSpan(Span)
			end
			E0 += E0StepY; E1 += E1StepY; E2 += E2StepY
			RowOffset += RowStride
		end
		return MinY, MaxY
	end

	for _ = MinY, MaxY do
		const SpanS, SpanE = clipScanlineEdges(E0, E1, E2, E0StepX, E1StepX, E2StepX, MaxSpanOffsetX)
		if SpanS <= SpanE then
			local CurZ = E0 * ScaledInverseZ0 + E1 * ScaledInverseZ1 + E2 * ScaledInverseZ2 + SpanS * InverseZStepX :: number
			for BufferOffset = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
				if CurZ > buffer.readf32(ZBuffer, BufferOffset) then
					buffer.writef32(ZBuffer, BufferOffset, CurZ)
					buffer.writeu32(PixelBuffer, BufferOffset, PackedColor)
				end
				CurZ += InverseZStepX
			end
		end
		E0 += E0StepY; E1 += E1StepY; E2 += E2StepY
		RowOffset += RowStride
	end

	return MinY, MaxY
end

return MathModule
