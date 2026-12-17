local logic = require("./logic.luau")
local CONFIG_PATH = noctalia.expandPath("~/.config/umbriel/config.toml")
local TMP_CONFIG_PATH = noctalia.expandPath("~/.config/umbriel/.config.toml.tmp")
local PLUGIN_DIR = (type(noctalia.pluginDir) == "function" and noctalia.pluginDir()) or noctalia.pluginDir or ""
local DATA_DIR = (type(noctalia.pluginDataDir) == "function" and noctalia.pluginDataDir()) or "/tmp"
local MIRROR_BIN_LOCAL = noctalia.expandPath("~/.local/bin/umbriel-mirror")
local MIRROR_BIN_PLUGIN = (PLUGIN_DIR ~= "" and (PLUGIN_DIR .. "/umbriel-mirror")) or nil
local MIRROR_SCRIPT = (PLUGIN_DIR ~= "" and (PLUGIN_DIR .. "/overlay_mirror.py")) or "overlay_mirror.py"
local MIRROR_STATE = DATA_DIR .. "/bmc-mirror.state"

local monitors, modesMap, ddcBusMap, brightnessMap = {}, {}, {}, {}
local selectedName, openOutput, outputSubId, mirrorSource = nil, nil, nil, nil
local preserveSelectionOnOpen, ignoreFirstSnapshot, busy = false, false, false
local ddcAvailable, mirrorAvailable, mirrorActive, toolsChecked = false, false, false, false
local ddcInFlight, ddcPendingConn, ddcPendingVal, ddcCacheKey = false, nil, nil, ""
local blActualPath, blMax, lastBrightnessPush, statusMsg = nil, nil, 0, ""

local render
local function isInternal(name) return name:match("^eDP") ~= nil or name:match("^LVDS") ~= nil end
local function iconFor(name) return isInternal(name) and "device-laptop" or "device-desktop" end
local function findMonitor(name) if name then for i = 1, #monitors do if monitors[i].name == name then return monitors[i] end end end end
local function ddcCmd(conn, ...) local bus = ddcBusMap[conn]; return bus and { "ddcutil", "--bus", bus, ... } or { "ddcutil", ... } end
local function cloneMonitors()
	local copy = {}
	for i = 1, #monitors do local c = {}; for k, v in pairs(monitors[i]) do c[k] = v end; copy[i] = c end
	return copy
end

local function readInternalBrightness()
	if not blActualPath then
		for _, dev in ipairs(noctalia.listDir("/sys/class/backlight") or {}) do
			local base = "/sys/class/backlight/" .. dev; local mx = tonumber(noctalia.readFile(base .. "/max_brightness") or "")
			if mx and mx > 0 then blActualPath, blMax = base .. "/actual_brightness", mx; break end
		end
	end
	local cur = blActualPath and tonumber(noctalia.readFile(blActualPath) or "")
	return cur and math.floor((cur / blMax) * 100 + 0.5) or nil
end
local function resolveMirrorCmd()
	if noctalia.fileExists(MIRROR_BIN_LOCAL) then return { MIRROR_BIN_LOCAL } end
	if MIRROR_BIN_PLUGIN and noctalia.fileExists(MIRROR_BIN_PLUGIN) then return { MIRROR_BIN_PLUGIN } end
	if noctalia.commandExists("python3") and noctalia.fileExists(MIRROR_SCRIPT) then return { "python3", MIRROR_SCRIPT } end
	return nil
end
local function syncMirrorState()
	local pid, src = logic.parseMirrorState(noctalia.readFile(MIRROR_STATE))
	local cmd = pid and src and noctalia.readFile("/proc/" .. tostring(pid) .. "/cmdline")
	if cmd and (string.find(cmd, "umbriel-mirror", 1, true) or string.find(cmd, "overlay_mirror.py", 1, true)) then mirrorActive, mirrorSource = true, src else mirrorActive, mirrorSource = false, nil end
end
local function probeExternalBrightness(conn)
	if not ddcAvailable or brightnessMap[conn] ~= nil then return end
	noctalia.runAsync(ddcCmd(conn, "getvcp", "10", "--brief"), function(res)
		if res.exitCode ~= 0 or not res.stdout then return end
		local cur, mx = res.stdout:match("C%s+(%d+)%s+(%d+)")
		cur, mx = tonumber(cur), tonumber(mx)
		if cur and mx and mx > 0 then brightnessMap[conn] = math.floor((cur / mx) * 100 + 0.5); render() end
	end)
end
local function detectDdcBuses(extKey)
	if not ddcAvailable or extKey == "" then return end
	local function probeAll() for i = 1, #monitors do if not isInternal(monitors[i].name) then probeExternalBrightness(monitors[i].name) end end end
	if extKey == ddcCacheKey then probeAll(); return end
	ddcCacheKey = extKey
	noctalia.runAsync({ "ddcutil", "detect", "--brief" }, function(res) if res.exitCode == 0 and res.stdout then ddcBusMap = logic.parseDdcBuses(res.stdout) end; probeAll() end)
end
local function flushExternalBrightness()
	if ddcInFlight or ddcPendingVal == nil or not ddcPendingConn then return end
	local conn, val = ddcPendingConn, ddcPendingVal; ddcPendingConn, ddcPendingVal, ddcInFlight = nil, nil, true
	noctalia.runAsync(ddcCmd(conn, "setvcp", "10", tostring(val), "--noverify"), function(res)
		ddcInFlight = false
		if res.exitCode ~= 0 then statusMsg = "DDC/CI error"; noctalia.log("ddcutil setvcp failed: " .. tostring(res.stderr)); render() end
		if ddcPendingVal ~= nil then flushExternalBrightness() end
	end)
end

local function refreshOutputs(autoSelectFocused)
	local raw, extNames = noctalia.outputs() or {}, {}
	local focusedName = (noctalia.focusedOutputName and noctalia.focusedOutputName()) or nil
	monitors = {}
	for i = 1, #raw do
		local o = raw[i]
		monitors[i] = {
			name = o.name, width = o.width or 1920, height = o.height or 1080, pixelWidth = o.pixelWidth or 0, pixelHeight = o.pixelHeight or 0,
			x = o.x or 0, y = o.y or 0, scale = o.scale or 1, scaleFactor = o.scaleFactor or o.scale or 1, focused = o.focused == true,
		}
		if not focusedName and o.focused == true then focusedName = o.name end
		if isInternal(o.name) then local b = readInternalBrightness(); if b then brightnessMap[o.name] = b end else extNames[#extNames + 1] = o.name end
	end
	table.sort(monitors, function(a, b) return a.x ~= b.x and a.x < b.x or (a.y ~= b.y and a.y < b.y or a.name < b.name) end)
	table.sort(extNames); detectDdcBuses(table.concat(extNames, ",")); syncMirrorState()
	openOutput = focusedName or openOutput
	if autoSelectFocused and focusedName and findMonitor(focusedName) then selectedName = focusedName
	elseif not findMonitor(selectedName) then selectedName = (focusedName and findMonitor(focusedName) and focusedName) or (monitors[1] and monitors[1].name) end
	noctalia.runAsync({ "umbriel", "outputs" }, function(res)
		if res.exitCode == 0 and res.stdout then modesMap = logic.parseOutputRates(res.stdout); render() end
	end)
end

local function saveConfig(updates, rollbackFn, recenter)
	local function fail(status, msg)
		if rollbackFn then rollbackFn() end; if status then statusMsg = status end
		noctalia.notifyError("Better Monitor Control", msg); render()
	end
	local content, err = noctalia.readFile(CONFIG_PATH)
	if not content then fail(nil, "Failed to read config.toml: " .. tostring(err)); return end
	local ok, werr = noctalia.writeFile(TMP_CONFIG_PATH, logic.patchUmbrielConfig(content, updates))
	if not ok then fail(nil, "Failed to write temp config: " .. tostring(werr)); return end
	busy, statusMsg = true, "Applying..."; render()
	noctalia.runAsync({ "umbriel", "config", "validate", "-c", TMP_CONFIG_PATH }, function(res)
		busy = false
		if res.exitCode ~= 0 then noctalia.removeFile(TMP_CONFIG_PATH); fail("Config rejected", (res.stderr ~= "" and res.stderr) or "Config validation failed"); return end
		local rok, rerr = noctalia.renameFile(TMP_CONFIG_PATH, CONFIG_PATH)
		if not rok then noctalia.removeFile(TMP_CONFIG_PATH); fail("Save failed", "Failed to replace config.toml: " .. tostring(rerr)); return end
		statusMsg = "Saved"; noctalia.umbriel.action({ action = "config-reload" })
		if recenter then
			preserveSelectionOnOpen = true
			noctalia.runAsync({ "sh", "-c", "sleep 0.15 && noctalia msg panel-close 1kaye/better-monitor-control:panel && noctalia msg panel-open 1kaye/better-monitor-control:panel" })
		end
		render()
	end)
end

local function applyScale(scale)
	local mon = findMonitor(selectedName) or monitors[1]; if not mon or busy then return end
	local snapshot, keepMon = cloneMonitors(), findMonitor(openOutput)
	local updates = logic.scaleUpdatePayload(monitors, mon.name, scale, mirrorActive, keepMon and keepMon.name, keepMon and keepMon.x, keepMon and keepMon.y)
	if updates then saveConfig(updates, function() monitors = snapshot end, mon.name == openOutput) end
end
local function applyRefreshRate(hz)
	local mon = findMonitor(selectedName) or monitors[1]; local info = mon and modesMap[mon.name]
	if not mon or not info or busy then return end
	local prevHz = info.currentHz; info.currentHz = hz
	saveConfig({ [mon.name] = { mode = string.format("%s@%d", info.res, hz) } }, function() info.currentHz = prevHz end, false)
end
local function pushBrightness(conn, val, isFinal)
	val = math.max(0, math.min(100, math.floor(val + 0.5))); brightnessMap[conn] = val; render()
	if isInternal(conn) then
		if not isFinal then local now = os.clock(); if now - lastBrightnessPush < 0.06 then return end; lastBrightnessPush = now end
		noctalia.runAsync({ "noctalia", "msg", "brightness-set", conn, tostring(val) })
	else ddcPendingConn, ddcPendingVal = conn, val; flushExternalBrightness() end
end
local function mirrorArgv(cmd, extra, list)
	local argv = {}
	for i = 1, #cmd do argv[#argv + 1] = cmd[i] end
	for i = 1, #extra do argv[#argv + 1] = extra[i] end
	for i = 1, #list do argv[#argv + 1] = list[i] end
	return argv
end
local function setDisplayMode(mode, explicitSource)
	if #monitors < 2 then return end
	local cmd = resolveMirrorCmd(); mirrorAvailable = cmd ~= nil
	if mode == "extend" then
		if not mirrorActive then return end
		mirrorActive, mirrorSource, statusMsg = false, nil, ""; render()
		if not cmd then return end
		local names = {}; for i = 1, #monitors do names[i] = monitors[i].name end
		noctalia.runAsync(mirrorArgv(cmd, { "--stop", "--state", MIRROR_STATE }, names)); return
	end
	if mirrorActive and (not explicitSource or explicitSource == mirrorSource) then return end
	if not cmd then noctalia.notifyError("Better Monitor Control", "Mirror backend missing (umbriel-mirror or python3 + overlay_mirror.py)"); return end
	local src = findMonitor(explicitSource or selectedName) or monitors[1]
	if not src then return end
	local _, targets = logic.mirrorIsolationPositions(monitors, src.name)
	if #targets == 0 then return end
	mirrorActive, mirrorSource, statusMsg = true, src.name, ""; render(); panel.close()
	noctalia.runAsync(mirrorArgv(cmd, { "--state", MIRROR_STATE, src.name }, targets))
end
local function applyDrop(dragName, target)
	if busy or #monitors < 2 then return end
	local dir, anchorName = target:match("^([^|]+)|(.+)$"); if not dir then return end
	local snapshot, keepMon = cloneMonitors(), findMonitor(openOutput)
	local keepX, keepY = keepMon and keepMon.x, keepMon and keepMon.y
	if not logic.placeRelative(monitors, dragName, anchorName, dir) then return end
	if keepMon then logic.anchorOutput(monitors, keepMon.name, keepX, keepY) end
	local updates = {}; for i = 1, #monitors do updates[monitors[i].name] = { position = { monitors[i].x, monitors[i].y } } end
	selectedName = dragName; saveConfig(updates, function() monitors = snapshot end, false)
end
local function smallBtn(key, text, active, onClick, opts)
	local p = { key = key, text = text, variant = active and "primary" or "outline", controlSize = "sm", flexGrow = 1, onClick = onClick }
	if opts then for k, v in pairs(opts) do p[k] = v end end; return ui.button(p)
end
local function section(title, rightText, body, rightColor)
	return ui.column({ gap = 6 }, {
		ui.row({ align = "center" }, { ui.label({ text = title, fontSize = 12, fontWeight = "semibold" }), ui.spacer({ flexGrow = 1 }), ui.label({ text = rightText, fontSize = 11, color = rightColor or "on_surface_variant" }) }),
		body,
	})
end
local function monitorCard(m, opts)
	local hl = opts.highlight; local fg, subFg = hl and "on_primary_container" or "on_surface", hl and "on_primary_container" or "on_surface_variant"
	local kids = { ui.row({ gap = opts.gap or 5, align = "center" }, { ui.glyph({ name = iconFor(m.name), size = 14, color = fg }), ui.label({ text = m.name, fontSize = 12, fontWeight = "bold", color = fg }) }) }
	if opts.sub then kids[#kids + 1] = ui.label({ text = opts.sub, fontSize = 10, color = opts.subColor or subFg }) end
	if opts.badge then kids[#kids + 1] = ui.label({ text = opts.badge, fontSize = 9, color = fg }) end
	return ui.column({
		key = opts.key, width = opts.w or 124, height = opts.h or 58, padding = 6, gap = 2, radius = opts.rad,
		fill = hl and "primary_container" or "surface_container_highest", border = opts.border or (hl and "primary" or "outline_variant"),
		borderWidth = hl and 2 or 1, align = "center", justify = "center", tooltip = opts.tooltip, onClick = opts.onClick,
	}, kids)
end
local function edgeDropZone(dir, horiz, isVert, accepts, rad)
	local w, h = horiz and 124 or (isVert and 76 or 44), horiz and 38 or 58
	return ui.dropZone({ key = "edge-" .. dir, accepts = accepts, value = dir .. "|auto", onDrop = applyDrop, enabled = not busy and #accepts > 0, hitSlop = 28, radius = rad, width = w, height = h, minWidth = w, minHeight = h }, { ui.spacer({ width = w, height = h }) })
end

render = function()
	local mon = findMonitor(selectedName) or monitors[1]
	if not mon then panel.render(ui.column({ padding = 16, gap = 8 }, { ui.label({ text = "No monitors detected.", fontWeight = "bold" }) })); return end
	local rScale = tonumber(noctalia.getSetting("shell.corner_radius_scale")) or 1
	local tileR, canvasR = math.floor(10 * rScale + 0.5), math.floor(12 * rScale + 0.5)
	local monBtns, scaleBtns, rateBtns = {}, {}, {}
	for i = 1, #monitors do local m = monitors[i]; monBtns[i] = smallBtn("sel-" .. m.name, m.name, m.name == mon.name, function() selectedName = m.name; render() end, { glyph = iconFor(m.name), glyphSize = 14 }) end
	for i = 1, #logic.SCALES do local s = logic.SCALES[i]; scaleBtns[i] = smallBtn("scale-" .. s, s .. "x", math.abs((mon.scaleFactor or 1) - s) < 0.02, function() applyScale(s) end, { enabled = not busy }) end
	local rateInfo = modesMap[mon.name]
	if rateInfo and #rateInfo.rates > 0 then
		for i = 1, #rateInfo.rates do local hz = rateInfo.rates[i]; rateBtns[i] = smallBtn("hz-" .. mon.name .. "-" .. hz, hz .. "Hz", rateInfo.currentHz == hz, function() applyRefreshRate(hz) end, { enabled = not busy }) end
	else rateBtns[1] = ui.label({ text = "Loading refresh rates...", fontSize = 11, color = "on_surface_variant" }) end

	local bVal, noDdc, layoutSub, canvasKids = brightnessMap[mon.name] or 50, (not isInternal(mon.name)) and (not ddcAvailable), nil, nil
	if mirrorActive and #monitors >= 2 then
		local srcMon = findMonitor(mirrorSource) or mon
		local lw, lh = logic.logicalSize(srcMon)
		layoutSub = "Mirroring " .. srcMon.name
		local row = {
			monitorCard(srcMon, { key = "mirror-src-" .. srcMon.name, w = 128, h = 66, gap = 4, rad = tileR, highlight = true, sub = string.format("%dx%d · %gx", lw, lh, srcMon.scaleFactor), badge = "Source", onClick = function() selectedName = srcMon.name; render() end }),
			ui.glyph({ name = "arrow-right", size = 18, color = "primary" }),
		}
		for i = 1, #monitors do
			local m = monitors[i]
			if m.name ~= srcMon.name then row[#row + 1] = monitorCard(m, { key = "mirror-dst-" .. m.name, w = 128, h = 66, gap = 4, rad = tileR, border = "primary", sub = "Mirrored", subColor = "primary", tooltip = "Click to mirror " .. m.name .. " instead", onClick = function() selectedName = m.name; setDisplayMode("mirror", m.name) end }) end
		end
		canvasKids = { ui.row({ gap = 10, align = "center", justify = "center" }, row) }
	else
		layoutSub = #monitors >= 2 and "Drag a monitor to arrange" or "1 active monitor"
		local isVert, ordered, tiles = logic.layoutAxis(monitors) == "vertical", {}, {}
		for i = 1, #monitors do ordered[i] = monitors[i] end
		table.sort(ordered, isVert and function(a, b) return a.y < b.y end or function(a, b) return a.x < b.x end)
		for i = 1, #ordered do
			local m, others = ordered[i], {}
			local lw, lh = logic.logicalSize(m)
			for j = 1, #ordered do if ordered[j].name ~= m.name then others[#others + 1] = "mon-" .. ordered[j].name end end
			tiles[i] = ui.dropZone({ key = "swap-" .. m.name, accepts = others, value = "swap|" .. m.name, onDrop = applyDrop, enabled = not busy and #others > 0, radius = tileR }, {
				ui.dragSource({ key = "drag-" .. m.name, dragType = "mon-" .. m.name, payload = m.name, enabled = not busy and #monitors >= 2, liftFromLayout = true, grabCursor = #monitors >= 2, onClick = function() selectedName = m.name; render() end },
					{ monitorCard(m, { rad = tileR, highlight = (m.name == selectedName), sub = string.format("%dx%d · %gx", lw, lh, m.scaleFactor) }) }),
			})
		end
		local center, topA, botA, leftA, rightA = (isVert and ui.column or ui.row)({ gap = 6, align = "center" }, tiles), logic.edgeAccepts(ordered, isVert)
		canvasKids = (#monitors >= 2) and {
			edgeDropZone("top", true, isVert, topA, tileR),
			ui.row({ gap = 6, align = "center", justify = "center" }, { edgeDropZone("left", false, isVert, leftA, tileR), center, edgeDropZone("right", false, isVert, rightA, tileR) }),
			edgeDropZone("bottom", true, isVert, botA, tileR),
		} or { center }
	end

	panel.render(ui.column({ padding = 12, gap = 9 }, {
		ui.row({ align = "center", gap = 8 }, { ui.glyph({ name = "device-desktop", size = 16, color = "primary" }), ui.label({ text = "Better Monitor Control", fontSize = 14, fontWeight = "bold" }), ui.spacer({ flexGrow = 1 }), ui.label({ text = statusMsg, fontSize = 11, color = "on_surface_variant" }) }),
		ui.row({ gap = 6 }, monBtns),
		section("Scaling", string.format("%s · %gx", mon.name, mon.scaleFactor), ui.row({ gap = 6 }, scaleBtns)),
		section("Refresh Rate", rateInfo and string.format("%s · %dHz", mon.name, rateInfo.currentHz) or mon.name, ui.row({ gap = 6 }, rateBtns)),
		ui.separator({ thickness = 1 }),
		ui.column({ gap = 4 }, {
			ui.row({ gap = 8, align = "center" }, { ui.glyph({ name = "sun", size = 15, color = "primary" }), ui.label({ text = "Brightness", fontSize = 12, fontWeight = "semibold" }), ui.spacer({ flexGrow = 1 }), ui.label({ text = noDdc and "Requires ddcutil" or (bVal .. "%"), fontSize = 11, color = noDdc and "error" or "on_surface_variant" }) }),
			ui.slider({ key = "bright-" .. mon.name, min = 0, max = 100, step = 1, value = bVal, controlSize = "sm", enabled = not noDdc, onChange = function(v) local n = tonumber(v); if n then pushBrightness(mon.name, n, false) end end, onDragEnd = function(v) local n = tonumber(v) or brightnessMap[mon.name]; if n then pushBrightness(mon.name, n, true) end end }),
		}),
		ui.separator({ thickness = 1 }),
		section("Layout", layoutSub, ui.column({ gap = 6 }, {
			ui.column({ padding = 10, minHeight = mirrorActive and 116 or 196, gap = 6, radius = canvasR, fill = "surface_container", border = "outline_variant", borderWidth = 1, align = "center", justify = "center" }, canvasKids),
			#monitors >= 2 and ui.row({ gap = 6 }, {
				smallBtn("mode-extend", "Extend", not mirrorActive, function() setDisplayMode("extend") end, { glyph = "columns", glyphSize = 14 }),
				smallBtn("mode-mirror", "Mirror", mirrorActive, function() setDisplayMode("mirror") end, { glyph = "copy", glyphSize = 14, enabled = mirrorAvailable, tooltip = "Mirror " .. mon.name .. " to other displays" }),
			}) or ui.spacer({ height = 1 }),
		}), mirrorActive and "primary" or "on_surface_variant"),
	}))
end

function onOpen()
	if not toolsChecked then ddcAvailable = noctalia.commandExists("ddcutil"); toolsChecked = ddcAvailable end
	mirrorAvailable = resolveMirrorCmd() ~= nil
	statusMsg = ""; local autoSelect = not preserveSelectionOnOpen; preserveSelectionOnOpen = false
	refreshOutputs(autoSelect); render()
	if not outputSubId and noctalia.compositor and noctalia.compositor.subscribe then
		ignoreFirstSnapshot = true
		outputSubId = noctalia.compositor.subscribe({ events = { "outputs" } }, function(event)
			if event == "reset" or event == "error" then return end
			if ignoreFirstSnapshot then ignoreFirstSnapshot = false; return end
			refreshOutputs(false); render()
		end)
	end
end

function onClose() if outputSubId and noctalia.compositor and noctalia.compositor.unsubscribe then noctalia.compositor.unsubscribe(outputSubId); outputSubId = nil end end

function onIpc(event, payload)
	if event == "refresh" then refreshOutputs(false); render()
	elseif event == "select" and payload and payload ~= "" and findMonitor(payload) then selectedName = payload; render()
	elseif event == "mode" and (payload == "mirror" or payload == "extend") then setDisplayMode(payload)
	elseif event == "brightness" and payload then local n, mon = tonumber(payload), findMonitor(selectedName) or monitors[1]; if n and mon then pushBrightness(mon.name, n, true) end end
end
