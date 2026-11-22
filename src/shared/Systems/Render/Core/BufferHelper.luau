--!strict
--!native
--!optimize 2

-- Configs --
-- fully transparent (alpha 0) so the sky gradient behind the ImageLabel shows through every pixel no triangle covers
-- (RenderConfig.ClearColorR/G/B aren't used anymore, the sky colors live in Sky.client)
const PACKED_CLEAR_COLOR = 0 :: number

-- Variables --
local ClearTemplateSize = 0 :: number
local ClearPixelTemplate: buffer? = nil

-- Tables --
local BufferHelper = {}

-- Functions --
-- ============================================================================
-- 1. FRAME CLEAR TEMPLATE HELPERS
-- ============================================================================

--[=[
	Ensures the pre-filled background clear pixel template buffer is allocated and sized.
	@param ByteLength number -- Total required byte capacity.
	@return buffer -- Pre-filled template buffer.
]=]
function BufferHelper.EnsureClearTemplate(ByteLength: number): buffer
	if ClearTemplateSize < ByteLength then
		local NewPixelTemplate = buffer.create(ByteLength) :: buffer
		for i = 0, ByteLength - 4, 4 do
			buffer.writeu32(NewPixelTemplate, i, PACKED_CLEAR_COLOR)
		end
		ClearPixelTemplate = NewPixelTemplate
		ClearTemplateSize = ByteLength
	end

	return ClearPixelTemplate :: buffer
end

return BufferHelper