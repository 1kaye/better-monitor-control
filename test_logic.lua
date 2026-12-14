local logic = dofile("/home/ikaye/Projects/better-monitor-control/logic.luau")

-- 1. logicalSize
local w, h = logic.logicalSize({ pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25 })
assert(w == 1536 and h == 864, "expected 1536x864, got " .. w .. "x" .. h)

-- 2. placeRelative (left, right, top, bottom, swap + align)
local function makePair()
	return {
		{ name = "eDP-1", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25, x = 0, y = 0 },
		{ name = "HDMI-A-1", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25, x = 1536, y = 0 },
	}
end

local m = makePair()
assert(logic.placeRelative(m, "HDMI-A-1", "eDP-1", "left", "center"))
assert(m[2].x == 0 and m[1].x == 1536 and m[1].y == 0 and m[2].y == 0, "left snap failed")

m = makePair()
assert(logic.placeRelative(m, "HDMI-A-1", "eDP-1", "top", "center"))
assert(m[2].y == 0 and m[1].y == 864 and m[1].x == 0 and m[2].x == 0, "top snap failed")
assert(logic.layoutAxis(m) == "vertical", "axis should be vertical")

m = makePair()
assert(logic.placeRelative(m, "HDMI-A-1", "eDP-1", "bottom", "start"))
assert(m[1].y == 0 and m[2].y == 864, "bottom snap failed")

-- 3. repackAfterScale (change eDP-1 from 1.25x to 1x -> width 1920, HDMI-A-1 must shift to x=1920)
m = makePair()
m[1].scaleFactor = 1
logic.repackAfterScale(m)
assert(m[1].x == 0 and m[2].x == 1920, "repack after scale failed: HDMI x=" .. m[2].x)

-- 4. patchUmbrielConfig (existing + new section, preserve comments & unrelated keys)
local sample = [[
# header comment
[output.eDP-1]
mode = "1920x1080@60"
scale = 1.25
workspaces = 5

[output.HDMI-A-1]
mode = "1920x1080@144"
scale = 1.25
]]
local patched = logic.patchUmbrielConfig(sample, {
	["eDP-1"] = { scale = 1.5, position = { 1536, 0 } },
	["HDMI-A-1"] = { position = { 0, 0 } },
	["DP-1"] = { scale = 2, position = { 3000, 0 } },
})
assert(patched:find("# header comment", 1, true), "comment lost")
assert(patched:find("scale = 1.5", 1, true), "eDP-1 scale not updated")
assert(patched:find("position = %[1536, 0%]"), "eDP-1 position not inserted")
assert(patched:find("position = %[0, 0%]"), "HDMI-A-1 position not inserted")
assert(patched:find("%[output%.DP%-1%]"), "new output section not appended")
assert(patched:find("scale = 2.0", 1, true), "DP-1 scale not formatted as float")

-- 5. mode patching & parseOutputRates
local modePatched = logic.patchUmbrielConfig(sample, { ["HDMI-A-1"] = { mode = "1920x1080@120" } })
assert(modePatched:find('mode = "1920x1080@120"', 1, true), "mode not updated")

local outputsSample = [[
eDP-1 "Panel (eDP-1)"
  Enabled: yes
  Modes:
    1920x1080 @ 59.934 Hz (preferred, current)
    1920x1080 @ 39.992 Hz
    1280x720 @ 59.934 Hz

HDMI-A-1 "Monitor (HDMI-A-1)"
  Enabled: yes
  Modes:
    1920x1080 @ 60.000 Hz (preferred)
    1920x1080 @ 144.001 Hz (current)
    1920x1080 @ 120.001 Hz
    1920x1080 @ 100.000 Hz
    1920x1080 @ 59.939 Hz
]]
local rates = logic.parseOutputRates(outputsSample)
assert(rates["eDP-1"].res == "1920x1080" and rates["eDP-1"].currentHz == 60, "eDP-1 currentHz wrong")
assert(#rates["eDP-1"].rates == 2 and rates["eDP-1"].rates[1] == 40 and rates["eDP-1"].rates[2] == 60, "eDP-1 rates wrong")
assert(rates["HDMI-A-1"].currentHz == 144 and #rates["HDMI-A-1"].rates == 4, "HDMI-A-1 rates wrong")
assert(rates["HDMI-A-1"].rates[1] == 60 and rates["HDMI-A-1"].rates[4] == 144, "HDMI-A-1 rate order wrong")

-- 6. parseDdcBuses
local ddcSample = [[
Invalid display
   I2C bus:  /dev/i2c-3
   DRM_connector:           card1-eDP-1
Display 1
   I2C bus:  /dev/i2c-6
   DRM_connector:           card0-HDMI-A-1
Display 2
   I2C bus:  /dev/i2c-7
   DRM_connector:           card0-DP-1
]]
local buses = logic.parseDdcBuses(ddcSample)
assert(buses["eDP-1"] == nil, "invalid display should be ignored")
assert(buses["HDMI-A-1"] == "6", "HDMI-A-1 bus should be 6")
assert(buses["DP-1"] == "7", "DP-1 bus should be 7")

print("ALL_LOGIC_TESTS_PASSED")
