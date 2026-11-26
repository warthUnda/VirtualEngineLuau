--!strict
--!native
--!optimize 2

return function()
	const SpecEnv = getfenv() :: {
		describe: (string, () -> ()) -> (),
		it: (string, () -> ()) -> (),
		expect: (any) -> any,
	}
	const describe = SpecEnv.describe
	const it = SpecEnv.it
	const expect = SpecEnv.expect

	-- Services --
	const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const RenderCore = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render"):WaitForChild("Core")

	-- Libraries --
	const TileRasterizerMath = require(RenderCore:WaitForChild("TileRasterizerMath"))

	describe("1. Pre-Shaded L1 Texture Cache & Hoisted Textured Span Fast Paths", function()
		it("should pre-bake fullbright, grayscale, and RGB-tinted textures and reuse cached buffers", function()
			const SrcTex = buffer.create(2 * 2 * 4)
			buffer.writeu32(SrcTex, 0, 0x004080C0)
			buffer.writeu32(SrcTex, 4, 0x00FFFFFF)
			buffer.writeu32(SrcTex, 8, 0x00000000)
			buffer.writeu32(SrcTex, 12, 0x002060A0)

			const FullbrightA = TileRasterizerMath.GetShadedTexture(SrcTex, 0xFFFFFFFF, 2, 2)
			const FullbrightB = TileRasterizerMath.GetShadedTexture(SrcTex, 0xFFFFFFFF, 2, 2)
			expect(FullbrightA).to.equal(FullbrightB)
			expect(buffer.readu32(FullbrightA, 0)).to.equal(0xFF4080C0)
			expect(buffer.readu32(FullbrightA, 4)).to.equal(0xFFFFFFFF)
			expect(buffer.readu32(FullbrightA, 8)).to.equal(0xFF000000)

			const GrayTex = TileRasterizerMath.GetShadedTexture(SrcTex, 0xFF808080, 2, 2)
			const GrayPx = buffer.readu32(GrayTex, 0)
			expect(bit32.rshift(GrayPx, 24)).to.equal(0xFF)
			expect(bit32.band(GrayPx, 0xFF)).to.be.near(0x60, 1)
			expect(bit32.band(bit32.rshift(GrayPx, 8), 0xFF)).to.be.near(0x40, 1)
			expect(bit32.band(bit32.rshift(GrayPx, 16), 0xFF)).to.be.near(0x20, 1)

			const TintedTex = TileRasterizerMath.GetShadedTexture(SrcTex, 0xFF4080FF, 2, 2)
			const TintPx = buffer.readu32(TintedTex, 4)
			expect(bit32.rshift(TintPx, 24)).to.equal(0xFF)
			expect(bit32.band(TintPx, 0xFF)).to.equal(255)
			expect(bit32.band(bit32.rshift(TintPx, 8), 0xFF)).to.be.near(0x80, 1)
			expect(bit32.band(bit32.rshift(TintPx, 16), 0xFF)).to.be.near(0x40, 1)
		end)

		it("should rasterize both in-bounds and clamped UV spans accurately under SkipZTest true and false", function()
			const CheckerTex = buffer.create(4 * 4 * 4)
			for y = 0, 3 do
				for x = 0, 3 do
					const Col = if (x + y) % 2 == 0 then 0xFF2288EE else 0xFFEE4422 :: number
					buffer.writeu32(CheckerTex, (y * 4 + x) * 4, Col)
				end
			end

			const PixA = buffer.create(16 * 16 * 4)
			const ZA = buffer.create(16 * 16 * 4)
			const PixB = buffer.create(16 * 16 * 4)
			const ZB = buffer.create(16 * 16 * 4)

			const InvArea = 1 / 256 :: number
			-- FullCover triangle with UVs extending from 0 to 8 (testing both in-bounds and clamped chunks)
			TileRasterizerMath.RasterizeTexturedTile({
				TileW = 16,
				TileH = 16,
				FullCover = true,
				SkipZTest = true,
				SkipZWrite = false,
				E0 = 256,
				E1 = 0,
				E2 = 0,
				E0StepX = -16,
				E1StepX = 16,
				E2StepX = 0,
				E0StepY = -16,
				E1StepY = 0,
				E2StepY = 16,
				SInvZ0 = 0.5 * InvArea,
				SInvZ1 = 0.5 * InvArea,
				SInvZ2 = 0.5 * InvArea,
				InvZOrigin = 0.5,
				InvZStepX = 0,
				InvZStepY = 0,
				SU0 = 0,
				SV0 = 0,
				SU1 = 8 * 0.5 * InvArea,
				SV1 = 0,
				SU2 = 0,
				SV2 = 8 * 0.5 * InvArea,
				PackedColor = 0xFFC0C0C0,
				ActiveTex = CheckerTex,
				TexWidth = 4,
				TexWMask = 3,
				TexHMask = 3,
				TilePixelBuf = PixA,
				TileZBuf = ZA,
			})
			TileRasterizerMath.RasterizeTexturedTile({
				TileW = 16,
				TileH = 16,
				FullCover = true,
				SkipZTest = false,
				SkipZWrite = false,
				E0 = 256,
				E1 = 0,
				E2 = 0,
				E0StepX = -16,
				E1StepX = 16,
				E2StepX = 0,
				E0StepY = -16,
				E1StepY = 0,
				E2StepY = 16,
				SInvZ0 = 0.5 * InvArea,
				SInvZ1 = 0.5 * InvArea,
				SInvZ2 = 0.5 * InvArea,
				InvZOrigin = 0.5,
				InvZStepX = 0,
				InvZStepY = 0,
				SU0 = 0,
				SV0 = 0,
				SU1 = 8 * 0.5 * InvArea,
				SV1 = 0,
				SU2 = 0,
				SV2 = 8 * 0.5 * InvArea,
				PackedColor = 0xFFC0C0C0,
				ActiveTex = CheckerTex,
				TexWidth = 4,
				TexWMask = 3,
				TexHMask = 3,
				TilePixelBuf = PixB,
				TileZBuf = ZB,
			})

			for Off = 0, 16 * 16 * 4 - 4, 4 do
				expect(buffer.readu32(PixA, Off)).to.equal(buffer.readu32(PixB, Off))
				expect(buffer.readf32(ZA, Off)).to.be.near(0.5, 1e-4)
			end

			-- Regression: ULP boundary near TexW (3.999999999999999) across 32px span must never overflow buffer
			const EdgePix = buffer.create(32 * 4)
			const EdgeZ = buffer.create(32 * 4)
			TileRasterizerMath.DrawPreShadedSpan({
				StartOffset = 0,
				EndOffset = 31 * 4,
				StartInvZ = 0.5,
				StartUOverZ = 0,
				StartVOverZ = 0,
				InvZStepX = 0,
				UOverZStepX = (3.999999999999999 * 0.5) / 16,
				VOverZStepX = (3.999999999999999 * 0.5) / 16,
				ShadedTex = CheckerTex,
				TexW = 4,
				TexH = 4,
				TexWMask = 3,
				TexHMask = 3,
				SkipZTest = true,
				SkipZWrite = false,
				PixelBuf = EdgePix,
				ZBuf = EdgeZ,
			})
			expect(buffer.readu32(EdgePix, 31 * 4) ~= 0).to.equal(true)
		end)

		it("should bypass Z-buffer writes on hoisted single-triangle SkipZWrite spans while preserving exact pixels", function()
			const SolidTex = buffer.create(2 * 2 * 4)
			for Off = 0, 12, 4 do
				buffer.writeu32(SolidTex, Off, 0xFF3377BB)
			end
			const TexPix = buffer.create(16 * 4)
			const TexZ = buffer.create(16 * 4)
			TileRasterizerMath.DrawPreShadedSpan({
				StartOffset = 0,
				EndOffset = 15 * 4,
				StartInvZ = 0.5,
				StartUOverZ = 0,
				StartVOverZ = 0,
				InvZStepX = 0,
				UOverZStepX = 0.05,
				VOverZStepX = 0.05,
				ShadedTex = SolidTex,
				TexW = 2,
				TexH = 2,
				TexWMask = 1,
				TexHMask = 1,
				SkipZTest = true,
				SkipZWrite = true,
				PixelBuf = TexPix,
				ZBuf = TexZ,
			})
			expect(buffer.readu32(TexPix, 0)).to.equal(0xFF3377BB)
			expect(buffer.readu32(TexPix, 15 * 4)).to.equal(0xFF3377BB)
			expect(buffer.readf32(TexZ, 0)).to.equal(0)
			expect(buffer.readf32(TexZ, 15 * 4)).to.equal(0)

			const UntexPix = buffer.create(8 * 8 * 4)
			const UntexZ = buffer.create(8 * 8 * 4)
			TileRasterizerMath.RasterizeUntexturedTile({
				TileW = 8,
				TileH = 8,
				FullCover = true,
				SkipZTest = true,
				SkipZWrite = true,
				E0 = 1,
				E1 = 1,
				E2 = 1,
				E0StepX = 0,
				E1StepX = 0,
				E2StepX = 0,
				E0StepY = 0,
				E1StepY = 0,
				E2StepY = 0,
				SInvZ0 = 0.5,
				SInvZ1 = 0,
				SInvZ2 = 0,
				InvZOrigin = 0.5,
				InvZStepX = 0,
				InvZStepY = 0,
				PackedColor = 0xFFAA5511,
				TilePixelBuf = UntexPix,
				TileZBuf = UntexZ,
			})
			expect(buffer.readu32(UntexPix, 0)).to.equal(0xFFAA5511)
			expect(buffer.readu32(UntexPix, 63 * 4)).to.equal(0xFFAA5511)
			expect(buffer.readf32(UntexZ, 0)).to.equal(0)
		end)

		it("should interpolate vertical U slopes accurately when SU2 differs from SV2", function()
			const GradTex = buffer.create(4 * 4 * 4)
			for Ty = 0, 3 do
				for Tx = 0, 3 do
					const Packed = bit32.bor(0xFF000000, bit32.lshift(Ty * 60, 8), Tx * 60) :: number
					buffer.writeu32(GradTex, (Ty * 4 + Tx) * 4, Packed)
				end
			end

			const Pix = buffer.create(16 * 16 * 4)
			const ZBuf = buffer.create(16 * 16 * 4)
			const InvArea = 1 / 256 :: number
			-- U varies vertically (SU2 = 4, SU1 = 0); V varies horizontally (SV1 = 4, SV2 = 0)
			TileRasterizerMath.RasterizeTexturedTile({
				TileW = 16,
				TileH = 16,
				FullCover = true,
				SkipZTest = true,
				SkipZWrite = true,
				E0 = 256,
				E1 = 0,
				E2 = 0,
				E0StepX = -16,
				E1StepX = 16,
				E2StepX = 0,
				E0StepY = -16,
				E1StepY = 0,
				E2StepY = 16,
				SInvZ0 = 0.5 * InvArea,
				SInvZ1 = 0.5 * InvArea,
				SInvZ2 = 0.5 * InvArea,
				InvZOrigin = 0.5,
				InvZStepX = 0,
				InvZStepY = 0,
				SU0 = 0,
				SV0 = 0,
				SU1 = 0,
				SV1 = 4 * 0.5 * InvArea,
				SU2 = 4 * 0.5 * InvArea,
				SV2 = 0,
				PackedColor = 0xFFFFFFFF,
				ActiveTex = GradTex,
				TexWidth = 4,
				TexWMask = 3,
				TexHMask = 3,
				TilePixelBuf = Pix,
				TileZBuf = ZBuf,
			})

			-- At (x=1, y=13): U ≈ 13/16 * 4 = 3.25 -> texX=3 (R=180), V ≈ 1/16 * 4 = 0.25 -> texY=0 (G=0)
			const PxBottomLeft = buffer.readu32(Pix, (13 * 16 + 1) * 4)
			expect(bit32.band(PxBottomLeft, 0xFF)).to.equal(180)
			expect(bit32.band(bit32.rshift(PxBottomLeft, 8), 0xFF)).to.equal(0)

			-- At (x=13, y=1): U ≈ 1/16 * 4 = 0.25 -> texX=0 (R=0), V ≈ 13/16 * 4 = 3.25 -> texY=3 (G=180)
			const PxTopRight = buffer.readu32(Pix, (1 * 16 + 13) * 4)
			expect(bit32.band(PxTopRight, 0xFF)).to.equal(0)
			expect(bit32.band(bit32.rshift(PxTopRight, 8), 0xFF)).to.equal(180)
		end)

		it("should handle quad-diagonal Hi-Z, sparse empty-tile coalescing, and small-triangle cache-pressure shading", function()
			const Width = 64 :: number
			const Height = 48 :: number
			const BandPix = buffer.create(Width * Height * 4)
			const UntexStride = TileRasterizerMath.UntexturedStride :: number
			const TexStride = TileRasterizerMath.TexturedStride :: number

			-- Front quad covering [16..31] x [16..31] split along diagonal (two half-tile tris at InvZ=0.8) + 2 occluded back tris at InvZ=0.2
			const UntexBuf = buffer.create(UntexStride * 4)
			local function WriteU(Slot: number, X0: number, Y0: number, X1: number, Y1: number, X2: number, Y2: number, InvZ: number, Col: number)
				const Off = Slot * UntexStride :: number
				const Area = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
				const SZ = InvZ / Area :: number
				buffer.writei16(UntexBuf, Off, X0); buffer.writei16(UntexBuf, Off + 2, Y0); buffer.writef32(UntexBuf, Off + 4, SZ)
				buffer.writei16(UntexBuf, Off + 8, X1); buffer.writei16(UntexBuf, Off + 10, Y1); buffer.writef32(UntexBuf, Off + 12, SZ)
				buffer.writei16(UntexBuf, Off + 16, X2); buffer.writei16(UntexBuf, Off + 18, Y2); buffer.writef32(UntexBuf, Off + 20, SZ)
				buffer.writeu32(UntexBuf, Off + 24, Col)
			end
			WriteU(0, 16, 16, 16, 32, 32, 16, 0.8, 0xFF11AA22)
			WriteU(1, 32, 32, 32, 16, 16, 32, 0.8, 0xFF11AA22)
			WriteU(2, 16, 16, 16, 32, 32, 32, 0.2, 0xFF0000FF)
			WriteU(3, 16, 16, 32, 32, 32, 16, 0.2, 0xFF0000FF)

			-- 20 small textured triangles with distinct shades (exceeding 16-slot cache) in [48..54] x [16..22]
			const SolidTex = buffer.create(4 * 4 * 4)
			for Off = 0, 60, 4 do
				buffer.writeu32(SolidTex, Off, 0xFF80A0C0)
			end
			const TexBuf = buffer.create(TexStride * 20)
			for i = 0, 19 do
				const Off = i * TexStride :: number
				const Shade = 80 + i * 8 :: number
				const ShadeCol = bit32.bor(0xFF000000, Shade, bit32.lshift(Shade, 8), bit32.lshift(Shade, 16)) :: number
				const InvZ = (0.95 - i * 0.01) / (6 * 6) :: number
				buffer.writei16(TexBuf, Off, 48); buffer.writei16(TexBuf, Off + 2, 16); buffer.writef32(TexBuf, Off + 4, InvZ); buffer.writef32(TexBuf, Off + 8, 0); buffer.writef32(TexBuf, Off + 12, 0)
				buffer.writei16(TexBuf, Off + 16, 48); buffer.writei16(TexBuf, Off + 18, 22); buffer.writef32(TexBuf, Off + 20, InvZ); buffer.writef32(TexBuf, Off + 24, 0); buffer.writef32(TexBuf, Off + 28, InvZ)
				buffer.writei16(TexBuf, Off + 32, 54); buffer.writei16(TexBuf, Off + 34, 16); buffer.writef32(TexBuf, Off + 36, InvZ); buffer.writef32(TexBuf, Off + 40, InvZ); buffer.writef32(TexBuf, Off + 44, 0)
				buffer.writeu32(TexBuf, Off + 48, ShadeCol)
				buffer.writeu32(TexBuf, Off + 52, 1)
			end

			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = UntexBuf,
				UntexBytes = UntexStride * 4,
				TexBuf = TexBuf,
				TexBytes = TexStride * 20,
				TextureBuffers = { [1] = SolidTex },
				TextureWidth = 4,
				TextureHeight = 4,
				ActiveWidth = Width,
				ActiveHeight = Height,
				BandPixelBuf = BandPix,
				BandStartY = 0,
				BandEndY = Height - 1,
			})

			-- Diagonal-covered tile pixels keep front green, never occluded red
			expect(buffer.readu32(BandPix, (18 * Width + 18) * 4)).to.equal(0xFF11AA22)
			expect(buffer.readu32(BandPix, (29 * Width + 29) * 4)).to.equal(0xFF11AA22)
			-- Frontmost small textured triangle (i=0, Shade=80 -> 81/256) wins over all 19 behind it
			const SmallTexPx = buffer.readu32(BandPix, (17 * Width + 49) * 4)
			expect(bit32.band(SmallTexPx, 0xFF)).to.be.near(math.floor(0xC0 * 81 / 256), 1)
			expect(bit32.band(bit32.rshift(SmallTexPx, 8), 0xFF)).to.be.near(math.floor(0xA0 * 81 / 256), 1)
			expect(bit32.band(bit32.rshift(SmallTexPx, 16), 0xFF)).to.be.near(math.floor(0x80 * 81 / 256), 1)
		end)
	end)
end
