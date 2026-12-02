--[[
	WorldMap.lua: draws the route for the zone shown on the world map.

	A MapCanvas data provider (same mechanism GatherMate2 uses for its node pins)
	acquires one overlay "pin" that covers the whole map canvas. Route segments are
	Line regions on that overlay, positioned in canvas units from its TOPLEFT, so they
	pan and zoom with the map. Thickness is divided by the canvas scale so lines keep
	the same on-screen width at every zoom level.

	The overlay sits at the dig-site frame level (below GatherMate2's area-POI node
	pins), so node icons stay on top of the lines and remain clickable.
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes

local sqrt = math.sqrt
local NODE_GAP_PX = 8  -- lines stop this many screen pixels short of a stop (GM2 icons are ~12 px)
local OUTLINE_PX = 1.5 -- dark casing either side of each line
local TEMPLATE = "GatherRoutesWorldMapOverlayTemplate"
local PREFERRED_LEVEL = "PIN_FRAME_LEVEL_DIG_SITES"
local FALLBACK_LEVEL = "PIN_FRAME_LEVEL_AREA_POI"

---------------------------------------------------------------------------
-- Overlay pin
---------------------------------------------------------------------------
GatherRoutesWorldMapOverlayMixin = CreateFromMixins(MapCanvasPinMixin)
local Overlay = GatherRoutesWorldMapOverlayMixin

function Overlay:OnLoad()
	self.lines = {}
end

local function pickFrameLevelType(map)
	local mgr = map.GetPinFrameLevelsManager and map:GetPinFrameLevelsManager()
	if mgr and mgr.definitions and mgr.definitions[PREFERRED_LEVEL] then
		return PREFERRED_LEVEL
	end
	return FALLBACK_LEVEL
end

function Overlay:OnAcquired(route)
	self.lines = self.lines or {}
	self:EnableMouse(false)
	if self.SetMouseClickEnabled then self:SetMouseClickEnabled(false) end
	if self.SetMouseMotionEnabled then self:SetMouseMotionEnabled(false) end
	self:UseFrameLevelType(pickFrameLevelType(self:GetMap()))
	if self.ApplyFrameLevel then self:ApplyFrameLevel() end
	self.route = route
	self:ApplyCurrentPosition()
	self:Draw()
end

function Overlay:OnReleased()
	self.route = nil
	for _, pool in ipairs({ self.lines, self.casings, self.marks, self.labels }) do
		for _, r in ipairs(pool or {}) do r:Hide() end
	end
end

-- Never scale the overlay itself (global pin scale would misalign it); it must match the canvas 1:1.
function Overlay:ApplyCurrentScale()
	self:SetScale(1)
	self:ApplyCurrentPosition()
end

function Overlay:ApplyCurrentPosition()
	local canvas = self:GetMap():GetCanvas()
	self:ClearAllPoints()
	self:SetPoint("TOPLEFT", canvas, "TOPLEFT")
	self:SetSize(canvas:GetWidth(), canvas:GetHeight())
end

-- Region pools: coloured lines over dark casings, side-node markers, loop number labels.
local function pooled(self, poolName, i, make)
	self[poolName] = self[poolName] or {}
	local r = self[poolName][i]
	if not r then
		r = make()
		self[poolName][i] = r
	end
	return r
end

function Overlay:CanvasScale()
	local scale = self:GetMap():GetCanvasScale() or 1
	return scale > 0 and scale or 1
end

-- Pin-level canvas hooks (some client versions notify pins, others only providers; handle both).
-- Line width, the gap around nodes and the outline are in screen pixels, so redraw on zoom.
function Overlay:OnCanvasScaleChanged()
	self:Draw()
end

function Overlay:UpdateThickness()
	self:Draw()
end

function Overlay:OnCanvasSizeChanged()
	self:ApplyCurrentPosition()
	self:Draw()
end

-- One segment between canvas points, trimmed by `gap` at both ends so node icons stay clear,
-- with an optional dark casing underneath for contrast on any terrain.
function Overlay:Segment(ax, ay, bx, by, color, width, gap, outline)
	local dx, dy = bx - ax, by - ay
	local len = sqrt(dx * dx + dy * dy)
	if len <= 2 * gap + 0.01 then return end
	local ux, uy = dx / len, dy / len
	ax, ay, bx, by = ax + ux * gap, ay + uy * gap, bx - ux * gap, by - uy * gap
	if outline > 0 then
		self.nCasing = self.nCasing + 1
		local c = pooled(self, "casings", self.nCasing, function() return self:CreateLine(nil, "BORDER") end)
		c:SetColorTexture(0, 0, 0, 0.6 * color.a)
		c:SetThickness(width + 2 * outline)
		c:SetStartPoint("TOPLEFT", self, ax, -ay)
		c:SetEndPoint("TOPLEFT", self, bx, -by)
		c:Show()
	end
	self.nLine = self.nLine + 1
	local l = pooled(self, "lines", self.nLine, function() return self:CreateLine(nil, "ARTWORK") end)
	l:SetColorTexture(color.r, color.g, color.b, color.a)
	l:SetThickness(width)
	l:SetStartPoint("TOPLEFT", self, ax, -ay)
	l:SetEndPoint("TOPLEFT", self, bx, -by)
	l:Show()
end

function Overlay:Marker(x, y, color, size, outline)
	self.nMark = self.nMark + 1
	local border = pooled(self, "marks", self.nMark, function() return self:CreateTexture(nil, "OVERLAY", nil, 1) end)
	border:SetColorTexture(0, 0, 0, 0.8)
	border:SetSize(size + 2 * outline, size + 2 * outline)
	border:ClearAllPoints()
	border:SetPoint("CENTER", self, "TOPLEFT", x, -y)
	border:Show()
	self.nMark = self.nMark + 1
	local fill = pooled(self, "marks", self.nMark, function() return self:CreateTexture(nil, "OVERLAY", nil, 2) end)
	fill:SetColorTexture(color.r, color.g, color.b, 1)
	fill:SetSize(size, size)
	fill:ClearAllPoints()
	fill:SetPoint("CENTER", self, "TOPLEFT", x, -y)
	fill:Show()
end

function Overlay:Label(x, y, text, color, scale)
	self.nLabel = self.nLabel + 1
	local fs = pooled(self, "labels", self.nLabel, function()
		local f = self:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
		f:SetShadowOffset(1, -1)
		return f
	end)
	fs:SetText(text)
	fs:SetTextColor(color.r, color.g, color.b, 1)
	fs:ClearAllPoints()
	-- (x, y) are canvas units. With the label scaled by 1/scale (constant on-screen size),
	-- its anchor offsets are in its own units, i.e. canvas units * scale; 10 = ~10 px above.
	if fs.SetScale then
		fs:SetScale(1 / scale)
		fs:SetPoint("BOTTOM", self, "TOPLEFT", x * scale, -y * scale + 10)
	else
		fs:SetPoint("BOTTOM", self, "TOPLEFT", x, -y + 10 / scale)
	end
	fs:Show()
end

function Overlay:Draw()
	local route = self.route
	self.nLine, self.nCasing, self.nMark, self.nLabel = 0, 0, 0, 0
	local canvas = self:GetMap():GetCanvas()
	local W, H = canvas:GetWidth(), canvas:GetHeight()
	if route and W > 0 and H > 0 and #route.stops >= 2 then
		local p = GR.db.profile
		local scale = self:CanvasScale()
		local width = p.mapLineWidth / scale
		local gap = (p.nodeGap and NODE_GAP_PX or 0) / scale
		local outline = (p.lineOutline and OUTLINE_PX or 0) / scale
		local base, hi = p.mapLineColor, p.highlightColor

		-- other candidate loops: faint, numbered, so you can see what you'd switch to
		if route.candidates and #route.candidates > 1 then
			local faint = { r = base.r, g = base.g, b = base.b, a = base.a * 0.4 }
			for ci, c in ipairs(route.candidates) do
				if ci ~= route.loopIndex and #c.stops >= 2 then
					local n = #c.stops
					for i = 1, n do
						local a, b = c.stops[i], c.stops[i == n and 1 or i + 1]
						self:Segment(a.x * W, a.y * H, b.x * W, b.y * H, faint, width * 0.6, gap, 0)
					end
				end
				-- number label above each loop's northernmost stop
				local top
				for _, s in ipairs(c.stops) do if not top or s.y < top.y then top = s end end
				if top then
					self:Label(top.x * W, top.y * H, tostring(ci), ci == route.loopIndex and hi or base, scale)
				end
			end
		end

		-- the selected loop, current leg highlighted
		local stops, n = route.stops, #route.stops
		local legA, legB = GR:GetCurrentLeg(route.zone)
		for i = 1, n do
			local j = (i == n) and 1 or i + 1
			local a, b = stops[i], stops[j]
			local isLeg = legA and ((i == legA and j == legB) or (i == legB and j == legA))
			self:Segment(a.x * W, a.y * H, b.x * W, b.y * H, isLeg and hi or base,
				isLeg and width * 1.8 or width, gap, outline)
		end

		-- side nodes: small squares, ridden past and only visited when a node is up
		local mark = (p.mapLineWidth + 3) / scale
		for _, pk in ipairs(route.pickups or {}) do
			self:Marker(pk.stop.x * W, pk.stop.y * H, base, mark, outline > 0 and outline or 1 / scale)
		end
	end
	for _, pool in ipairs({ { self.lines, self.nLine }, { self.casings, self.nCasing },
		{ self.marks, self.nMark }, { self.labels, self.nLabel } }) do
		local list, used = pool[1], pool[2]
		for i = used + 1, #(list or {}) do list[i]:Hide() end
	end
end

---------------------------------------------------------------------------
-- Data provider
---------------------------------------------------------------------------
local Provider = CreateFromMixins(MapCanvasDataProviderMixin)
GR.WorldMapProvider = Provider

-- Map ID as GatherMate2 stores it (phasing applied), or nil.
function Provider:GetZone()
	local map = self:GetMap()
	local uiMapID = map and map:GetMapID()
	if not uiMapID then return nil end
	local phasing = GR.GatherMate.phasing
	return phasing and phasing[uiMapID] or uiMapID
end

function Provider:RemoveAllData()
	self:GetMap():RemoveAllPinsByTemplate(TEMPLATE)
	self.overlay = nil
end

function Provider:RefreshAllData(fromOnShow)
	self:RemoveAllData()
	if not GR.db.profile.showWorldMap then return end
	local zone = self:GetZone()
	if not zone then return end
	local route = GR:GetRoute(zone) -- nil while building; GatherRoutes_RouteUpdated triggers a refresh
	if route and #route.stops >= 2 then
		self.overlay = self:GetMap():AcquirePin(TEMPLATE, route)
	end
end

function Provider:OnCanvasScaleChanged()
	if self.overlay then self.overlay:UpdateThickness() end
end

function Provider:OnCanvasSizeChanged()
	if self.overlay then
		self.overlay:ApplyCurrentPosition()
		self.overlay:Draw()
	end
end

---------------------------------------------------------------------------
-- Wiring
---------------------------------------------------------------------------
function GR:RefreshWorldMap()
	if WorldMapFrame and WorldMapFrame:IsShown() and Provider:GetMap() then
		Provider:RefreshAllData()
	end
end

-- Target changed: recolor lines in place (cheap; no pin re-acquire).
function GR:RedrawWorldMapOverlay()
	if Provider.overlay and Provider.overlay.route then Provider.overlay:Draw() end
end

local function onRouteUpdated(zone)
	if WorldMapFrame and WorldMapFrame:IsShown() and Provider:GetMap() and zone == Provider:GetZone() then
		Provider:RefreshAllData()
	end
end

function GR:InitWorldMap()
	if not (WorldMapFrame and WorldMapFrame.AddDataProvider and MapCanvasDataProviderMixin) then
		self:Print("World map overlay unavailable on this client.")
		return
	end
	WorldMapFrame:AddDataProvider(Provider)
	self:AddRouteListener(onRouteUpdated)
end
