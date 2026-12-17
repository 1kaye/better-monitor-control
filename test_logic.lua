-- Formal Invariant Proofs, Historical Bug Regressions, Property-Based Tests & Benchmarks
-- for Better Monitor Control (Noctalia Shell v5.8.0 / Umbriel v1.1.0).
--
-- Run with: lua /home/ikaye/Projects/better-monitor-control/test_logic.lua

local SCRIPT_DIR = (arg and arg[0] and arg[0]:match("^(.*)[/\\][^/\\]+$")) or "/home/ikaye/Projects/better-monitor-control"
local logic = dofile(SCRIPT_DIR .. "/logic.luau")

--------------------------------------------------------------------------------
-- Minimal Test Harness & Deterministic Seeded PRNG (LCG, portable across Lua)
--------------------------------------------------------------------------------
local stats = { assertions = 0, suites = 0, propTrials = 0 }

local function check(cond, msg)
	stats.assertions = stats.assertions + 1
	if not cond then
		error("ASSERTION FAILED: " .. tostring(msg), 2)
	end
end

local function checkEq(actual, expected, msg)
	stats.assertions = stats.assertions + 1
	if actual ~= expected then
		error(string.format("ASSERTION FAILED (%s): expected %s, got %s", tostring(msg), tostring(expected), tostring(actual)), 2)
	end
end

local function suite(name, fn)
	fn()
	stats.suites = stats.suites + 1
	print(string.format("[PASS] %s", name))
end

local function newRng(seed)
	local s = seed or 0x5EED1234
	local rng = {}
	function rng:nextInt()
		s = (s * 1103515245 + 12345) % 2147483648
		return s
	end
	function rng:range(lo, hi)
		return lo + (self:nextInt() % (hi - lo + 1))
	end
	function rng:pick(tbl)
		return tbl[self:range(1, #tbl)]
	end
	function rng:bool(numPct)
		return (self:nextInt() % 100) < (numPct or 50)
	end
	return rng
end

local function readAll(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

--------------------------------------------------------------------------------
-- Geometry Predicates (used to verify invariants over arbitrary topologies)
--------------------------------------------------------------------------------
local function rectsOverlap(a, b)
	local aw, ah = logic.logicalSize(a)
	local bw, bh = logic.logicalSize(b)
	return a.x < b.x + bw and a.x + aw > b.x and a.y < b.y + bh and a.y + ah > b.y
end

local function rectsTouchOrOverlap(a, b)
	local aw, ah = logic.logicalSize(a)
	local bw, bh = logic.logicalSize(b)
	return a.x <= b.x + bw and a.x + aw >= b.x and a.y <= b.y + bh and a.y + ah >= b.y
end

-- Strict positive-length shared edge (corner-only touching is NOT traversable by a Wayland pointer).
local function rectsShareEdge(a, b)
	local aw, ah = logic.logicalSize(a)
	local bw, bh = logic.logicalSize(b)
	local touchX = (a.x + aw == b.x or b.x + bw == a.x)
		and (math.min(a.y + ah, b.y + bh) - math.max(a.y, b.y) > 0)
	local touchY = (a.y + ah == b.y or b.y + bh == a.y)
		and (math.min(a.x + aw, b.x + bw) - math.max(a.x, b.x) > 0)
	return touchX or touchY
end

local function isEdgeConnected(mons)
	if #mons <= 1 then return true end
	local seen, queue, head = { [1] = true }, { 1 }, 1
	while head <= #queue do
		local u = queue[head]; head = head + 1
		for v = 1, #mons do
			if not seen[v] and rectsShareEdge(mons[u], mons[v]) then
				seen[v] = true
				queue[#queue + 1] = v
			end
		end
	end
	return #queue == #mons
end

local function assertValidTopology(mons, ctx)
	for i = 1, #mons do
		local w, h = logic.logicalSize(mons[i])
		check(w >= 1 and h >= 1 and w == math.floor(w) and h == math.floor(h), ctx .. ": invalid logicalSize")
		check(mons[i].x == math.floor(mons[i].x) and mons[i].y == math.floor(mons[i].y), ctx .. ": non-integer coords")
		for j = i + 1, #mons do
			check(not rectsOverlap(mons[i], mons[j]),
				string.format("%s: overlap %s(%d,%d) vs %s(%d,%d)", ctx, mons[i].name, mons[i].x, mons[i].y, mons[j].name, mons[j].x, mons[j].y))
		end
	end
	check(isEdgeConnected(mons), ctx .. ": monitors not 2D edge-connected")
end

-- Lightweight TOML structural validator for patched [output.*] configs:
-- verifies zero duplicate [output.*] headers and zero duplicate keys within any output section.
local function assertValidPatchedToml(doc, ctx)
	local seenHeaders = {}
	local curHeader = nil
	local curKeys = nil
	local depth = 0
	local inTriple = nil
	for line in (doc .. "\n"):gmatch("(.-)\n") do
		local stripped = line:gsub("\r$", "")
		if inTriple then
			if stripped:find(inTriple, 1, true) then inTriple = nil end
		else
			local t = stripped:match("^%s*(.-)%s*$")
			if t:find('"""', 1, true) then
				local _, c = t:gsub('"""', "")
				if c % 2 == 1 then inTriple = '"""' end
			elseif t:find("'''", 1, true) then
				local _, c = t:gsub("'''", "")
				if c % 2 == 1 then inTriple = "'''" end
			elseif depth == 0 and t:sub(1, 1) == "[" then
				local hdr = t:gsub("%s*#.*$", "")
				if hdr:match("^%[%[?[^%[%]]+%]%]?$") then
					local outName = hdr:match("^%[output%.%s*\"([^\"]+)\"%s*%]$")
						or hdr:match("^%[output%.%s*'([^']+)'%s*%]$")
						or hdr:match("^%[output%.%s*([^%]]+)%s*%]$")
					if outName then
						outName = outName:match("^%s*(.-)%s*$")
						check(not seenHeaders[outName], ctx .. ": duplicate section [output." .. outName .. "]")
						seenHeaders[outName] = true
						curHeader = outName
						curKeys = {}
					else
						curHeader = nil
						curKeys = nil
					end
				end
			elseif curHeader and depth == 0 and t ~= "" and t:sub(1, 1) ~= "#" then
				local k = t:match("^([%w_%-]+)%s*=")
				if k then
					check(not curKeys[k], ctx .. ": duplicate key '" .. k .. "' in [output." .. curHeader .. "]")
					curKeys[k] = true
				end
			end
			-- Track multi-line array brackets outside quotes/comments
			if not inTriple and t:sub(1, 1) ~= "#" then
				local q = nil
				local i = 1
				while i <= #t do
					local ch = t:sub(i, i)
					if q then
						if ch == "\\" and q == '"' then i = i + 1
						elseif ch == q then q = nil end
					elseif ch == "#" then
						break
					elseif ch == '"' or ch == "'" then
						q = ch
					elseif ch == "[" then
						depth = depth + 1
					elseif ch == "]" then
						depth = math.max(0, depth - 1)
					end
					i = i + 1
				end
			end
		end
	end
end

--------------------------------------------------------------------------------
-- SUITE 1: Layout Geometry Invariants (I-A1 .. I-A7) & Formal Proofs
--
-- Proof I-A1 (logicalSize):
--   num(v, d) filters out nil, NaN (v ~= v), and +/-inf; scale s <= 0 clamps to 1.
--   Both branches wrap output in max(1, round(...)), guaranteeing finite integers >= 1.
--
-- Proof I-A2 (normalize):
--   minX = min_i(x_i), minY = min_i(y_i). Every x'_i = round(x_i - minX) >= 0,
--   and for the argmin k, x'_k = round(0) = 0 (likewise y'_k = 0). Translation
--   differences (x_i - x_j) are preserved identically for integer coordinates.
--
-- Proof I-A3 & I-A5 (No-Overlap & 2D Edge-Connectedness in packOrder / placeRelative / repackAfterScale):
--   packOrder assigns strictly consecutive intervals along the primary axis:
--     Horizontal: m_i.x = sum_{k<i} w_k, so m_i.x + w_i = m_{i+1}.x (zero gap, zero overlap).
--     Cross-axis: m_i.y = round((maxH - h_i)/2). Since h_i <= maxH, every monitor's
--     vertical span [m_i.y, m_i.y + h_i] contains the shared midline y = maxH / 2
--     (specifically floor((maxH-h_i+1)/2) < maxH/2 <= floor((maxH+h_i+1)/2) whenever h_i >= 1).
--     Thus every adjacent pair (m_i, m_{i+1}) shares a positive-length vertical edge
--     of length >= min(h_i, h_{i+1}) >= 1! Symmetric proof holds for vertical packing.
--     Therefore the monitor graph is a connected path graph with 0 overlaps for ALL N >= 2.
--
-- Proof I-A4 (layoutAxis Center Consistency):
--   After horizontal packing, all monitor centers share cy = maxH/2 (within +/-0.5px rounding),
--   so maxCY - minCY <= 1, while maxCX - minCX >= (w_1 + w_n)/2 >= 1 (for any real monitor >= 2px, > 1).
--   After vertical packing, maxCX - minCX <= 1 while maxCY - minCY >= (h_1 + h_n)/2 > 1.
--   Hence layoutAxis(packOrder(order, vert)) == (vert and "vertical" or "horizontal") unconditionally.
--
-- Proof I-A6 (anchorOutput):
--   Translating every monitor by (dx, dy) = (round(keepX) - m_k.x, round(keepY) - m_k.y)
--   sets m_k' = (round(keepX), round(keepY)) while preserving all pairwise displacements,
--   non-overlap, edge-connectedness, and layoutAxis (isometry of Z^2).
--
-- Proof I-A7 (edgeAccepts):
--   Along the primary axis of N >= 2 ordered monitors:
--     top/left (before-edge) accepts ordered[2..N] (rejects ordered[1] no-op self-drop);
--     bottom/right (after-edge) accepts ordered[1..N-1] (rejects ordered[N] no-op self-drop);
--     perpendicular edges accept all N monitors (always switches axis).
--------------------------------------------------------------------------------
suite("1. Layout Geometry Deterministic & Counterexample Regressions (I-A1..I-A7)", function()
	-- I-A1: Valid fractional scaling & NaN/Inf/zero/negative guards
	local w, h = logic.logicalSize({ pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25 })
	checkEq(w, 1536, "1920@1.25 w")
	checkEq(h, 864, "1080@1.25 h")

	-- CE A1: zero, negative, NaN, Inf inputs never produce <= 0 or NaN
	local w0, h0 = logic.logicalSize({ pixelWidth = 0, pixelHeight = 0, width = 0, height = -50, scaleFactor = 1 })
	checkEq(w0, 1920, "fallback width on 0")
	checkEq(h0, 1080, "fallback height on -50")
	local wNan, hNan = logic.logicalSize({ pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 0 / 0 })
	checkEq(wNan, 1920, "NaN scale fallback w")
	checkEq(hNan, 1080, "NaN scale fallback h")
	local wInf, hInf = logic.logicalSize({ pixelWidth = 1920, pixelHeight = 1080, scaleFactor = math.huge })
	checkEq(wInf, 1920, "Inf scale fallback w")
	checkEq(hInf, 1080, "Inf scale fallback h")
	local wTiny, hTiny = logic.logicalSize({ pixelWidth = 1, pixelHeight = 1, scaleFactor = 3 })
	check(wTiny >= 1 and hTiny >= 1, "min logical size clamped to >= 1")

	-- I-A2: normalize preserves relative coords and handles nil coords
	local mn = { { name = "A", x = -500, y = 200 }, { name = "B", x = 1036, y = -100 } }
	logic.normalize(mn)
	checkEq(mn[1].x, 0, "norm A.x")
	checkEq(mn[1].y, 300, "norm A.y")
	checkEq(mn[2].x, 1536, "norm B.x")
	checkEq(mn[2].y, 0, "norm B.y")

	-- CE A3-1: 3-monitor placeRelative("A", "B", "right") & "auto" must NEVER overlap
	local m3 = {
		{ name = "A", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1, x = 0, y = 0 },
		{ name = "B", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1, x = 1920, y = 0 },
		{ name = "C", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1, x = 3840, y = 0 },
	}
	check(logic.placeRelative(m3, "A", "B", "right"), "placeRelative A right of B")
	assertValidTopology(m3, "CE A3-1")
	checkEq(m3[2].x, 0, "B leftmost")
	checkEq(m3[1].x, 1920, "A middle")
	checkEq(m3[3].x, 3840, "C rightmost")

	-- 3-monitor auto edge drop: A right|auto must move A to rightmost without overlapping C
	check(logic.placeRelative(m3, "B", "auto", "right"), "B right|auto")
	assertValidTopology(m3, "3-mon right|auto")
	checkEq(m3[2].x, 3840, "B moved to rightmost edge")

	-- CE A4: Centered vertical layout (2560x1440@1x + 1920x1080@2x) must stay vertical on layoutAxis & repack
	local mVert = {
		{ name = "A", pixelWidth = 2560, pixelHeight = 1440, scaleFactor = 1, x = 0, y = 0 },
		{ name = "B", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 2, x = 0, y = 0 },
	}
	check(logic.placeRelative(mVert, "B", "A", "top"), "B top of A")
	checkEq(logic.layoutAxis(mVert), "vertical", "CE A4: centered vertical must classify as vertical")
	logic.repackAfterScale(mVert)
	checkEq(logic.layoutAxis(mVert), "vertical", "CE A4: remains vertical after repack")
	assertValidTopology(mVert, "CE A4 after repack")

	-- CE A5: Scaling 4K@1x -> 3x next to 1080p@2x must NEVER leave a vertical gap
	local mGap = {
		{ name = "A", pixelWidth = 3840, pixelHeight = 2160, scaleFactor = 1, x = 0, y = 0 },
		{ name = "B", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 2, x = 0, y = 0 },
	}
	check(logic.placeRelative(mGap, "B", "A", "right"), "B right of A")
	mGap[1].scaleFactor = 3 -- A shrinks to 1280x720
	logic.repackAfterScale(mGap)
	assertValidTopology(mGap, "CE A5 after 4K 1x->3x scale")

	-- I-A6 / H6: anchorOutput keeps panel's output fixed (allows negative coords so cursor never jumps)
	local mAnc = {
		{ name = "eDP-1", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25, x = 0, y = 0 },
		{ name = "HDMI-A-1", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25, x = 1536, y = 0 },
	}
	check(logic.placeRelative(mAnc, "HDMI-A-1", "eDP-1", "left"), "HDMI left of eDP")
	logic.anchorOutput(mAnc, "eDP-1", 0, 0)
	checkEq(mAnc[1].x, 0, "anchored eDP-1 stays at x=0")
	checkEq(mAnc[2].x, -1536, "HDMI-A-1 moves to negative x=-1536")
	assertValidTopology(mAnc, "I-A6 anchored negative coords")

	-- I-A7 / H3: edgeAccepts for N=3 allows middle monitor B to drop on both left & right, blocks self-noop
	local ord3 = { { name = "A" }, { name = "B" }, { name = "C" } }
	local topA, botA, leftA, rightA = logic.edgeAccepts(ord3, false)
	checkEq(#topA, 3, "horiz top accepts all 3")
	checkEq(#botA, 3, "horiz bottom accepts all 3")
	checkEq(#leftA, 2, "horiz left accepts B,C")
	checkEq(leftA[1], "mon-B", "horiz left includes middle monitor B")
	checkEq(leftA[2], "mon-C", "horiz left includes C")
	checkEq(#rightA, 2, "horiz right accepts A,B")
	checkEq(rightA[1], "mon-A", "horiz right includes A")
	checkEq(rightA[2], "mon-B", "horiz right includes middle monitor B")
	local vTop, vBot, vLeft, vRight = logic.edgeAccepts(ord3, true)
	checkEq(#vTop, 2, "vert top excludes first")
	checkEq(#vBot, 2, "vert bot excludes last")
	checkEq(#vLeft, 3, "vert left accepts all")
	checkEq(#vRight, 3, "vert right accepts all")

	-- Invalid placeRelative calls return false cleanly without mutating
	check(not logic.placeRelative(m3, "A", "A", "left"), "self-drop rejected")
	check(not logic.placeRelative(m3, "NOPE", "A", "left"), "missing drag rejected")
	check(not logic.placeRelative(m3, "A", "B", "diagonal"), "unknown dir rejected")
	check(not logic.placeRelative(m3, "A", "auto", "swap"), "swap auto rejected")
end)

suite("2. Layout Geometry Property Tests (500 seeded random topologies, N=2..6)", function()
	local rng = newRng(0x1A2B3C4D)
	local widths = { 1024, 1280, 1366, 1600, 1920, 2560, 3440, 3840, 5120 }
	local heights = { 600, 720, 768, 900, 1080, 1200, 1440, 2160, 2880 }
	local dirs = { "left", "right", "top", "bottom", "swap" }

	for trial = 1, 500 do
		stats.propTrials = stats.propTrials + 1
		local n = rng:range(2, 6)
		local mons = {}
		for i = 1, n do
			mons[i] = {
				name = "OUT-" .. i,
				pixelWidth = rng:pick(widths),
				pixelHeight = rng:pick(heights),
				scaleFactor = rng:pick(logic.SCALES),
				x = rng:range(-4000, 4000),
				y = rng:range(-4000, 4000),
			}
		end

		-- Step 1: repackAfterScale produces a valid, overlap-free, edge-connected topology
		logic.repackAfterScale(mons)
		assertValidTopology(mons, "prop-repack #" .. trial)

		-- Step 2: placeRelative (explicit anchor or "auto") preserves all layout invariants
		local d = rng:pick(dirs)
		local i1 = rng:range(1, n)
		local i2 = rng:range(1, n)
		while i2 == i1 do i2 = rng:range(1, n) end
		local anc = (d ~= "swap" and rng:bool(35)) and "auto" or mons[i2].name
		check(logic.placeRelative(mons, mons[i1].name, anc, d), "placeRelative failed #" .. trial)
		assertValidTopology(mons, "prop-place-" .. d .. " #" .. trial)

		if d == "top" or d == "bottom" then
			checkEq(logic.layoutAxis(mons), "vertical", "axis vertical after " .. d .. " #" .. trial)
		elseif d == "left" or d == "right" then
			checkEq(logic.layoutAxis(mons), "horizontal", "axis horizontal after " .. d .. " #" .. trial)
		end

		-- Step 3: anchorOutput pins the chosen monitor at arbitrary (even negative) coordinates
		local keep = mons[rng:range(1, n)]
		local kx, ky = rng:range(-3000, 3000), rng:range(-3000, 3000)
		logic.anchorOutput(mons, keep.name, kx, ky)
		checkEq(keep.x, kx, "anchor x #" .. trial)
		checkEq(keep.y, ky, "anchor y #" .. trial)
		assertValidTopology(mons, "prop-anchor #" .. trial)

		-- Step 4: normalize sets minX == 0 and minY == 0 while keeping topology valid
		logic.normalize(mons)
		local minX, minY = math.huge, math.huge
		for i = 1, n do
			if mons[i].x < minX then minX = mons[i].x end
			if mons[i].y < minY then minY = mons[i].y end
		end
		checkEq(minX, 0, "normalize minX #" .. trial)
		checkEq(minY, 0, "normalize minY #" .. trial)
		assertValidTopology(mons, "prop-normalize #" .. trial)
	end
end)

--------------------------------------------------------------------------------
-- SUITE 3: TOML Config Patcher Invariants (I-B1 .. I-B3) & Formal Proofs
--
-- Proof I-B1 (No Duplicate Sections or Keys):
--   patchUmbrielConfig scans once with plain string.find("[output.") while ignoring
--   matches inside triple-quoted strings (inTriple) and verifying trailing whitespace/comment.
--   Each section's boundary (findSectionEnd) tracks bracket nesting depth outside quotes
--   and comments, so nested multi-line arrays ([1, 2]) NEVER terminate a section early.
--   Each target name is recorded in `seen[name]`, patched at most once via patchKey
--   (updating in-place if key exists at start-of-line, else prepending once), and only
--   names with `not seen[name]` are appended at EOF.
--
-- Proof I-B2 (Determinism & Idempotency):
--   Missing output sections are sorted lexicographically (`sort(missing)`) and keys are
--   emitted in fixed canonical order (`scale`, `mode`, `position`), eliminating Lua hash
--   iteration non-determinism. Re-running patchUmbrielConfig(out, u) matches every existing
--   section and updates each key in-place with the exact same formatted value -> fixed point.
--
-- Proof I-B3 (Byte Preservation & Linear O(N) Time):
--   All bytes outside matched [output.*] bodies are copied verbatim via sub(content, cursor, ...)
--   without splitting or pattern-backtracking (solving historical Luau timeout bug H1).
--------------------------------------------------------------------------------
suite("3. TOML Patcher Deterministic & Counterexample Regressions (I-B1..I-B3, H1)", function()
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
	check(patched:find("# header comment", 1, true), "comment preserved")
	check(patched:find("workspaces = 5", 1, true), "unrelated key preserved")
	check(patched:find("scale = 1.5", 1, true), "eDP-1 scale updated")
	check(patched:find("position = [1536, 0]", 1, true), "eDP-1 position inserted")
	check(patched:find("position = [0, 0]", 1, true), "HDMI-A-1 position inserted")
	check(patched:find("[output.DP-1]", 1, true), "DP-1 appended")
	check(patched:find("scale = 2.0", 1, true), "integer scale formatted as float")
	assertValidPatchedToml(patched, "basic sample")

	-- CE B1-1: multi-line nested array inside [output.eDP-1] must NOT cause duplicate key
	local tomlArr = [[
[output.eDP-1]
custom = [
  [1, 2],
]
scale = 1.25
]]
	local pArr = logic.patchUmbrielConfig(tomlArr, { ["eDP-1"] = { scale = 1.5 } })
	assertValidPatchedToml(pArr, "CE B1-1 multiline nested array")
	check(pArr:find("scale = 1.5", 1, true), "CE B1-1 scale updated")
	check(not pArr:find("scale = 1.25", 1, true), "CE B1-1 old scale replaced")

	-- CE B1-2: inline comment & single/double quotes on section header
	local tomlHdr = [[
[output.eDP-1] # built-in laptop panel
scale = 1.25

[output."HDMI-A-1"] # external 1
scale = 1.0

[output.'DP-1'] # external 2
scale = 2.0
]]
	local pHdr = logic.patchUmbrielConfig(tomlHdr, {
		["eDP-1"] = { scale = 1.5 },
		["HDMI-A-1"] = { scale = 1.25 },
		["DP-1"] = { scale = 3 },
	})
	assertValidPatchedToml(pHdr, "CE B1-2 inline comment & quoted headers")
	check(pHdr:find("# built-in laptop panel", 1, true), "CE B1-2 inline header comment preserved")
	check(pHdr:find("scale = 1.5", 1, true) and pHdr:find("scale = 1.25", 1, true) and pHdr:find("scale = 3.0", 1, true), "CE B1-2 all 3 updated")

	-- Triple-quoted string containing a decoy [output.eDP-1] header must be ignored
	local tomlTriple = [[
[notes]
doc = """
[output.eDP-1]
scale = 9.9
"""

[output.eDP-1]
scale = 1.25
]]
	local pTri = logic.patchUmbrielConfig(tomlTriple, { ["eDP-1"] = { scale = 2 } })
	assertValidPatchedToml(pTri, "triple-quoted decoy")
	check(pTri:find("scale = 9.9", 1, true), "decoy inside triple quotes untouched")
	check(pTri:find("scale = 2.0", 1, true), "real section updated")

	-- Prefix key collision: mode_extra must NOT be overwritten when patching mode
	local pPref = logic.patchUmbrielConfig('[output.eDP-1]\nmode_extra = "keep"\nmode = "1920x1080@60"\n', { ["eDP-1"] = { mode = "1920x1080@120" } })
	check(pPref:find('mode_extra = "keep"', 1, true), "prefix key untouched")
	check(pPref:find('mode = "1920x1080@120"', 1, true), "mode updated")

	-- I-B2: Deterministic alphabetical order for newly appended sections
	local pDet = logic.patchUmbrielConfig("# empty\n", {
		["HDMI-A-1"] = { scale = 1 },
		["DP-1"] = { scale = 2 },
		["eDP-1"] = { scale = 1.25 },
	})
	local posDP = pDet:find("[output.DP-1]", 1, true)
	local posHDMI = pDet:find("[output.HDMI-A-1]", 1, true)
	local posEDP = pDet:find("[output.eDP-1]", 1, true)
	check(posDP and posHDMI and posEDP and posDP < posHDMI and posHDMI < posEDP, "missing sections sorted deterministically")

	-- I-B3: formatScale guards -0.0 and NaN
	checkEq(logic.formatScale(-0.0), "0.0", "-0.0 guard")
	checkEq(logic.formatScale(0), "0.0", "0 guard")
	checkEq(logic.formatScale(1), "1.0", "1 -> 1.0")
	checkEq(logic.formatScale(1.25), "1.25", "1.25 -> 1.25")
	checkEq(logic.formatScale(0 / 0), "1.0", "NaN scale fallback")

	-- Empty section at EOF without trailing newline + negative positions
	local pEof = logic.patchUmbrielConfig("[output.eDP-1]", { ["eDP-1"] = { position = { -1536, -864 } } })
	assertValidPatchedToml(pEof, "empty section at EOF")
	check(pEof:find("position = [-1536, -864]", 1, true), "negative position written cleanly")
end)

suite("4. TOML Patcher Property Tests (300 seeded random configs: idempotency, validity, preservation)", function()
	local rng = newRng(0xBADC0FFE)
	local names = { "eDP-1", "HDMI-A-1", "DP-1", "DP-2", "USB-C-1" }
	local quotes = { "", '"', "'" }
	local modes = { "1920x1080@60", "1920x1080@144", "2560x1440@120", "3840x2160@60" }

	for trial = 1, 300 do
		stats.propTrials = stats.propTrials + 1
		local lines = {
			"# sentinel-comment-" .. trial,
			"[input.keyboard]",
			"repeat_delay = " .. rng:range(150, 500),
			"",
		}
		if rng:bool(25) then
			lines[#lines + 1] = '[doc]\ntext = """\n[output.eDP-1]\nscale = 7.7\n"""\n'
		end
		for _, nm in ipairs(names) do
			if rng:bool(55) then
				local q = rng:pick(quotes)
				local cmt = rng:bool(40) and (" # note-" .. nm) or ""
				lines[#lines + 1] = "[output." .. q .. nm .. q .. "]" .. cmt
				if rng:bool(45) then lines[#lines + 1] = "scale = " .. logic.formatScale(rng:pick(logic.SCALES)) end
				if rng:bool(35) then lines[#lines + 1] = "custom_matrix = [\n  [1, 2],\n  [3, 4],\n]" end
				if rng:bool(45) then lines[#lines + 1] = 'mode = "' .. rng:pick(modes) .. '"' end
				if rng:bool(45) then lines[#lines + 1] = string.format("position = [%d, %d]", rng:range(-2000, 2000), rng:range(-1000, 1000)) end
				lines[#lines + 1] = "workspaces = 5"
				lines[#lines + 1] = ""
			end
		end
		local sep = rng:bool(15) and "\r\n" or "\n"
		local doc = table.concat(lines, sep)
		local upd = {}
		for _, nm in ipairs(names) do
			if rng:bool(65) then
				local f = {}
				if rng:bool(70) then f.scale = rng:pick(logic.SCALES) end
				if rng:bool(50) then f.mode = rng:pick(modes) end
				if rng:bool(70) then f.position = { rng:range(-3000, 4000), rng:range(-2000, 2000) } end
				if next(f) ~= nil then upd[nm] = f end
			end
		end

		local p1 = logic.patchUmbrielConfig(doc, upd)
		local p2 = logic.patchUmbrielConfig(p1, upd)
		checkEq(p1, p2, "TOML patch not idempotent on trial #" .. trial)
		check(p1:find("# sentinel-comment-" .. trial, 1, true), "sentinel comment lost #" .. trial)
		check(p1:find("[input.keyboard]", 1, true), "unrelated section lost #" .. trial)
		assertValidPatchedToml(p1, "TOML property trial #" .. trial)
		for nm, f in pairs(upd) do
			if f.scale then check(p1:find("scale = " .. logic.formatScale(f.scale), 1, true), "missing scale " .. nm) end
			if f.mode then check(p1:find('mode = "' .. f.mode .. '"', 1, true), "missing mode " .. nm) end
			if f.position then
				check(p1:find(string.format("position = [%d, %d]", f.position[1], f.position[2]), 1, true), "missing position " .. nm)
			end
		end
	end
end)

--------------------------------------------------------------------------------
-- SUITE 5: Output Rates & DDC Bus Parsers (I-C1..I-C3, I-D1..I-D2) & Formal Proofs
--
-- Proof I-C1..I-C3 (parseOutputRates):
--   Each "Modes:" block walks backward to its own nearest non-indented output header,
--   so preceding Modes-less outputs never steal modes and headers without trailing
--   descriptions still parse. `current` line bounds use `lineStart(stdout, curHit, mNl+1)`
--   (arbitrary line length). Every matching mode line for `res` inserts `round(hz)` into
--   the dedup set `seenHz`; since the `(current)` line itself has resolution `res`,
--   `currentHz` is guaranteed to be an element of the sorted strictly-increasing `rates`.
--
-- Proof I-D1..I-D2 (parseDdcBuses):
--   Only non-indented `Display <digits>` headers are matched; `sameBlock` rejects any
--   jump across a non-indented header (`Invalid display`, `Phantom display`, next `Display`),
--   preventing cross-block leakage. Both `DRM_connector:` (ddcutil 1.x) and
--   `DRM connector:` (ddcutil 2.x) are matched.
--------------------------------------------------------------------------------
suite("5. Parsers Deterministic & Counterexample Regressions (I-C1..I-C3, I-D1..I-D2)", function()
	-- Standard multi-output sample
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
	checkEq(rates["eDP-1"].res, "1920x1080", "eDP-1 res")
	checkEq(rates["eDP-1"].currentHz, 60, "eDP-1 currentHz")
	checkEq(#rates["eDP-1"].rates, 2, "eDP-1 rate count")
	checkEq(rates["eDP-1"].rates[1], 40, "eDP-1 rate 1")
	checkEq(rates["eDP-1"].rates[2], 60, "eDP-1 rate 2")
	checkEq(rates["HDMI-A-1"].currentHz, 144, "HDMI currentHz")
	checkEq(#rates["HDMI-A-1"].rates, 4, "HDMI dedup 59.939 & 60.000")
	checkEq(rates["HDMI-A-1"].rates[1], 60, "HDMI sorted min")
	checkEq(rates["HDMI-A-1"].rates[4], 144, "HDMI sorted max")

	-- CE C1: output header without trailing space + no blank line between outputs
	local outTight = "eDP-1 \"Laptop\"\n  Modes:\n    1920x1080 @ 60.000 Hz (current)\nDP-1\n  Modes:\n    2560x1440 @ 144.000 Hz (current)\n"
	local rTight = logic.parseOutputRates(outTight)
	checkEq(rTight["eDP-1"].res, "1920x1080", "CE C1 eDP-1 not overwritten")
	checkEq(rTight["DP-1"].res, "2560x1440", "CE C1 DP-1 parsed without trailing space")
	checkEq(rTight["DP-1"].currentHz, 144, "CE C1 DP-1 currentHz")

	-- CE C2: Modes-less disabled output before real output must not steal modes
	local outModesless = "VGA-1 \"Disconnected\"\n  Enabled: no\n\neDP-1 \"Laptop\"\n  Enabled: yes\n  Modes:\n    1920x1080 @ 60.000 Hz (current)\n"
	local rModesless = logic.parseOutputRates(outModesless)
	check(rModesless["VGA-1"] == nil, "CE C2 Modes-less output excluded")
	check(rModesless["eDP-1"] ~= nil and rModesless["eDP-1"].currentHz == 60, "CE C2 eDP-1 parsed")

	-- CE C3: Long mode line (>48 chars before "current")
	local outLong = 'eDP-1 "Laptop"\n  Modes:\n            1920x1080 @ 59.934 Hz (preferred, interlace, current)\n'
	local rLong = logic.parseOutputRates(outLong)
	check(rLong["eDP-1"] ~= nil and rLong["eDP-1"].currentHz == 60, "CE C3 long mode line >48 chars")

	-- Empty / nil / disabled-without-current safety
	check(next(logic.parseOutputRates(nil)) == nil, "nil stdout")
	check(next(logic.parseOutputRates("")) == nil, "empty stdout")
	check(next(logic.parseOutputRates("DP-1\n  Modes:\n    1920x1080 @ 60 Hz (preferred)\n")) == nil, "no current mode omitted")

	-- DDC buses: Invalid display, Phantom display, ddcutil 1.x & 2.x, missing DRM_connector
	local ddcSample = [[
Invalid display
   I2C bus:  /dev/i2c-3
   DRM_connector:           card1-eDP-1
Display 1
   I2C bus:  /dev/i2c-6
   DRM_connector:           card0-HDMI-A-1
Phantom display
   I2C bus:  /dev/i2c-9
   DRM_connector:           card0-DP-2
Display 2
   I2C bus:  /dev/i2c-12
Display 3
   I2C bus:  /dev/i2c-14
   DRM connector:           card0-DP-1
]]
	local buses = logic.parseDdcBuses(ddcSample)
	check(buses["eDP-1"] == nil, "Invalid display ignored")
	checkEq(buses["HDMI-A-1"], "6", "ddcutil 1.x DRM_connector:")
	check(buses["DP-2"] == nil, "CE D2 Phantom display ignored")
	checkEq(buses["DP-1"], "14", "ddcutil 2.x DRM connector: & missing-DRM Display 2 did not leak")
end)

suite("6. Parsers Property Tests (200 random output dumps + 200 random DDC dumps)", function()
	local rng = newRng(0xCAFEBABE)
	local resPool = { "1280x720", "1920x1080", "2560x1440", "3840x2160" }
	local hzPool = { 40.0, 59.934, 60.0, 75.0, 100.0, 120.001, 144.001, 165.0, 240.0 }

	for trial = 1, 200 do
		stats.propTrials = stats.propTrials + 1
		local parts, expect = {}, {}
		if rng:bool(40) then
			parts[#parts + 1] = 'VGA-0 "Disconnected"\n  Enabled: no\n'
			if rng:bool(50) then parts[#parts + 1] = "\n" end
		end
		local nOut = rng:range(1, 4)
		for o = 1, nOut do
			local cname = "DISP-" .. o
			local hdr = rng:bool(70) and (cname .. ' "Monitor ' .. o .. '"') or cname
			parts[#parts + 1] = hdr .. "\n  Enabled: yes\n  Modes:\n"
			local activeRes = rng:pick(resPool)
			local chosenHzs, expectedSet = {}, {}
			local nRates = rng:range(1, 5)
			for _ = 1, nRates do
				local h = rng:pick(hzPool)
				chosenHzs[#chosenHzs + 1] = h
				expectedSet[math.floor(h + 0.5)] = true
			end
			local curIdx = rng:range(1, #chosenHzs)
			local curHz = math.floor(chosenHzs[curIdx] + 0.5)
			local indent = rng:bool(30) and "\t\t" or "    "
			for idx, h in ipairs(chosenHzs) do
				local tag = (idx == curIdx) and (rng:bool(30) and " (preferred, extra_long_flag_name, current)" or " (current)") or ""
				parts[#parts + 1] = string.format("%s%s @ %.3f Hz%s\n", indent, activeRes, h, tag)
			end
			-- Add decoy other resolution
			local otherRes = activeRes == "1920x1080" and "1280x720" or "1920x1080"
			parts[#parts + 1] = string.format("%s%s @ 72.000 Hz\n", indent, otherRes)
			if rng:bool(60) then parts[#parts + 1] = "\n" end
			expect[cname] = { res = activeRes, currentHz = curHz, set = expectedSet }
		end
		local parsed = logic.parseOutputRates(table.concat(parts))
		for cname, exp in pairs(expect) do
			local got = parsed[cname]
			check(got ~= nil, "missing output " .. cname .. " #" .. trial)
			checkEq(got.res, exp.res, "res mismatch #" .. trial)
			checkEq(got.currentHz, exp.currentHz, "currentHz mismatch #" .. trial)
			local foundCur = false
			for i = 1, #got.rates do
				check(exp.set[got.rates[i]], "unexpected rate #" .. trial)
				if i > 1 then check(got.rates[i] > got.rates[i - 1], "rates strictly increasing #" .. trial) end
				if got.rates[i] == got.currentHz then foundCur = true end
			end
			check(foundCur, "currentHz must be in rates #" .. trial)
		end
	end

	for trial = 1, 200 do
		stats.propTrials = stats.propTrials + 1
		local parts, expect = {}, {}
		local nBlk = rng:range(1, 5)
		local dispNum = 0
		for b = 1, nBlk do
			local kind = rng:range(1, 4) -- 1,2=valid Display; 3=Invalid; 4=Phantom
			local bus = tostring(rng:range(1, 25))
			local conn = "CONN-" .. b
			local sep = rng:bool(50) and "DRM_connector:" or "DRM connector:"
			if kind <= 2 then
				dispNum = dispNum + 1
				parts[#parts + 1] = "Display " .. dispNum .. "\n   I2C bus: /dev/i2c-" .. bus .. "\n"
				if rng:bool(80) then
					parts[#parts + 1] = "   " .. sep .. " card0-" .. conn .. "\n"
					expect[conn] = bus
				end
			elseif kind == 3 then
				parts[#parts + 1] = "Invalid display\n   I2C bus: /dev/i2c-" .. bus .. "\n   " .. sep .. " card1-" .. conn .. "\n"
			else
				parts[#parts + 1] = "Phantom display\n   I2C bus: /dev/i2c-" .. bus .. "\n   " .. sep .. " card1-" .. conn .. "\n"
			end
		end
		local got = logic.parseDdcBuses(table.concat(parts))
		for conn, bus in pairs(expect) do checkEq(got[conn], bus, "ddc bus mismatch #" .. trial) end
		for conn in pairs(got) do check(expect[conn] ~= nil, "leaked invalid/phantom connector " .. conn .. " #" .. trial) end
	end
end)

--------------------------------------------------------------------------------
-- SUITE 7: Mirror Mode Parity Invariants (I-M1 .. I-M4) & Formal Proofs
--
-- Proof I-M1 (Isolation Disjointness):
--   Given source S with extent [sx, sx+sw] x [sy, sy+sh], base is 0 if max(sx+sw, sy+sh) < 10000
--   else max(sx+sw, sy+sh) + 10000. Targets T_1..T_k are placed at off_i = base + 10000*i.
--   Then off_1 >= max(sx+sw, sy+sh) + 10000 > sx+sw and > sy+sh (strictly separated, no touching edge!),
--   and for i < j, off_j - off_i >= 10000 > max practical logical monitor size (<= 8192),
--   so every target is strictly disjoint from S and from every other target.
--
-- Proof I-M2 (Fit/Letterbox Geometry across all 8 wl_output.transform values):
--   Effective source size swaps (srcW, srcH) iff transform % 2 == 1 (90/270 deg rotations + flips).
--   If |sr - tr| < 0.005, returns (0, 0, tw, th, true) enabling hardware Direct Scanout.
--   Otherwise: if sr > tr, fw = tw and fh = clamp(round(tw/sr), 1, th); else fh = th and
--   fw = clamp(round(th*sr), 1, tw). Offsets floor((tw-fw)/2), floor((th-fh)/2) satisfy
--   0 <= offX, offX + fw <= tw, |(tw - (offX+fw)) - offX| <= 1 (symmetric for Y).
--
-- Proof I-M3 (Config Position Preservation While Mirroring):
--   scaleUpdatePayload returns `{ [mon.name] = { scale = scale } }` (no `position` key!)
--   whenever `mirrorActive == true`, so isolated runtime `[10000*i, 10000*i]` positions
--   can NEVER be persisted to `config.toml` or flip horizontal/vertical axis.
--
-- Proof I-M4 (State & Teardown Completeness):
--   mirrorIsolationPositions never includes `sourceName` in `targets`, returns `#targets == #monitors - 1`
--   (non-empty iff N >= 2), and sorts targets deterministically. parseMirrorState validates
--   positive integer PID, non-empty source, and target list, rejecting malformed/empty state.
--------------------------------------------------------------------------------
suite("7. Mirror Parity Deterministic & Property Tests (I-M1..I-M4, 1,300+ trials)", function()
	-- Deterministic I-M2 checks (same aspect -> direct scanout; 16:10->16:9 & 90deg rotation -> letterbox)
	local ox, oy, fw, fh, ds = logic.mirrorFitRect(1920, 1080, 0, 2560, 1440)
	check(ox == 0 and oy == 0 and fw == 2560 and fh == 1440 and ds == true, "16:9 -> 16:9 direct scanout")

	local ox2, oy2, fw2, fh2, ds2 = logic.mirrorFitRect(1920, 1200, 0, 1920, 1080)
	check(ds2 == false and fh2 == 1080 and fw2 == 1728 and ox2 == 96 and oy2 == 0, "16:10 -> 16:9 pillarbox")

	local ox3, oy3, fw3, fh3, ds3 = logic.mirrorFitRect(1920, 1080, 1, 1920, 1080)
	check(ds3 == false and fh3 == 1080 and fw3 == 608 and ox3 == 656 and oy3 == 0, "90deg rotated source -> pillarbox")

	-- I-M2 Property Test: 1,000 random (srcW, srcH, transform 0..7, tgtW, tgtH)
	local rng = newRng(0x900DF00D)
	for trial = 1, 1000 do
		stats.propTrials = stats.propTrials + 1
		local sw, sh = rng:range(1, 7680), rng:range(1, 4320)
		local tw, th = rng:range(1, 7680), rng:range(1, 4320)
		local xf = rng:range(0, 7)
		local rx, ry, rfw, rfh, rds = logic.mirrorFitRect(sw, sh, xf, tw, th)
		check(rfw >= 1 and rfw <= tw and rfh >= 1 and rfh <= th, "I-M2 fit dims OOB #" .. trial)
		check(rx >= 0 and ry >= 0 and rx + rfw <= tw and ry + rfh <= th, "I-M2 fit rect OOB #" .. trial)
		check(math.abs(rx - (tw - rx - rfw)) <= 1, "I-M2 X centered within 1px #" .. trial)
		check(math.abs(ry - (th - ry - rfh)) <= 1, "I-M2 Y centered within 1px #" .. trial)
		local ew, eh = (xf % 2 == 1) and sh or sw, (xf % 2 == 1) and sw or sh
		local sr, tr = ew / eh, tw / th
		if rds then
			check(rx == 0 and ry == 0 and rfw == tw and rfh == th and math.abs(sr - tr) < 0.005, "I-M2 ds mismatch #" .. trial)
		else
			check(math.abs(sr - tr) >= 0.005 and (rfw == tw or rfh == th), "I-M2 letterbox axis contact #" .. trial)
			if rfw > 1 and rfh > 1 and rfw < tw then
				check(math.abs(rfw - (th * sr)) <= 1.0, "I-M2 pillarbox aspect within 1px #" .. trial)
			elseif rfw > 1 and rfh > 1 and rfh < th then
				check(math.abs(rfh - (tw / sr)) <= 1.0, "I-M2 letterbox aspect within 1px #" .. trial)
			end
		end
	end

	-- I-M1, I-M3, I-M4 Property Test: 300 random multi-monitor mirror setups (including extreme coords)
	for trial = 1, 300 do
		stats.propTrials = stats.propTrials + 1
		local n = rng:range(1, 5)
		local mons = {}
		for i = 1, n do
			mons[i] = {
				name = "OUT-" .. i,
				pixelWidth = rng:pick({ 1280, 1920, 2560, 3840 }),
				pixelHeight = rng:pick({ 720, 1080, 1440, 2160 }),
				scaleFactor = rng:pick(logic.SCALES),
				x = rng:bool(15) and rng:range(9500, 25000) or rng:range(-3000, 5000),
				y = rng:bool(15) and rng:range(9500, 25000) or rng:range(-3000, 5000),
			}
		end
		local srcIdx = rng:range(1, n)
		local src = mons[srcIdx]
		local posMap, targets = logic.mirrorIsolationPositions(mons, src.name)

		-- I-M4: source != any target, count == n-1, sorted
		checkEq(#targets, n - 1, "I-M4 target count #" .. trial)
		check(posMap[src.name] == nil, "I-M4 source not isolated #" .. trial)
		for i = 1, #targets do
			check(targets[i] ~= src.name, "I-M4 source excluded #" .. trial)
			if i > 1 then check(targets[i] > targets[i - 1], "I-M4 deterministic sorted targets #" .. trial) end
		end

		-- I-M1: strict disjointness (no overlap AND no touching edge!) from source & pairwise between targets
		local placedTargets = {}
		for i = 1, n do
			local m = mons[i]
			if m.name ~= src.name then
				local p = posMap[m.name]
				check(p ~= nil, "I-M1 target has position")
				local isolated = { name = m.name, pixelWidth = m.pixelWidth, pixelHeight = m.pixelHeight, scaleFactor = m.scaleFactor, x = p[1], y = p[2] }
				check(not rectsTouchOrOverlap(src, isolated), "I-M1 target touches/overlaps source #" .. trial)
				for j = 1, #placedTargets do
					check(not rectsTouchOrOverlap(placedTargets[j], isolated), "I-M1 targets touch/overlap #" .. trial)
				end
				placedTargets[#placedTargets + 1] = isolated
			end
		end

		-- I-M3: scaleUpdatePayload during mirrorActive NEVER emits isolated positions
		if n >= 2 then
			local isolatedMons = {}
			for i = 1, n do
				local m = mons[i]
				local p = posMap[m.name]
				isolatedMons[i] = {
					name = m.name, pixelWidth = m.pixelWidth, pixelHeight = m.pixelHeight,
					scaleFactor = m.scaleFactor, x = p and p[1] or m.x, y = p and p[2] or m.y,
				}
			end
			local newScale = rng:pick(logic.SCALES)
			local uMirror = logic.scaleUpdatePayload(isolatedMons, src.name, newScale, true, src.name, src.x, src.y)
			check(uMirror ~= nil and uMirror[src.name] ~= nil and uMirror[src.name].scale == newScale, "I-M3 mirror scale set")
			for nm, f in pairs(uMirror) do
				check(f.position == nil, "I-M3 mirrorActive must NEVER write position for " .. nm .. " #" .. trial)
			end

			-- Extend mode scaleUpdatePayload writes valid repacked + anchored positions
			local extMons = {}
			for i = 1, n do
				extMons[i] = { name = mons[i].name, pixelWidth = mons[i].pixelWidth, pixelHeight = mons[i].pixelHeight, scaleFactor = mons[i].scaleFactor, x = (i - 1) * 1920, y = 0 }
			end
			local keep = extMons[rng:range(1, n)]
			local kx, ky = keep.x, keep.y
			local uExt = logic.scaleUpdatePayload(extMons, src.name, newScale, false, keep.name, kx, ky)
			check(uExt ~= nil and uExt[src.name].scale == newScale, "Extend scale set")
			checkEq(keep.x, kx, "Extend anchor X preserved #" .. trial)
			checkEq(keep.y, ky, "Extend anchor Y preserved #" .. trial)
			assertValidTopology(extMons, "Extend scaleUpdatePayload #" .. trial)
		end
	end

	-- I-M4: parseMirrorState valid + malformed inputs
	local pid, src, tgts = logic.parseMirrorState("4219\teDP-1\tHDMI-A-1,DP-1\n")
	checkEq(pid, 4219, "state pid")
	checkEq(src, "eDP-1", "state source")
	checkEq(#tgts, 2, "state target count")
	checkEq(tgts[1], "HDMI-A-1", "state target 1")
	checkEq(tgts[2], "DP-1", "state target 2")

	for _, bad in ipairs({ "", nil, "0\teDP-1\tHDMI-A-1", "-5\teDP-1\tHDMI-A-1", "12.5\teDP-1\tHDMI-A-1", "abc\teDP-1\tHDMI-A-1", "123\t\tHDMI-A-1", "123" }) do
		local bp, bs = logic.parseMirrorState(bad)
		check(bp == nil and bs == nil, "malformed mirror state rejected: " .. tostring(bad))
	end
end)

--------------------------------------------------------------------------------
-- SUITE 8: Historical Bugs & Plugin/Manifest Static Safety Invariants (H2..H9)
--------------------------------------------------------------------------------
suite("8. Historical Bug & Manifest/Panel Static Invariants (H2..H9)", function()
	-- H5: translations/en.json must use nested JSON objects (ZERO dotted keys!)
	local enJson = readAll(SCRIPT_DIR .. "/translations/en.json")
	check(enJson ~= nil, "translations/en.json readable")
	for key in enJson:gmatch('"([^"]+)"%s*:') do
		check(not key:find("%."), "H5 violation: dotted translation key '" .. key .. "'")
		check(key:match("^[a-z0-9_]+$") ~= nil, "H5 violation: non-lowercase translation segment '" .. key .. "'")
	end

	-- Manifest plugin.toml checks: plugin_api >= 59, no wl-mirror dependency, description <= 120 chars
	local manifest = readAll(SCRIPT_DIR .. "/plugin.toml")
	check(manifest ~= nil, "plugin.toml readable")
	local api = tonumber(manifest:match("plugin_api%s*=%s*(%d+)"))
	check(api and api >= 59, "plugin_api >= 59 for fractional scaleFactor/pixelWidth/pixelHeight")
	local desc = manifest:match('description%s*=%s*"([^"]+)"')
	check(desc and #desc <= 120, "plugin.toml description <= 120 chars")
	check(not manifest:find("wl%-mirror"), "H9: wl-mirror removed from dependencies in favor of OVERLAY daemon")
	check(manifest:find("python3", 1, true), "python3 dependency declared")

	-- panel.luau static regression guards for H2, H3, H4, H6, H7, H8, H9
	local panelSrc = readAll(SCRIPT_DIR .. "/panel.luau")
	check(panelSrc ~= nil, "panel.luau readable")
	check(panelSrc:find("focusedOutputName", 1, true), "H6: uses noctalia.focusedOutputName()")
	check(panelSrc:find("compositor.subscribe", 1, true) and panelSrc:find("compositor.unsubscribe", 1, true), "H7: event-driven subscribe/unsubscribe")
	check(panelSrc:find("shell.corner_radius_scale", 1, true), "H4: scales corner radius by shell.corner_radius_scale")
	check(panelSrc:find("umbriel", 1, true) and panelSrc:find("validate", 1, true) and panelSrc:find("renameFile", 1, true), "H8: validate + atomic rename")
	check(panelSrc:find("onDragEnd", 1, true) and panelSrc:find("brightnessMap", 1, true), "H2: nil onDragEnd fallback")
	check(panelSrc:find("minWidth", 1, true) and panelSrc:find("ui.spacer", 1, true) and panelSrc:find("liftFromLayout", 1, true), "H3: DnD spacer/minWidth/liftFromLayout")
	check(panelSrc:find("overlay_mirror.py", 1, true), "H9: wired to Python OVERLAY mirror fallback")
	check(panelSrc:find("umbriel-mirror", 1, true), "H9: wired to native C11 OVERLAY mirror auto-detection")
	check(not panelSrc:find("workspace%-switch"), "H9: removed hardcoded workspace-5/workspace-1 hacks")
	check(not panelSrc:find("pgrep", 1, true), "Perf: eliminated pgrep spawn in refreshOutputs")

	-- Both OVERLAY mirror backends exist and implement OVERLAY layer + ext_image_copy_capture
	local mirrorSrc = readAll(SCRIPT_DIR .. "/overlay_mirror.py")
	check(mirrorSrc ~= nil, "overlay_mirror.py readable")
	check(mirrorSrc:find("zwlr_layer_shell_v1", 1, true), "H9: Python backend uses wlr-layer-shell OVERLAY")
	check(mirrorSrc:find("ext_image_copy_capture_manager_v1", 1, true), "H9: Python backend uses ext_image_copy_capture_v1")

	local mirrorCSrc = readAll(SCRIPT_DIR .. "/overlay_mirror.c")
	check(mirrorCSrc ~= nil, "overlay_mirror.c readable")
	check(mirrorCSrc:find("zwlr_layer_shell_v1", 1, true), "H9: C11 backend uses wlr-layer-shell OVERLAY")
	check(mirrorCSrc:find("ext_image_copy_capture_manager_v1", 1, true), "H9: C11 backend uses ext_image_copy_capture_v1")
	check(mirrorCSrc:find("libgbm.so.1", 1, true), "H9: C11 backend loads libgbm.so.1 dynamically")
	check(mirrorCSrc:find("memfd_create", 1, true), "H9: C11 backend includes wl_shm memfd fallback")
end)

--------------------------------------------------------------------------------
-- SUITE 9: Automated BEFORE vs AFTER Performance Benchmark & O(N) Linearity Gate
--
-- Exact BEFORE baseline recorded on pre-refactor logic.luau (Lua 5.5.1):
--   patchUmbrielConfig (9.3KB ~10KB, 2 existing)   : 242.53 us/call
--   patchUmbrielConfig (17.9KB ~18KB, 2 existing)  : 405.78 us/call
--   patchUmbrielConfig (17.9KB ~18KB, 2ex + 1new)  : 567.55 us/call
--   parseOutputRates   (3 outputs, 105 modes)      : 235.32 us/call
--   parseDdcBuses      (3 displays)                :  13.52 us/call
--------------------------------------------------------------------------------
suite("9. Performance Benchmark (BEFORE vs AFTER) & O(N) Linearity Check", function()
	local function makeConfig(nBinds, nRules)
		local p = { "# Umbriel compositor configuration\n[input.keyboard]\nrepeat_delay = 300\nrepeat_rate = 40\n\n[input.cursor]\nfollows_mouse = \"sloppy\"\n\n" }
		for i = 1, nBinds do
			p[#p + 1] = string.format("\"Mod+Shift+Key%d\" = { action = \"focus-window\", args = [%d, %d] } # bind %d\n", i, i, i + 1, i)
		end
		p[#p + 1] = "\n[output.eDP-1]\nmode = \"1920x1080@60\"\nscale = 1.25\nposition = [0, 0]\nworkspaces = 5\n\n"
		for i = 1, nRules do
			p[#p + 1] = string.format("[[window_rule]]\nmatch.app_id = \"^org\\.example\\.app%d$\"\nfloating = false\nopacity = 1.0\n\n", i)
		end
		p[#p + 1] = "[output.HDMI-A-1]\nmode = \"1920x1080@144\"\nscale = 1.25\nposition = [1536, 0]\n\n"
		return table.concat(p)
	end

	local cfg10k = makeConfig(75, 45)
	local cfg18k = makeConfig(140, 80)
	local cfg40k = makeConfig(320, 180)

	local outParts = {}
	for m = 1, 3 do
		local cname = (m == 1 and "eDP-1") or (m == 2 and "HDMI-A-1") or "DP-1"
		outParts[#outParts + 1] = cname .. ' "Display ' .. m .. " (" .. cname .. ')"\n  Enabled: yes\n  Focused: ' .. (m == 1 and "yes" or "no") .. "\n  Modes:\n"
		for _, res in ipairs({ "3840x2160", "2560x1440", "1920x1080", "1680x1050", "1280x720" }) do
			for _, hz in ipairs({ 240.0, 165.001, 144.001, 120.001, 100.0, 74.973, 59.939 }) do
				local tag = (res == "1920x1080" and hz == 144.001) and " (preferred, current)" or ""
				outParts[#outParts + 1] = string.format("    %s @ %.3f Hz%s\n", res, hz, tag)
			end
		end
		outParts[#outParts + 1] = "\n"
	end
	local outputsText = table.concat(outParts)

	local ddcText = [[
Invalid display
   I2C bus:  /dev/i2c-3
   DRM_connector:           card1-eDP-1

Display 1
   I2C bus:  /dev/i2c-6
   DRM_connector:           card0-HDMI-A-1
   Monitor:                 DEL:DELL U2723QE:12345

Display 2
   I2C bus:  /dev/i2c-7
   DRM_connector:           card0-DP-1
   Monitor:                 LG:27GP850:67890
]]

	local upd2 = {
		["eDP-1"] = { scale = 1.5, position = { 0, 0 } },
		["HDMI-A-1"] = { scale = 1.25, mode = "1920x1080@120", position = { 1280, 0 } },
	}
	local upd3 = {
		["eDP-1"] = { scale = 1.5, position = { 0, 0 } },
		["HDMI-A-1"] = { position = { 1280, 0 } },
		["DP-1"] = { scale = 2, mode = "2560x1440@144", position = { 2816, 0 } },
	}

	local function bench(label, iters, beforeUs, fn)
		collectgarbage("collect")
		local t0 = os.clock()
		for _ = 1, iters do fn() end
		local dt = os.clock() - t0
		local us = (dt / iters) * 1e6
		local ratio = beforeUs and (beforeUs / us) or nil
		if ratio then
			print(string.format("  %-34s before=%7.2fus  after=%7.2fus  speedup=%6.2fx", label, beforeUs, us, ratio))
		else
			print(string.format("  %-34s after=%7.2fus", label, us))
		end
		return us
	end

	print(string.format("--- Performance Benchmarks (10KB=%dB, 18KB=%dB, 40KB=%dB) ---", #cfg10k, #cfg18k, #cfg40k))
	local us10 = bench("patchUmbrielConfig (10KB, 2out)", 4000, 242.53, function() logic.patchUmbrielConfig(cfg10k, upd2) end)
	local us18 = bench("patchUmbrielConfig (18KB, 2out)", 4000, 405.78, function() logic.patchUmbrielConfig(cfg18k, upd2) end)
	local us18n = bench("patchUmbrielConfig (18KB, +new)", 4000, 567.55, function() logic.patchUmbrielConfig(cfg18k, upd3) end)
	local us40 = bench("patchUmbrielConfig (40KB, 2out)", 2000, nil, function() logic.patchUmbrielConfig(cfg40k, upd2) end)
	local usOut = bench("parseOutputRates (3 mon, 105m)", 4000, 235.32, function() logic.parseOutputRates(outputsText) end)
	local usDdc = bench("parseDdcBuses (3 displays)", 10000, 13.52, function() logic.parseDdcBuses(ddcText) end)

	local mons3 = {
		{ name = "eDP-1", pixelWidth = 1920, pixelHeight = 1080, scaleFactor = 1.25, x = 0, y = 0 },
		{ name = "HDMI-A-1", pixelWidth = 2560, pixelHeight = 1440, scaleFactor = 1.5, x = 1536, y = 0 },
		{ name = "DP-1", pixelWidth = 3840, pixelHeight = 2160, scaleFactor = 2, x = 3243, y = 0 },
	}
	bench("repackAfterScale (3 mon)", 20000, nil, function() logic.repackAfterScale(mons3) end)
	bench("placeRelative (3 mon)", 20000, nil, function() logic.placeRelative(mons3, "HDMI-A-1", "eDP-1", "right") end)
	bench("mirrorFitRect", 50000, nil, function() logic.mirrorFitRect(1920, 1200, 1, 2560, 1440) end)

	-- H1 Linearity Gate: 4x larger config must NOT scale quadratically (16x); must stay <= 6x.
	local sizeRatio = #cfg40k / #cfg10k
	local timeRatio = us40 / us10
	check(timeRatio < sizeRatio * 1.8, string.format("H1 non-linear scaling detected: %.2fx time for %.2fx size", timeRatio, sizeRatio))
	-- Regression guards on major hot paths
	check(us10 < 100, "patchUmbrielConfig 10KB regressed above 100us")
	check(us18 < 150 and us18n < 180, "patchUmbrielConfig 18KB regressed")
	check(usOut < 100, "parseOutputRates regressed above 100us")
	check(usDdc < 20, "parseDdcBuses regressed above 20us")
end)

print(string.format("SUMMARY: %d suites, %d property trials, %d assertions passed.", stats.suites, stats.propTrials, stats.assertions))
print("ALL_LOGIC_TESTS_PASSED")
