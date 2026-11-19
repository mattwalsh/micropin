-- Exercise the paths compacted with undocumented 8085 instructions:
-- cabinet/reflex/playfield PCHL dispatch, timer dispatch, reflex score/sound
-- lookup, and the cup lamp/bonus lookup helpers.
local frame = 0
local controls = manager.machine.ioport.ports[":X4"]
local playfield = manager.machine.ioport.ports[":PF"]
local cups = manager.machine.ioport.ports[":CUP"]
local coin = controls:field(0x10)
local start = controls:field(0x80)
local launch = playfield:field(0x04)
local bumper = playfield:field(0x02)
local cup_1 = cups:field(0x01)
local program = manager.machine.devices[":v2cpu"].spaces["program"]

local function score_signature()
	local bytes = {}
	for address = 0x2363, 0x2369 do
		bytes[#bytes + 1] = string.format("%02x", program:read_u8(address))
	end
	return table.concat(bytes)
end

local function bonus_signature()
	local bytes = {}
	for address = 0x235b, 0x2362 do
		bytes[#bytes + 1] = string.format("%02x", program:read_u8(address))
	end
	return table.concat(bytes)
end

local initial_score = ""
local bumper_score = ""
local initial_bonus = ""
local cup_lamps_a = 0
local cup_lamps_b = 0

emu.register_frame_done(function()
	frame = frame + 1
	if frame == 180 then coin:set_value(1)
	elseif frame == 185 then coin:clear_value()
	elseif frame == 300 then start:set_value(1)
	elseif frame == 305 then start:clear_value()
	elseif frame == 720 then launch:set_value(1)
	elseif frame == 725 then launch:clear_value()
	elseif frame == 900 then
		initial_score = score_signature()
	elseif frame == 950 then bumper:set_value(1)
	elseif frame == 955 then bumper:clear_value()
	elseif frame == 1100 then
		bumper_score = score_signature()
		initial_bonus = bonus_signature()
		cup_lamps_a = program:read_u8(0x21cd)
		cup_lamps_b = program:read_u8(0x21d2)
	elseif frame == 1150 then cup_1:set_value(1)
	elseif frame == 1155 then cup_1:clear_value()
	elseif frame == 1450 then
		local final_score = score_signature()
		local final_bonus = bonus_signature()
		local final_a = program:read_u8(0x21cd)
		local final_b = program:read_u8(0x21d2)
		-- The PF 0x02 test contact is the stock 25-point bumper.  Checking the
		-- exact packed score catches stale raw ROM pointers in REFLEX_SCORE_TABLE.
		local bumper_ok = initial_score == "00000000000000"
			and bumper_score == "25000000000000"
		local cup_ok = final_a == (cup_lamps_a & 0xef)
			and final_b == (cup_lamps_b & 0xef)
		local bonus_ok = final_bonus ~= initial_bonus
		local passed = bumper_ok and cup_ok and bonus_ok
		emu.print_error(string.format(
			"undocumented-opcode smoke: %s score=%s>%s>%s bonus=%s>%s cup=%02x/%02x>%02x/%02x",
			passed and "PASS" or "FAIL", initial_score, bumper_score, final_score,
			initial_bonus, final_bonus,
			cup_lamps_a, cup_lamps_b, final_a, final_b))
	end
end, "micropin_undocumented_opcode_smoke")
