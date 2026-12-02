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
	for _, line in ipairs(self.lines or {}) do line:Hide() end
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

function Overlay:GetLine(i)
	local line = self.lines[i]
	if not line then
		line = self:CreateLine(nil, "ARTWORK")
		self.lines[i] = line
	end
	return line
end

function Overlay:LineThickness()
	local scale = self:GetMap():GetCanvasScale() or 1
	if scale <= 0 then scale = 1 end
	return GR.db.profile.mapLineWidth / scale
end

function Overlay:UpdateThickness()
	local t = self:LineThickness()
	for i = 1, (self.drawn or 0) do
		local line = self.lines[i]
		line:SetThickness(line == self.legLine and t * 1.8 or t)
	end
end

-- Pin-level canvas hooks (some client versions notify pins, others only providers; handle both).
function Overlay:OnCanvasScaleChanged()
	self:UpdateThickness()
end

function Overlay:OnCanvasSizeChanged()
	self:ApplyCurrentPosition()
	self:Draw()
end

function Overlay:Draw()
	local route, used = self.route, 0
	local canvas = self:GetMap():GetCanvas()
	local W, H = canvas:GetWidth(), canvas:GetHeight()
	if route and W > 0 and H > 0 and #route.stops >= 2 then
		local p = GR.db.profile
		local base, hi = p.mapLineColor, p.highlightColor
		local thickness = self:LineThickness()
		local stops, n = route.stops, #route.stops
		local legA, legB = GR:GetCurrentLeg(route.zone)
		self.legLine = nil
		for i = 1, n do
			local j = (i == n) and 1 or i + 1
			local a, b = stops[i], stops[j]
			local isLeg = legA and ((i == legA and j == legB) or (i == legB and j == legA))
			local c = isLeg and hi or base
			used = used + 1
			local line = self:GetLine(used)
			if isLeg then self.legLine = line end
			line:SetColorTexture(c.r, c.g, c.b, c.a)
			line:SetThickness(isLeg and thickness * 1.8 or thickness)
			line:SetStartPoint("TOPLEFT", self, a.x * W, -a.y * H)
			line:SetEndPoint("TOPLEFT", self, b.x * W, -b.y * H)
			line:Show()
		end
	end
	for i = used + 1, #self.lines do self.lines[i]:Hide() end
	self.drawn = used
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
