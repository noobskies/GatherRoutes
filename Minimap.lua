--[[
	Minimap.lua: draws the current zone's route on the minimap.

	Same placement maths as GatherMate2's minimap pins (Display.lua addMiniPin):
	  offset = (playerWorld - nodeWorld), rotated by player facing when "rotate minimap"
	  is on, divided by C_Minimap.GetViewRadius() -> normalized units where the minimap
	  edge is 1; screen offset = (nx * halfWidth, -ny * halfHeight) from Minimap CENTER.

	Unlike pins, line segments must be clipped to the minimap outline. Shapes come from
	GetMinimapShape() (defined by minimap skins such as EllesmereUI); each quadrant is
	round or square. Segments are clipped to the unit square, split at the axes, and the
	pieces in round quadrants are further clipped to the unit circle.

	Work per frame only happens when position, facing, zoom, size or route changed.
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes

local sqrt, sin, cos = math.sqrt, math.sin, math.cos
local GatherMate, HBD

-- { upper-left, lower-left, upper-right, lower-right }; true = round (from GatherMate2 Constants.lua)
local SHAPES = {
	["ROUND"]                 = { true,  true,  true,  true },
	["SQUARE"]                = { false, false, false, false },
	["CORNER-TOPLEFT"]        = { true,  false, false, false },
	["CORNER-TOPRIGHT"]       = { false, false, true,  false },
	["CORNER-BOTTOMLEFT"]     = { false, true,  false, false },
	["CORNER-BOTTOMRIGHT"]    = { false, false, false, true },
	["SIDE-LEFT"]             = { true,  true,  false, false },
	["SIDE-RIGHT"]            = { false, false, true,  true },
	["SIDE-TOP"]              = { true,  false, true,  false },
	["SIDE-BOTTOM"]           = { false, true,  false, true },
	["TRICORNER-TOPLEFT"]     = { true,  true,  true,  false },
	["TRICORNER-TOPRIGHT"]    = { true,  false, true,  true },
	["TRICORNER-BOTTOMLEFT"]  = { true,  true,  false, true },
	["TRICORNER-BOTTOMRIGHT"] = { false, true,  true,  true },
}

local NODE_GAP_PX = 7  -- lines stop this many screen pixels short of a stop
local OUTLINE_PX = 1.5 -- dark casing either side of each line

local overlay
local lines, used = {}, 0
local casings, usedC = {}, 0          -- dark outlines under the lines
local marks = {}                      -- side-node markers
local route, dirty = nil, true
local wx, wy, wInstance = {}, {}, nil -- route stops in world coordinates
local pwx, pwy = {}, {}               -- side nodes in world coordinates
local nx, ny = {}, {}                 -- per-frame normalized minimap coordinates
local rotate = false
local last = {}

---------------------------------------------------------------------------
-- Clipping (all in normalized coords; segment P(t) = A + t*(B-A), t in [0,1])
---------------------------------------------------------------------------
local ct0, ct1 -- result interval of the clip helpers

-- Liang-Barsky against x,y in [-1,1]. Returns false if fully outside.
local function lbEdge(p, q)
	if p == 0 then return q >= 0 end
	local r = q / p
	if p < 0 then
		if r > ct1 then return false end
		if r > ct0 then ct0 = r end
	else
		if r < ct0 then return false end
		if r < ct1 then ct1 = r end
	end
	return true
end

local function clipSquare(x0, y0, x1, y1)
	local dx, dy = x1 - x0, y1 - y0
	ct0, ct1 = 0, 1
	return lbEdge(-dx, x0 + 1) and lbEdge(dx, 1 - x0) and lbEdge(-dy, y0 + 1) and lbEdge(dy, 1 - y0) and ct0 < ct1
end

-- Interval of t (within [lo,hi]) where the segment is inside the unit circle.
local function clipCircle(x0, y0, x1, y1, lo, hi)
	local dx, dy = x1 - x0, y1 - y0
	local a = dx * dx + dy * dy
	if a == 0 then return false end
	local b = 2 * (x0 * dx + y0 * dy)
	local c = x0 * x0 + y0 * y0 - 1
	local disc = b * b - 4 * a * c
	if disc <= 0 then return false end
	local s = sqrt(disc)
	local tA, tB = (-b - s) / (2 * a), (-b + s) / (2 * a)
	ct0 = tA > lo and tA or lo
	ct1 = tB < hi and tB or hi
	return ct0 < ct1
end

local function isRoundAt(shape, x, y)
	local i = (x < 0) and 1 or 3
	if y >= 0 then i = i + 1 end -- normalized y >= 0 is the lower half on screen
	return shape[i]
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------
local hw, hh, thickness, color, outline

local function emit(x0, y0, x1, y1, t0, t1)
	local dx, dy = x1 - x0, y1 - y0
	local ax, ay = x0 + dx * t0, y0 + dy * t0
	local bx, by = x0 + dx * t1, y0 + dy * t1
	if outline > 0 then
		usedC = usedC + 1
		local c = casings[usedC]
		if not c then
			c = overlay:CreateLine(nil, "BORDER")
			casings[usedC] = c
		end
		c:SetColorTexture(0, 0, 0, 0.6 * color.a)
		c:SetThickness(thickness + 2 * outline)
		c:SetStartPoint("CENTER", overlay, ax * hw, -ay * hh)
		c:SetEndPoint("CENTER", overlay, bx * hw, -by * hh)
		c:Show()
	end
	used = used + 1
	local line = lines[used]
	if not line then
		line = overlay:CreateLine(nil, "ARTWORK")
		lines[used] = line
	end
	line:SetColorTexture(color.r, color.g, color.b, color.a)
	line:SetThickness(thickness)
	line:SetStartPoint("CENTER", overlay, ax * hw, -ay * hh)
	line:SetEndPoint("CENTER", overlay, bx * hw, -by * hh)
	line:Show()
end

local cuts = {}
local function drawSegment(shape, x0, y0, x1, y1)
	-- cheap reject: both ends beyond the same edge
	if (x0 > 1 and x1 > 1) or (x0 < -1 and x1 < -1) or (y0 > 1 and y1 > 1) or (y0 < -1 and y1 < -1) then return end
	if not clipSquare(x0, y0, x1, y1) then return end
	local s0, s1 = ct0, ct1
	if not shape[1] and not shape[2] and not shape[3] and not shape[4] then
		emit(x0, y0, x1, y1, s0, s1)
		return
	end
	if shape[1] and shape[2] and shape[3] and shape[4] then
		if clipCircle(x0, y0, x1, y1, s0, s1) then emit(x0, y0, x1, y1, ct0, ct1) end
		return
	end
	-- mixed shape: split at the axes so each piece lies in one quadrant
	local dx, dy = x1 - x0, y1 - y0
	local n = 1
	cuts[1] = s0
	if dx ~= 0 then
		local t = -x0 / dx
		if t > s0 and t < s1 then n = n + 1; cuts[n] = t end
	end
	if dy ~= 0 then
		local t = -y0 / dy
		if t > s0 and t < s1 then n = n + 1; cuts[n] = t end
	end
	n = n + 1; cuts[n] = s1
	if n == 4 and cuts[2] > cuts[3] then cuts[2], cuts[3] = cuts[3], cuts[2] end
	for k = 1, n - 1 do
		local a, b = cuts[k], cuts[k + 1]
		local tm = (a + b) / 2
		if isRoundAt(shape, x0 + dx * tm, y0 + dy * tm) then
			if clipCircle(x0, y0, x1, y1, a, b) then emit(x0, y0, x1, y1, ct0, ct1) end
		else
			emit(x0, y0, x1, y1, a, b)
		end
	end
end

-- Trim a segment by `gap` (normalized units) at both ends so node icons stay uncovered.
-- Returns nil when the segment is shorter than both gaps.
local function trimmed(x0, y0, x1, y1, gap)
	if gap <= 0 then return x0, y0, x1, y1 end
	local dx, dy = x1 - x0, y1 - y0
	local len = sqrt(dx * dx + dy * dy)
	if len <= 2 * gap then return nil end
	local ux, uy = dx / len * gap, dy / len * gap
	return x0 + ux, y0 + uy, x1 - ux, y1 - uy
end

local function insideShape(shape, x, y)
	if x < -1 or x > 1 or y < -1 or y > 1 then return false end
	if isRoundAt(shape, x, y) then return x * x + y * y <= 1 end
	return true
end

local function hideFrom(i, ic, im)
	for k = i, #lines do lines[k]:Hide() end
	for k = ic or i, #casings do casings[k]:Hide() end
	for k = im or 1, #marks do marks[k]:Hide() end
end

local function clearAll()
	hideFrom(1, 1, 1)
	used, usedC = 0, 0
	last.px = nil
end

-- Convert the route (ring and side nodes) to world coordinates, on route change only.
local function prepareRoute(r)
	route, dirty = r, false
	wInstance = nil
	if not r then return end
	for i, s in ipairs(r.stops) do
		local x, y, inst = HBD:GetWorldCoordinatesFromZone(s.x, s.y, r.zone)
		if not x then
			wInstance = nil -- zone has no world mapping; draw nothing rather than error
			return
		end
		wx[i], wy[i] = x, y
		wInstance = wInstance or inst
	end
	for i, pk in ipairs(r.pickups or {}) do
		pwx[i], pwy[i] = HBD:GetWorldCoordinatesFromZone(pk.stop.x, pk.stop.y, r.zone)
	end
	last.px = nil -- force redraw
end

local function update()
	local p = GR.db.profile
	if not p.showMinimap then
		if used > 0 then clearAll() end
		return
	end
	local zone = GR:GetCurrentZone()
	-- read the cache directly: GR:GetRoute() does filter/skill work and may queue builds
	local r = zone and GR.routes[zone]
	if r ~= route or dirty then prepareRoute(r) end
	if not r or #r.stops < 2 or not wInstance then
		if used > 0 then clearAll() end
		return
	end

	local px, py, inst = HBD:GetPlayerWorldPosition()
	if not px or inst ~= wInstance then
		if used > 0 then clearAll() end
		return
	end
	local facing = 0
	if rotate then
		facing = GetPlayerFacing()
		if not facing then
			if used > 0 then clearAll() end
			return
		end
	end
	local radius = C_Minimap.GetViewRadius()
	local w, h, scale = Minimap:GetWidth(), Minimap:GetHeight(), Minimap:GetScale()
	local shapeName = GetMinimapShape and GetMinimapShape() or "ROUND"

	if last.px == px and last.py == py and last.facing == facing and last.radius == radius
		and last.w == w and last.h == h and last.scale == scale and last.shape == shapeName then
		return
	end
	last.px, last.py, last.facing, last.radius = px, py, facing, radius
	last.w, last.h, last.scale, last.shape = w, h, scale, shapeName
	if not radius or radius <= 0 or w == 0 then return end

	hw, hh = w / 2, h / 2
	local sc = scale > 0 and scale or 1
	thickness = p.minimapLineWidth / sc
	outline = p.lineOutline and OUTLINE_PX / sc or 0
	color = p.minimapLineColor
	local gap = p.nodeGap and (NODE_GAP_PX / sc) / hw or 0 -- normalized units
	local shape = SHAPES[shapeName] or SHAPES.ROUND
	local s, c = 0, 1
	if rotate then s, c = sin(facing), cos(facing) end
	local inv = 1 / radius

	local n = #r.stops
	for i = 1, n do
		local dx, dy = px - wx[i], py - wy[i]
		if rotate then dx, dy = dx * c - dy * s, dx * s + dy * c end
		nx[i], ny[i] = dx * inv, dy * inv
	end

	local legA, legB = GR:GetCurrentLeg(r.zone)
	local baseThickness, baseColor = thickness, color
	local hiThickness = baseThickness * 1.8
	local hiColor = p.highlightColor

	used, usedC = 0, 0
	for i = 1, n do
		local j = (i == n) and 1 or i + 1
		local isLeg = legA and ((i == legA and j == legB) or (i == legB and j == legA))
		if isLeg then
			thickness, color = hiThickness, hiColor
		else
			thickness, color = baseThickness, baseColor
		end
		local x0, y0, x1, y1 = trimmed(nx[i], ny[i], nx[j], ny[j], gap)
		if x0 then drawSegment(shape, x0, y0, x1, y1) end
	end
	thickness, color = baseThickness, baseColor

	-- side nodes: small outlined squares where they fall inside the minimap
	local usedM = 0
	local size = (p.minimapLineWidth + 3) / sc
	local edge = 1 / sc
	for i, pk in ipairs(r.pickups or {}) do
		if pwx[i] then
			local dx, dy = px - pwx[i], py - pwy[i]
			if rotate then dx, dy = dx * c - dy * s, dx * s + dy * c end
			local mx, my = dx * inv, dy * inv
			if insideShape(shape, mx, my) then
				for layer = 1, 2 do
					usedM = usedM + 1
					local t = marks[usedM]
					if not t then
						t = overlay:CreateTexture(nil, "OVERLAY", nil, layer)
						marks[usedM] = t
					end
					if layer == 1 then
						t:SetColorTexture(0, 0, 0, 0.8)
						t:SetSize(size + 2 * edge, size + 2 * edge)
					else
						t:SetColorTexture(baseColor.r, baseColor.g, baseColor.b, 1)
						t:SetSize(size, size)
					end
					t:ClearAllPoints()
					t:SetPoint("CENTER", overlay, "CENTER", mx * hw, -my * hh)
					t:Show()
				end
			end
		end
	end
	hideFrom(used + 1, usedC + 1, usedM + 1)
end

---------------------------------------------------------------------------
-- Wiring
---------------------------------------------------------------------------
function GR:RefreshMinimap()
	dirty = true
	last.px = nil
end

-- Target changed: redraw on the next frame (no need to recompute world coords).
function GR:RefreshMinimapHighlight()
	last.px = nil
end

function GR:InitMinimap()
	GatherMate, HBD = self.GatherMate, self.GatherMate.HBD
	if not (Minimap and C_Minimap and C_Minimap.GetViewRadius) then
		self:Print("Minimap overlay unavailable on this client.")
		return
	end
	overlay = CreateFrame("Frame", nil, Minimap)
	overlay:SetAllPoints(Minimap)
	overlay:SetFrameStrata(Minimap:GetFrameStrata())
	overlay:SetFrameLevel(Minimap:GetFrameLevel() + 2) -- GatherMate2 pins sit at +5, so nodes draw on top
	overlay:EnableMouse(false)

	rotate = C_CVar.GetCVar("rotateMinimap") == "1"
	overlay:RegisterEvent("CVAR_UPDATE")
	overlay:SetScript("OnEvent", function(_, event, name, value)
		if event == "CVAR_UPDATE" and (name == "rotateMinimap" or name == "ROTATE_MINIMAP") then
			rotate = C_CVar.GetCVar("rotateMinimap") == "1"
			last.px = nil
		end
	end)
	-- the overlay is a child of Minimap, so OnUpdate stops whenever the minimap is hidden
	overlay:SetScript("OnUpdate", update)

	self:AddRouteListener(function(zone)
		if zone == self:GetCurrentZone() then dirty = true end
	end)
end
