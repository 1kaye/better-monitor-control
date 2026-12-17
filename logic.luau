-- Pure logic for monitor layout math, mirror geometry, and zero-split Umbriel config patching.
local M = { SCALES = { 1, 1.25, 1.5, 2, 3 } }
local floor, abs, max, min, huge = math.floor, math.abs, math.max, math.min, math.huge
local byte, sub, find, fmt, concat, sort = string.byte, string.sub, string.find, string.format, table.concat, table.sort

local function round(n) return floor(n + 0.5) end
local function num(v, d) return (type(v) == "number" and v == v and v ~= huge and v ~= -huge) and v or d end
local function skipWs(s, i, lim) while i <= lim and (byte(s, i) == 32 or byte(s, i) == 9) do i = i + 1 end; return i end
local function lineStart(s, p, lo) while p > lo and byte(s, p - 1) ~= 10 do p = p - 1 end; return p end

function M.logicalSize(mon)
	local s = num(mon.scaleFactor or mon.scale, 1); if s <= 0 then s = 1 end
	local pw, ph = num(mon.pixelWidth, 0), num(mon.pixelHeight, 0)
	if pw > 0 and ph > 0 then return max(1, round(pw / s)), max(1, round(ph / s)) end
	local w, h = num(mon.width, 0), num(mon.height, 0)
	return max(1, round(w > 0 and w or 1920)), max(1, round(h > 0 and h or 1080))
end
function M.normalize(monitors)
	local n, minX, minY = #monitors, huge, huge; if n == 0 then return end
	for i = 1, n do local mx, my = num(monitors[i].x, 0), num(monitors[i].y, 0); if mx < minX then minX = mx end; if my < minY then minY = my end end
	for i = 1, n do monitors[i].x, monitors[i].y = round(num(monitors[i].x, 0) - minX), round(num(monitors[i].y, 0) - minY) end
end
function M.anchorOutput(monitors, keepName, keepX, keepY)
	if not keepName or not num(keepX) or not num(keepY) then return end
	for i = 1, #monitors do
		if monitors[i].name == keepName then
			local dx, dy = round(keepX) - num(monitors[i].x, 0), round(keepY) - num(monitors[i].y, 0)
			if dx ~= 0 or dy ~= 0 then for j = 1, #monitors do monitors[j].x, monitors[j].y = num(monitors[j].x, 0) + dx, num(monitors[j].y, 0) + dy end end
			return
		end
	end
end
function M.layoutAxis(monitors)
	if #monitors < 2 then return "horizontal" end
	local minCX, maxCX, minCY, maxCY = huge, -huge, huge, -huge
	for i = 1, #monitors do
		local w, h = M.logicalSize(monitors[i]); local cx, cy = num(monitors[i].x, 0) + w * 0.5, num(monitors[i].y, 0) + h * 0.5
		if cx < minCX then minCX = cx end; if cx > maxCX then maxCX = cx end; if cy < minCY then minCY = cy end; if cy > maxCY then maxCY = cy end
	end
	return (maxCY - minCY > maxCX - minCX) and "vertical" or "horizontal"
end
local function sortOrder(order, vert)
	for i = 2, #order do
		local cur, j = order[i], i - 1
		local cp, cs, cn = vert and num(cur.y, 0) or num(cur.x, 0), vert and num(cur.x, 0) or num(cur.y, 0), cur.name or ""
		while j >= 1 do
			local o = order[j]; local op, os = vert and num(o.y, 0) or num(o.x, 0), vert and num(o.x, 0) or num(o.y, 0)
			if op > cp or (op == cp and (os > cs or (os == cs and (o.name or "") > cn))) then order[j + 1] = o; j = j - 1 else break end
		end
		order[j + 1] = cur
	end
	return order
end
local function packOrder(order, vert)
	local n, ws, hs, maxW, maxH, cur = #order, {}, {}, 0, 0, 0
	for i = 1, n do ws[i], hs[i] = M.logicalSize(order[i]); if ws[i] > maxW then maxW = ws[i] end; if hs[i] > maxH then maxH = hs[i] end end
	for i = 1, n do
		if vert then order[i].x, order[i].y, cur = round((maxW - ws[i]) * 0.5), cur, cur + hs[i]
		else order[i].x, order[i].y, cur = cur, round((maxH - hs[i]) * 0.5), cur + ws[i] end
	end
end
function M.repackAfterScale(monitors, axisOverride)
	if #monitors < 2 then return end
	local vert, order = (axisOverride or M.layoutAxis(monitors)) == "vertical", {}
	for i = 1, #monitors do order[i] = monitors[i] end; packOrder(sortOrder(order, vert), vert)
end
function M.placeRelative(monitors, dragName, anchorName, dir)
	local n, dragged, anchor = #monitors, nil, nil
	for i = 1, n do if monitors[i].name == dragName then dragged = monitors[i] end; if monitors[i].name == anchorName then anchor = monitors[i] end end
	if not dragged or n < 2 or dragged == anchor then return false end
	if dir == "swap" then
		if not anchor then return false end
		local vert, order, di, ai = M.layoutAxis(monitors) == "vertical", {}, nil, nil
		for i = 1, n do order[i] = monitors[i] end; sortOrder(order, vert)
		for i = 1, n do if order[i] == dragged then di = i elseif order[i] == anchor then ai = i end end
		if di and ai then order[di], order[ai] = order[ai], order[di] end; packOrder(order, vert); return true
	end
	local vert = (dir == "top" or dir == "bottom")
	if not vert and dir ~= "left" and dir ~= "right" then return false end
	local others, order, before = {}, {}, (dir == "left" or dir == "top")
	for i = 1, n do if monitors[i] ~= dragged then others[#others + 1] = monitors[i] end end
	sortOrder(others, vert); if anchorName == "auto" then anchor = before and others[1] or others[#others] end
	if not anchor then return false end
	for i = 1, #others do
		if others[i] == anchor and before then order[#order + 1] = dragged end; order[#order + 1] = others[i]
		if others[i] == anchor and not before then order[#order + 1] = dragged end
	end
	packOrder(order, vert); return true
end
function M.edgeAccepts(ordered, isVert)
	local n, all, notFirst, notLast = #ordered, {}, {}, {}
	for i = 1, n do local t = "mon-" .. ordered[i].name; all[i] = t; if i > 1 then notFirst[#notFirst + 1] = t end; if i < n then notLast[#notLast + 1] = t end end
	return isVert and notFirst or all, isVert and notLast or all, isVert and all or notFirst, isVert and all or notLast
end
function M.formatScale(s) s = num(s, 1); return s == 0 and "0.0" or (floor(s) == s and fmt("%.1f", s) or tostring(s)) end
function M.mirrorFitRect(srcW, srcH, transform, tgtW, tgtH)
	local sw, sh, tw, th = max(1, round(num(srcW, 1))), max(1, round(num(srcH, 1))), max(1, round(num(tgtW, 1))), max(1, round(num(tgtH, 1)))
	local odd = ((transform or 0) % 2) == 1; local ew, eh = odd and sh or sw, odd and sw or sh
	local sr, tr = ew / eh, tw / th; if abs(sr - tr) < 0.005 then return 0, 0, tw, th, true end
	local fw, fh = sr > tr and tw or max(1, min(tw, round(th * sr))), sr > tr and max(1, min(th, round(tw / sr))) or th
	return floor((tw - fw) * 0.5), floor((th - fh) * 0.5), fw, fh, false
end
function M.mirrorIsolationPositions(monitors, sourceName)
	local base, targets, pos = 0, {}, {}
	for i = 1, #monitors do
		local m = monitors[i]
		if m.name == sourceName then
			local w, h = M.logicalSize(m); local sx, sy = num(m.x, 0), num(m.y, 0)
			if sx + w >= 10000 or sy + h >= 10000 then base = max(sx + w, sy + h) + 10000 end
		elseif m.name then targets[#targets + 1] = m.name end
	end
	sort(targets); for i = 1, #targets do local off = base + 10000 * i; pos[targets[i]] = { off, off } end
	return pos, targets
end
function M.scaleUpdatePayload(monitors, selectedName, scale, mirrorActive, openOutput, keepX, keepY)
	local mon; for i = 1, #monitors do if monitors[i].name == selectedName then mon = monitors[i]; break end end
	if not mon then return nil end; mon.scaleFactor = scale
	if mirrorActive then return { [mon.name] = { scale = scale } } end
	M.repackAfterScale(monitors); if openOutput then M.anchorOutput(monitors, openOutput, keepX, keepY) end
	local updates = {}; for i = 1, #monitors do local m = monitors[i]; updates[m.name] = { scale = (m == mon) and scale or nil, position = { m.x, m.y } } end
	return updates
end
function M.parseMirrorState(raw)
	if type(raw) ~= "string" or raw == "" then return nil, nil, nil end
	local line = sub(raw, 1, (find(raw, "\n", 1, true) or (#raw + 1)) - 1)
	local t1 = find(line, "\t", 1, true); local pid = t1 and tonumber(sub(line, 1, t1 - 1))
	if not pid or pid <= 0 or floor(pid) ~= pid then return nil, nil, nil end
	local t2 = find(line, "\t", t1 + 1, true); local src = t2 and sub(line, t1 + 1, t2 - 1) or sub(line, t1 + 1)
	if src == "" then return nil, nil, nil end
	local targets, p = {}, t2 and (t2 + 1) or (#line + 1)
	while p <= #line do local c = find(line, ",", p, true) or (#line + 1); if c > p then targets[#targets + 1] = sub(line, p, c - 1) end; p = c + 1 end
	return pid, src, targets
end

-- Zero-split byte-offset TOML patcher for [output.<name>] sections.
local function findSectionEnd(s, startPos, len)
	local p, depth = startPos, 0
	while p <= len do
		local hit = find(s, depth == 0 and "[" or "]", p, true); if not hit then return len end
		local ls, nl = lineStart(s, hit, startPos), find(s, "\n", hit, true) or (len + 1)
		local f, le = skipWs(s, ls, nl - 1), nl - 1
		if depth == 0 and f == hit and byte(s, f) == 91 then
			local dbl = f + 1 <= le and byte(s, f + 1) == 91
			local cl = find(s, dbl and "]]" or "]", f + (dbl and 2 or 1), true)
			local after = cl and cl <= le and skipWs(s, cl + (dbl and 2 or 1), le)
			if after and (after > le or byte(s, after) == 35 or byte(s, after) == 13) then return ls - 1 end
		end
		if f <= le and byte(s, f) ~= 35 then
			local rb = depth == 0 and find(s, "]", hit + 1, true)
			if depth ~= 0 or not rb or rb > le or (find(s, "[", hit + 1, true) or (le + 1)) <= le then
				local d, q, i = 0, 0, f
				while i <= le do
					local c = byte(s, i)
					if q ~= 0 then if c == 92 and q == 34 then i = i + 1 elseif c == q then q = 0 end
					elseif c == 35 then break elseif c == 34 or c == 39 then q = c
					elseif c == 91 then d = d + 1 elseif c == 93 then d = d - 1 end; i = i + 1
				end
				depth = max(0, depth + d)
			end
		end
		p = nl + 1
	end
	return len
end
local function patchKey(body, ins, k, val)
	local blen, klen, p = #body, #k, 1
	while p <= blen do
		local hit = find(body, k, p, true); if not hit then break end
		local ls, nl = lineStart(body, hit, 1), find(body, "\n", hit, true) or (blen + 1)
		local eq = skipWs(body, ls, hit) == hit and skipWs(body, hit + klen, nl - 1)
		if eq and eq < nl and byte(body, eq) == 61 then return sub(body, 1, ls - 1) .. k .. " = " .. val .. sub(body, nl) end
		p = nl + 1
	end
	ins[#ins + 1] = k .. " = " .. val; return body
end
local function inTriple(s, pos)
	local p = 1
	while p <= pos do
		local d1, d2 = find(s, '"""', p, true), find(s, "'''", p, true)
		local st, dl = d1, '"""'; if d2 and (not st or d2 < st) then st, dl = d2, "'''" end
		if not st or st > pos then return false end
		local en = find(s, dl, st + 3, true); if not en or pos <= en + 2 then return true end; p = en + 3
	end
	return false
end
local function fieldPairs(f)
	local out = {}
	if f.scale ~= nil then out[#out + 1] = { "scale", M.formatScale(f.scale) } end
	if f.mode ~= nil then out[#out + 1] = { "mode", '"' .. f.mode .. '"' } end
	if f.position ~= nil then out[#out + 1] = { "position", fmt("[%d, %d]", round(f.position[1]), round(f.position[2])) } end
	return out
end
function M.patchUmbrielConfig(content, updates)
	content = content or ""; if not updates or next(updates) == nil then return content end
	local want = 0; for _ in pairs(updates) do want = want + 1 end
	local len, seen, seenN, parts, cursor, pos, hasTriple = #content, {}, 0, {}, 1, 1, nil
	while pos <= len and seenN < want do
		local p = find(content, "[output.", pos, true); if not p then break end
		local ls, nl = lineStart(content, p, 1), find(content, "\n", p, true) or (len + 1); pos = nl + 1
		local rb = skipWs(content, ls, p) == p and find(content, "]", p + 8, true)
		local after = rb and rb < nl and skipWs(content, rb + 1, nl - 1)
		if after and (after >= nl or byte(content, after) == 35 or byte(content, after) == 13) then
			local ns, ne = skipWs(content, p + 8, rb - 1), rb - 1
			while ne >= ns and (byte(content, ne) == 32 or byte(content, ne) == 9) do ne = ne - 1 end
			local c1, c2 = byte(content, ns), byte(content, ne)
			if ne > ns and ((c1 == 34 and c2 == 34) or (c1 == 39 and c2 == 39)) then ns, ne = ns + 1, ne - 1 end
			local name = sub(content, ns, ne); local f = updates[name]
			if f and not seen[name] then
				if hasTriple == nil then hasTriple = (find(content, '"""', 1, true) or find(content, "'''", 1, true)) ~= nil end
				if not (hasTriple and inTriple(content, p)) then
					seen[name], seenN = true, seenN + 1
					local bStart = nl + 1; local secEnd = findSectionEnd(content, bStart, len)
					local body, ins, kvs = bStart <= secEnd and sub(content, bStart, secEnd) or "", {}, fieldPairs(f)
					for i = 1, #kvs do body = patchKey(body, ins, kvs[i][1], kvs[i][2]) end
					if #ins > 0 then body = concat(ins, "\n") .. "\n" .. body end
					parts[#parts + 1] = sub(content, cursor, min(nl, len)) .. (nl > len and "\n" or "") .. body
					cursor, pos = secEnd + 1, secEnd + 1
				end
			end
		end
	end
	if cursor <= len then parts[#parts + 1] = sub(content, cursor, len) end
	local out = concat(parts); if #out > 0 and byte(out, #out) ~= 10 then out = out .. "\n" end
	if seenN < want then
		local missing = {}
		for name, f in pairs(updates) do if not seen[name] and #fieldPairs(f) > 0 then missing[#missing + 1] = name end end
		if #missing > 0 then
			sort(missing)
			local tail = (#out > 0 and (#out < 2 or byte(out, #out - 1) ~= 10)) and { "" } or {}
			for i = 1, #missing do
				local kvs = fieldPairs(updates[missing[i]]); tail[#tail + 1] = "[output." .. missing[i] .. "]"
				for j = 1, #kvs do tail[#tail + 1] = kvs[j][1] .. " = " .. kvs[j][2] end
			end
			out = out .. concat(tail, "\n") .. "\n"
		end
	end
	return out
end
local function sameBlock(s, a, b)
	local p = find(s, "\n", a, true)
	while p and p < b do local c = byte(s, p + 1); if c and c > 32 then return false end; p = find(s, "\n", p + 1, true) end
	return true
end
function M.parseOutputRates(stdout)
	if type(stdout) ~= "string" or stdout == "" then return {} end
	local result, len, pos = {}, #stdout, 1
	while pos <= len do
		local mHit = find(stdout, "Modes:", pos, true); if not mHit then break end
		local mNl, hs = find(stdout, "\n", mHit, true) or (len + 1), pos
		if (byte(stdout, hs) or 0) <= 32 then
			hs = mHit; while hs > pos do local nl = lineStart(stdout, hs, pos) - 1; if (byte(stdout, nl + 1) or 0) > 32 then hs = nl + 1; break end; hs = nl end
		end
		local nextM, blank = find(stdout, "Modes:", mNl + 1, true), find(stdout, "\n\n", mNl, true)
		local hasBlank = blank and (not nextM or blank < nextM)
		local blockEnd = hasBlank and blank or (nextM and (nextM - 1) or len)
		if (byte(stdout, hs) or 0) > 32 and mNl < blockEnd then
			local sp = hs; while sp < mHit and byte(stdout, sp) > 32 do sp = sp + 1 end
			local name, curHit = sub(stdout, hs, sp - 1), find(stdout, "current", mNl + 1, true)
			if curHit and curHit <= blockEnd and (hasBlank or sameBlock(stdout, mNl, curHit)) then
				local ls = find(stdout, "\n", max(mNl, curHit - 48), true)
				while ls do local n2 = find(stdout, "\n", ls + 1, true); if not n2 or n2 >= curHit then break end; ls = n2 end
				if ls then
					local res, curHzStr = sub(stdout, ls + 1, curHit):match("^%s*(%d+x%d+)%s*@%s*([%d%.]+)%s*Hz")
					local curHz = curHzStr and tonumber(curHzStr)
					if res and curHz then
						local seenHz, rates, mp, rlen = {}, {}, mNl + 1, #res
						while mp <= blockEnd do
							local hit = find(stdout, res, mp, true)
							if not hit or hit > blockEnd or (not hasBlank and not sameBlock(stdout, mp - 1, hit)) then break end
							local pb = hit > 1 and byte(stdout, hit - 1) or 10
							if pb == 32 or pb == 9 or pb == 10 then
								local a = skipWs(stdout, hit + rlen, blockEnd)
								local hEnd = (a <= blockEnd and byte(stdout, a) == 64) and find(stdout, "Hz", a + 1, true)
								local hz = (hEnd and hEnd <= blockEnd) and tonumber(sub(stdout, a + 1, hEnd - 1))
								if hz then hz = round(hz); if not seenHz[hz] then seenHz[hz] = true; rates[#rates + 1] = hz end end
								mp = (hEnd or hit) + 2
							else mp = hit + rlen end
						end
						sort(rates); result[name] = { res = res, currentHz = round(curHz), rates = rates }
					end
				end
			end
		end
		if hasBlank then pos = blank + 2; while pos <= len and byte(stdout, pos) == 10 do pos = pos + 1 end
		elseif nextM then pos = mNl + 1 else break end
	end
	return result
end
function M.parseDdcBuses(stdout)
	if type(stdout) ~= "string" or stdout == "" then return {} end
	local map, len, pos = {}, #stdout, 1
	while pos <= len do
		local hit = find(stdout, "Display ", pos, true); if not hit then break end
		local nl = find(stdout, "\n", hit, true) or (len + 1)
		local d = (hit == 1 or byte(stdout, hit - 1) == 10) and byte(stdout, skipWs(stdout, hit + 8, nl - 1))
		local i2c = d and d >= 48 and d <= 57 and find(stdout, "/dev/i2c-", nl + 1, true)
		if i2c and sameBlock(stdout, nl, i2c) then
			local d1, d2 = find(stdout, "DRM_connector:", i2c, true), find(stdout, "DRM connector:", i2c, true)
			local drm = (d1 and d2) and min(d1, d2) or d1 or d2
			if drm and sameBlock(stdout, i2c, drm) then
				local bus = sub(stdout, i2c + 9, i2c + 14):match("^(%d+)")
				local conn = sub(stdout, drm, (find(stdout, "\n", drm, true) or (len + 1)) - 1):match("card%d+%-(%S+)")
				if bus and conn then map[conn] = bus end
			end
		end
		pos = nl + 1
	end
	return map
end
return M
