local SettingsComponent = {}

function SettingsComponent.WriteSettings(Id: number, BitfieldBuffer: buffer, Bitfield: number?)
	local BitField = Bitfield
		or bit32.bor(
			bit32.lshift(1, 0),
			bit32.lshift(1, 1),
			bit32.lshift(1, 2),
			bit32.lshift(0, 3),
			bit32.lshift(1, 4),
			bit32.lshift(0, 5),
			bit32.lshift(1, 6),
			bit32.lshift(1, 7),
			bit32.lshift(0, 8),
			bit32.lshift(0, 9),
			bit32.lshift(1, 10),
			bit32.lshift(0, 11),
			bit32.lshift(1, 12),
			bit32.lshift(0, 13),
			bit32.lshift(0, 14),
			bit32.lshift(1, 15),
			bit32.lshift(0, 16),
			bit32.lshift(0, 17),
			bit32.lshift(1, 18),
			bit32.lshift(0, 19),
			bit32.lshift(1, 20),
			bit32.lshift(0, 21),
			bit32.lshift(0, 22),
			bit32.lshift(1, 23),
			bit32.lshift(0, 24),
			bit32.lshift(1, 25),
			bit32.lshift(0, 26),
			bit32.lshift(0, 27),
			bit32.lshift(1, 28),
			bit32.lshift(0, 29),
			bit32.lshift(0, 30),
			bit32.lshift(0, 31)
		)

	buffer.writeu32(BitfieldBuffer, (Id - 1) * 4, BitField)
end

return SettingsComponent
