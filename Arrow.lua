--[[
	Arrow.lua: next-node target along the route, plus the movable arrow panel.

	Target state GR.target = { zone, index, dir (+1/-1), coord, x, y, reached }.
	- Entering a zone / new route: target = nearest stop; dir chosen so the stop after it is
	  the neighbour farther from the player (the nearer one is "behind" you).
	- Advances when the target (or any route stop) is mined (GatherMate2NodeAdded within
	  GATHER_MATCH yards -> continue from that stop), or after the player has come within
	  arriveDistance and then either moves LEAVE_EXTRA further away or gets closer to the
	  following stop than to this one (a missing/taken node can't be detected otherwise).
	- Skip / Reverse / Sync are manual controls (buttons, slash commands, keybinds).
	- After a route update the target is re-found by coord, else by nearest to its old position.

	Direction maths (same world offsets as Minimap.lua / GatherMate2):
	  north-up screen vector to the node = (px - nx, ny - py); its angle counter-clockwise
	  from up is atan2(-(px - nx), ny - py); GetPlayerFacing() is counter-clockwise from
	  north, so the arrow rotation is that angle minus facing. Verified in tools/test_arrow.py.
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes

local sqrt, sin, cos, atan2, floor = math.sqrt, math.sin, math.cos, math.atan2, math.floor
local GatherMate, HBD

local GATHER_MATCH = 15   -- yards: a mined node this close to a stop counts as that stop
local LEAVE_EXTRA = 10    -- yards beyond arriveDistance before "passed" triggers
local SAME_SPOT = 5       -- yards: stops this close to a mined node are the same spawn point
local UPDATE_INTERVAL = 0.05
local ARROW_ATLAS = "Navigation-Tracked-Arrow"

GR.target = nil

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function wrap(i, n) return ((i - 1) % n) + 1 end

local function isSecret(v)
	return type(issecretvalue) == "function" and issecretvalue(v)
end

local function zoneYards(zone)
	local w, h = HBD:GetZoneSize(zone)
	if not w or w == 0 or not h or h == 0 then return nil end
	return w, h
end

local function currentRoute()
	local t = GR.target
	local route = t and GR.routes[t.zone]
	if route and #route.stops > 0 then return route end
	return nil
end

-- Indices (a -> b) of the leg the player is currently walking: previous stop -> target.
function GR:GetCurrentLeg(zone)
	local t, route = self.target, currentRoute()
	if not t or not route or t.zone ~= zone or #route.stops < 2 then return nil end
	return wrap(t.index - t.dir, #route.stops), t.index
end

---------------------------------------------------------------------------
-- Target management
---------------------------------------------------------------------------
local function notifyTargetChanged()
	if GR.RefreshMinimapHighlight then GR:RefreshMinimapHighlight() end
	if GR.RedrawWorldMapOverlay then GR:RedrawWorldMapOverlay() end
	if GR.UpdateArrowPanel then GR:UpdateArrowPanel(true) end
end

function GR:SetTargetIndex(index)
	local t, route = self.target, currentRoute()
	if not t or not route then return end
	t.index = wrap(index, #route.stops)
	local s = route.stops[t.index]
	t.coord, t.x, t.y, t.reached = s.coord, s.x, s.y, false
	t.wx = nil -- world coords recomputed lazily
	notifyTargetChanged()
end

-- Pick the nearest stop to the player and a sensible direction.
function GR:SyncTarget()
	local zone = self:GetCurrentZone()
	local route = zone and self.routes[zone]
	if not route or #route.stops == 0 then
		self.target = nil
		notifyTargetChanged()
		return
	end
	local px, py = HBD:GetPlayerZonePosition()
	local n = #route.stops
	local index, dir = 1, 1
	if px then
		index = self:GetClosestRouteIndex(route, px, py) or 1
		if n >= 3 then
			local w, h = zoneYards(zone)
			if w then
				local function d(s)
					local dx, dy = (s.x - px) * w, (s.y - py) * h
					return dx * dx + dy * dy
				end
				local nextS, prevS = route.stops[wrap(index + 1, n)], route.stops[wrap(index - 1, n)]
				dir = (d(nextS) >= d(prevS)) and 1 or -1
			end
		end
	end
	self.target = { zone = zone, index = index, dir = dir }
	self:SetTargetIndex(index)
end

function GR:SkipTarget(steps)
	local t = self.target
	if not t then return self:SyncTarget() end
	self:SetTargetIndex(t.index + (steps or 1) * t.dir)
end

function GR:ReverseDirection()
	local t = self.target
	if not t then return self:SyncTarget() end
	t.dir = -t.dir
	-- after reversing, head for the stop we were coming from
	self:SetTargetIndex(t.index + t.dir)
end

-- Route rebuilt or reconciled: keep the same target stop if it still exists.
local function onRouteUpdated(zone, route)
	local t = GR.target
	if zone ~= GR:GetCurrentZone() then return end
	if not t or t.zone ~= zone or not route or #route.stops == 0 then
		GR:SyncTarget()
		return
	end
	for i, s in ipairs(route.stops) do
		if s.coord == t.coord then
			t.index = i
			notifyTargetChanged()
			return
		end
	end
	-- target vanished or moved: nearest stop to where it was
	local i = GR:GetClosestRouteIndex(route, t.x, t.y)
	if i then GR:SetTargetIndex(i) else GR:SyncTarget() end
end

-- Called from Route.lua's GatherMate2NodeAdded handler (player gathered something).
function GR:OnNodeGathered(zone, coord)
	local t, route = self.target, currentRoute()
	if not t or not route or t.zone ~= zone then return end
	local w, h = zoneYards(zone)
	if not w then return end
	local gx, gy = GatherMate:DecodeLoc(coord)
	-- prefer the target itself, otherwise the nearest stop within range
	local best, bestD
	for i, s in ipairs(route.stops) do
		local dx, dy = (s.x - gx) * w, (s.y - gy) * h
		local d = sqrt(dx * dx + dy * dy)
		if d <= GATHER_MATCH and (i == t.index or not bestD or d < bestD) then
			best, bestD = i, d
			if i == t.index then break end
		end
	end
	if not best then return end
	-- stops recorded at the same spot (shared spawn point of two ore types) were this one node
	local n, k = #route.stops, best + t.dir
	for _ = 1, n - 1 do
		local s = route.stops[wrap(k, n)]
		local dx, dy = (s.x - gx) * w, (s.y - gy) * h
		if dx * dx + dy * dy > SAME_SPOT * SAME_SPOT then break end
		k = k + t.dir
	end
	self:SetTargetIndex(k)
end

---------------------------------------------------------------------------
-- Panel
---------------------------------------------------------------------------
local panel, arrowTex, arrowLines, nameText, infoText, icon
local elapsedSince = 0
local lastZone

local function savePosition()
	local point, _, relPoint, x, y = panel:GetPoint(1)
	GR.db.profile.arrowPos = { point = point, relPoint = relPoint, x = x, y = y }
end

local function applyPosition()
	local pos = GR.db.profile.arrowPos
	panel:ClearAllPoints()
	panel:SetPoint(pos.point, UIParent, pos.relPoint, pos.x, pos.y)
end

local function makeButton(label, tooltip, onClick)
	local b = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
	b:SetSize(46, 18)
	b:SetText(label)
	local fs = b:GetFontString()
	if fs then fs:SetFontObject("GameFontHighlightSmall") end
	b:SetScript("OnClick", onClick)
	b:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText(tooltip, 1, 1, 1, 1, true)
		GameTooltip:Show()
	end)
	b:SetScript("OnLeave", function() GameTooltip:Hide() end)
	return b
end

-- Fallback arrow drawn from lines when the atlas is missing; local shape points "up".
local ARROW_SHAPE = {
	{ 0, -15, 0, 15 },  -- shaft
	{ 0, 16, -9, 5 },   -- left head
	{ 0, 16, 9, 5 },    -- right head
}

local function setArrowRotation(angle, r, g, b)
	if arrowTex then
		arrowTex:SetRotation(angle)
		arrowTex:SetVertexColor(r, g, b)
		arrowTex:Show()
	else
		local s, c = sin(angle), cos(angle)
		for i, seg in ipairs(ARROW_SHAPE) do
			local x0, y0, x1, y1 = seg[1], seg[2], seg[3], seg[4]
			local line = arrowLines[i]
			line:SetStartPoint("CENTER", panel.arrowFrame, x0 * c - y0 * s, x0 * s + y0 * c)
			line:SetEndPoint("CENTER", panel.arrowFrame, x1 * c - y1 * s, x1 * s + y1 * c)
			line:SetColorTexture(r, g, b, 1)
			line:Show()
		end
	end
end

local function hideArrow()
	if arrowTex then arrowTex:Hide() end
	if arrowLines then for _, l in ipairs(arrowLines) do l:Hide() end end
end

local function createPanel()
	panel = CreateFrame("Frame", "GatherRoutesArrowFrame", UIParent, "BackdropTemplate")
	panel:SetSize(210, 62)
	panel:SetFrameStrata("MEDIUM")
	panel:SetClampedToScreen(true)
	if panel.SetBackdrop then
		panel:SetBackdrop({
			bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
			edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
			tile = true, tileSize = 16, edgeSize = 12,
			insets = { left = 3, right = 3, top = 3, bottom = 3 },
		})
		panel:SetBackdropColor(0, 0, 0, 0.65)
		panel:SetBackdropBorderColor(0.6, 0.6, 0.6, 0.9)
	end
	panel:SetMovable(true)
	panel:EnableMouse(true)
	panel:RegisterForDrag("LeftButton")
	panel:SetScript("OnDragStart", function(self)
		if not GR.db.profile.arrowLocked then self:StartMoving() end
	end)
	panel:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		savePosition()
	end)

	local af = CreateFrame("Frame", nil, panel)
	af:SetSize(48, 48)
	af:SetPoint("LEFT", panel, "LEFT", 7, 0)
	panel.arrowFrame = af
	local hasAtlas = C_Texture and C_Texture.GetAtlasInfo and C_Texture.GetAtlasInfo(ARROW_ATLAS)
	if hasAtlas then
		arrowTex = af:CreateTexture(nil, "ARTWORK")
		arrowTex:SetAtlas(ARROW_ATLAS)
		arrowTex:SetSize(40, 40)
		arrowTex:SetPoint("CENTER")
	else
		arrowLines = {}
		for i = 1, #ARROW_SHAPE do
			local l = af:CreateLine(nil, "ARTWORK")
			l:SetThickness(4)
			arrowLines[i] = l
		end
	end

	icon = panel:CreateTexture(nil, "ARTWORK")
	icon:SetSize(16, 16)
	icon:SetPoint("TOPLEFT", af, "TOPRIGHT", 4, -2)

	nameText = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	nameText:SetPoint("LEFT", icon, "RIGHT", 4, 0)
	nameText:SetPoint("RIGHT", panel, "RIGHT", -6, 0)
	nameText:SetJustifyH("LEFT")
	nameText:SetWordWrap(false)

	infoText = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	infoText:SetPoint("TOPLEFT", icon, "BOTTOMLEFT", 0, -3)
	infoText:SetJustifyH("LEFT")

	local skip = makeButton("Skip", "Skip to the next node on the route", function() GR:SkipTarget(1) end)
	skip:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -6, 6)
	local rev = makeButton("Rev", "Reverse direction around the loop", function() GR:ReverseDirection() end)
	rev:SetPoint("RIGHT", skip, "LEFT", -2, 0)
	local sync = makeButton("Sync", "Re-target the nearest node", function() GR:SyncTarget() end)
	sync:SetPoint("RIGHT", rev, "LEFT", -2, 0)

	applyPosition()
	panel:Hide()
end

-- Recompute the arrow (throttled from OnUpdate; force = immediate).
function GR:UpdateArrowPanel(force)
	if not panel then return end
	local p = self.db.profile
	local zone = self:GetCurrentZone()
	local route = zone and self.routes[zone]
	if not p.showArrow or not route or #route.stops == 0 then
		panel:Hide()
		return
	end
	panel:SetScale(p.arrowScale)
	panel:Show()

	local t = self.target
	if not t or t.zone ~= zone or not route.stops[t.index] then
		self:SyncTarget()
		t = self.target
		if not t then panel:Hide() return end
	end
	local stop = route.stops[t.index]

	local nodeType = route.nodeType
	nameText:SetText(GatherMate:GetNameForNode(nodeType, stop.nodeID) or "?")
	local tex = GatherMate.nodeTextures and GatherMate.nodeTextures[nodeType] and GatherMate.nodeTextures[nodeType][stop.nodeID]
	icon:SetTexture(tex)

	if not t.wx then
		t.wx, t.wy, t.winst = HBD:GetWorldCoordinatesFromZone(stop.x, stop.y, zone)
	end
	local px, py, inst = HBD:GetPlayerWorldPosition()
	if not (px and t.wx) or inst ~= t.winst or isSecret(px) then
		infoText:SetText(string.format("stop %d / %d", t.index, #route.stops))
		hideArrow()
		return
	end

	local dx, dy = px - t.wx, py - t.wy
	local dist = sqrt(dx * dx + dy * dy)

	-- arrival / passing. Once reached, move on when we walk away from it, or as soon as the
	-- following stop is closer than this one (dense clusters: you pass the next node before
	-- getting LEAVE_EXTRA away from the current one).
	local arrive = p.arriveDistance
	if dist <= arrive then
		t.reached = true
	end
	if t.reached then
		local passed = dist > arrive + LEAVE_EXTRA
		if not passed and #route.stops > 1 then
			local nxt = route.stops[wrap(t.index + t.dir, #route.stops)]
			local nwx, nwy = HBD:GetWorldCoordinatesFromZone(nxt.x, nxt.y, zone)
			if nwx then
				local ndx, ndy = px - nwx, py - nwy
				-- <= so a following stop at the same spot (shared spawn of two ore types) also passes
				passed = (ndx * ndx + ndy * ndy) <= dx * dx + dy * dy
			end
		end
		if passed then
			self:SkipTarget(1) -- moved on without gathering (missing or taken node)
			return
		end
	end

	infoText:SetText(string.format("%d yd  ·  stop %d / %d", floor(dist + 0.5), t.index, #route.stops))

	local facing = GetPlayerFacing()
	if not facing or isSecret(facing) then
		hideArrow()
		return
	end
	local angle = atan2(-dx, -dy) - facing
	if dist <= arrive then
		setArrowRotation(angle, 0.2, 1, 0.2) -- green: you're there
	else
		setArrowRotation(angle, 1, 0.82, 0)
	end
end

---------------------------------------------------------------------------
-- Setup
---------------------------------------------------------------------------
function GR:ApplyArrowSettings()
	if not panel then return end
	applyPosition()
	self:UpdateArrowPanel(true)
end

function GR:ResetArrowPosition()
	self.db.profile.arrowPos = nil -- AceDB restores the default
	self:ApplyArrowSettings()
end

function GR:InitArrow()
	GatherMate, HBD = self.GatherMate, self.GatherMate.HBD
	createPanel()
	self:AddRouteListener(onRouteUpdated)

	local driver = CreateFrame("Frame")
	driver:SetScript("OnUpdate", function(_, elapsed)
		elapsedSince = elapsedSince + elapsed
		if elapsedSince < UPDATE_INTERVAL then return end
		elapsedSince = 0
		local zone = GR:GetCurrentZone()
		if zone ~= lastZone then
			lastZone = zone
			if GR.target and GR.target.zone ~= zone then GR.target = nil end
		end
		GR:UpdateArrowPanel()
	end)
end
