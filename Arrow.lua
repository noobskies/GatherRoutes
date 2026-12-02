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
local TIE_SLACK = 3       -- yards: a mined spot this much nearer another stop still counts for the target
local LOOKAHEAD = 3       -- standing on any of the next N stops jumps the target there
local JUMP_RADIUS = 5     -- yards: "standing on" a later stop
local JUMP_AWAY = 3       -- yards back out from the closest approach = no longer approaching
local STILL_APPROACHING = 1.5 -- seconds: distance to the target improved this recently = approaching
local VEER = 15           -- yards: drifted this far back out from the closest approach = left it
local CATCHUP = 10        -- after leaving a target unreached, look this many stops ahead for the nearest
-- yards from the recorded spot within which soft-interact (range 15) must see the node.
-- GM2 records your position when you mined, up to ~5 yd from the node: 9 + 5 < 15.
local DETECT_RANGE = 9
local ABSENT_DELAY = 1.0  -- seconds with nothing soft-targeted in range = node is not there
local SIDE_HINT = 60      -- yards: mention a side node on the current leg within this range
local UPDATE_INTERVAL = 0.05
local ARROW_ATLAS = "Navigation-Tracked-Arrow"

GR.target = nil

---------------------------------------------------------------------------
-- Node detection via soft-target interact
-- Addons cannot enumerate world objects. The soft-interact system, however, picks the
-- nearest interactable object (within SoftTargetInteractRange) and fires
-- PLAYER_SOFT_INTERACT_CHANGED(oldGUID, newGUID). A GameObject GUID carries the object
-- ID: "GameObject-0-server-instance-zoneUID-objectID-spawnUID". Angleur uses the same
-- event on Forever for fishing bobbers.
-- Seed list = classic mining vein object IDs; IDs are also learned whenever a node is
-- mined while soft-targeted (db.global.learnedObjects), which covers Forever additions.
---------------------------------------------------------------------------
local MINING_OBJECTS = {
	[1731] = true, [2055] = true, [3763] = true, [103713] = true, [181248] = true, -- Copper Vein
	[1732] = true, [2054] = true, [3764] = true, [103711] = true, [181249] = true, -- Tin Vein
	[1733] = true, [105569] = true,                                                -- Silver Vein
	[1734] = true, [150080] = true, [181109] = true,                               -- Gold Vein
	[1735] = true,                                                                 -- Iron Deposit
	[2040] = true, [150079] = true, [176645] = true,                               -- Mithril Deposit
	[2047] = true, [150081] = true, [181108] = true,                               -- Truesilver Deposit
	[165658] = true,                                                               -- Dark Iron Deposit
	[324] = true, [150082] = true, [176643] = true,                                -- Small Thorium Vein
	[175404] = true,                                                               -- Rich Thorium Vein
	[1610] = true, [1667] = true,                                                  -- Incendicite Mineral Vein
	[2653] = true,                                                                 -- Lesser Bloodstone Deposit
	[19903] = true,                                                                -- Indurium Mineral Vein
	[73940] = true, [73941] = true, [123309] = true, [123310] = true,              -- Ooze Covered Silver/Gold/Truesilver/Mithril
	[123848] = true, [177388] = true,                                              -- Ooze Covered Thorium / Rich Thorium
	[180215] = true,                                                               -- Hakkari Thorium Vein
}

-- soft-interact target settings needed for detection (Angleur uses the same values)
local DETECT_CVARS = {
	SoftTargetInteract = "3",       -- always (not only with a gamepad)
	SoftTargetInteractRange = "15", -- yards
	SoftTargetInteractArc = "2",    -- all around the player, not just in front
}

local soft = { guid = nil, unknown = false } -- current soft-interact target
local lastObj = { id = nil, time = 0 }        -- last GameObject that was soft-targeted

local function objectIDFromGUID(guid)
	if type(guid) ~= "string" then return nil end
	local kind, _, _, _, _, id = strsplit("-", guid)
	if kind ~= "GameObject" then return nil end
	return tonumber(id)
end

function GR:IsMiningObject(id)
	return id ~= nil and (MINING_OBJECTS[id] or self.db.global.learnedObjects[id]) and true or false
end

function GR:DetectionAvailable()
	return C_CVar and C_CVar.GetCVar and C_CVar.GetCVar("SoftTargetInteract") ~= nil
end

-- Set (or restore) the soft-interact CVars. Originals are kept in db.global.savedCVars.
function GR:ApplyDetectionCVars()
	if not self:DetectionAvailable() then return end
	local g = self.db.global
	if self.db.profile.detectNodes then
		local changed = false
		g.savedCVars = g.savedCVars or {}
		for name, want in pairs(DETECT_CVARS) do
			local cur = C_CVar.GetCVar(name)
			if cur ~= nil then
				if g.savedCVars[name] == nil then g.savedCVars[name] = cur end
				local keep = (name == "SoftTargetInteractRange") and (tonumber(cur) or 0) >= tonumber(want)
				if cur ~= want and not keep then
					C_CVar.SetCVar(name, want)
					changed = true
				end
			end
		end
		if changed and not g.detectNoticeShown then
			g.detectNoticeShown = true
			self:Print("Node detection enabled: soft-target interact is now on (range 15, all around). "
				.. "Turn off 'Detect nodes' in /groutes config to restore your previous settings.")
		end
	elseif g.savedCVars then
		for name, value in pairs(g.savedCVars) do C_CVar.SetCVar(name, value) end
		g.savedCVars = nil
	end
end

local function onSoftInteractChanged(_, _, _, newTarget)
	if type(issecretvalue) == "function" and newTarget ~= nil and issecretvalue(newTarget) then
		soft.guid, soft.unknown = nil, true -- hidden from addons: can't tell, don't conclude "empty"
		return
	end
	soft.guid, soft.unknown = newTarget, false
	local id = objectIDFromGUID(newTarget)
	if id then lastObj.id, lastObj.time = id, GetTime() end
end

-- Presence of a mining node right now: "present", "absent" (nothing soft-targeted) or "unknown".
local function softState()
	if not GR.detectionReady or not GR.db.profile.detectNodes or soft.unknown then return "unknown" end
	if soft.guid == nil then return "absent" end
	local id = objectIDFromGUID(soft.guid)
	if GR:IsMiningObject(id) then return "present" end
	return "unknown" -- an NPC, a chest, an herb... could be hiding the node from the soft target
end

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
	-- learning: leaving a stop where detection saw a node counts as "it was there"
	-- (mined stops were already recorded by OnNodeGathered; the per-stop debounce stops doubles)
	if t.stop and t.seen then self:RecordStopVisit(t.zone, t.stop, true) end
	t.index = wrap(index, #route.stops)
	local s = route.stops[t.index]
	t.stop, t.x, t.y, t.reached = s, s.x, s.y, false
	t.wx = nil -- world coords recomputed lazily
	t.minDist, t.absentSince, t.state, t.seen = nil, nil, nil, false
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
		if s == t.stop then
			t.index, t.x, t.y = i, s.x, s.y
			t.wx = nil -- the stop's centre may have moved slightly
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
	-- learn the object ID of what we just mined (it was soft-targeted while we worked it)
	if lastObj.id and GetTime() - lastObj.time < 6 and not self:IsMiningObject(lastObj.id) then
		self.db.global.learnedObjects[lastObj.id] = true
	end
	local route = self.routes[zone]
	if not route or not route.stops or #route.stops == 0 then return end
	local w, h = zoneYards(zone)
	if not w then return end
	local gx, gy = GatherMate:DecodeLoc(coord)
	-- the spawn point nearest to where we mined (GM2 records the player's position, a few
	-- yards from the node), among ring stops and side nodes
	local bestStop, bestMember, bestD, ringIndex
	local function consider(s, idx)
		for _, m in ipairs(s.members) do
			local dx, dy = (m.x - gx) * w, (m.y - gy) * h
			local d = sqrt(dx * dx + dy * dy)
			if d <= GATHER_MATCH and (not bestD or d < bestD) then
				bestStop, bestMember, bestD, ringIndex = s, m, d, idx
			end
		end
	end
	for i, s in ipairs(route.stops) do consider(s, i) end
	for _, pk in ipairs(route.pickups or {}) do consider(pk.stop, nil) end
	if not bestStop then return end
	self:RecordStopVisit(zone, bestStop, true, bestMember) -- learning: a node was here

	local t = self.target
	if not t or t.zone ~= zone or not ringIndex then return end -- side node: the arrow stays put
	-- the target wins near-ties so a slightly off recording still counts for it
	local targetD
	for _, m in ipairs(route.stops[t.index].members) do
		local dx, dy = (m.x - gx) * w, (m.y - gy) * h
		local d = sqrt(dx * dx + dy * dy)
		if not targetD or d < targetD then targetD = d end
	end
	local best = ringIndex
	if targetD and targetD <= GATHER_MATCH and targetD <= bestD + TIE_SLACK then best = t.index end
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
local panel, arrowTex, arrowLines, nameText, infoText, loopText, sessionText, icon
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
	panel:SetSize(236, 98)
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
	af:SetPoint("TOPLEFT", panel, "TOPLEFT", 7, -6)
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
	infoText:SetPoint("RIGHT", panel, "RIGHT", -6, 0)
	infoText:SetJustifyH("LEFT")
	infoText:SetWordWrap(false)

	loopText = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	loopText:SetPoint("TOPLEFT", infoText, "BOTTOMLEFT", 0, -3)
	loopText:SetPoint("RIGHT", panel, "RIGHT", -6, 0)
	loopText:SetJustifyH("LEFT")
	loopText:SetWordWrap(false)

	sessionText = panel:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	sessionText:SetPoint("TOPLEFT", loopText, "BOTTOMLEFT", 0, -3)
	sessionText:SetPoint("RIGHT", panel, "RIGHT", -6, 0)
	sessionText:SetJustifyH("LEFT")
	sessionText:SetWordWrap(false)

	local prevLoop = makeButton("<", "Previous loop", function() GR:CycleLoop(-1) end)
	prevLoop:SetSize(22, 18)
	prevLoop:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", 6, 6)
	local nextLoop = makeButton(">", "Next loop", function() GR:CycleLoop(1) end)
	nextLoop:SetSize(22, 18)
	nextLoop:SetPoint("LEFT", prevLoop, "RIGHT", 2, 0)

	local skip = makeButton("Skip", "Skip to the next node on the route", function() GR:SkipTarget(1) end)
	skip:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -6, 6)
	local rev = makeButton("Rev", "Reverse direction around the loop", function() GR:ReverseDirection() end)
	rev:SetPoint("RIGHT", skip, "LEFT", -2, 0)
	local sync = makeButton("Sync", "Re-target the nearest node", function() GR:SyncTarget() end)
	sync:SetPoint("RIGHT", rev, "LEFT", -2, 0)

	applyPosition()
	panel:Hide()
end

-- Distance (yards) from the player's world position to route stop i, or nil.
local function stopDistance(route, zone, i, px, py)
	local s = route.stops[i]
	local x, y = HBD:GetWorldCoordinatesFromZone(s.x, s.y, zone)
	if not x then return nil end
	local dx, dy = px - x, py - y
	return sqrt(dx * dx + dy * dy)
end

--[[
	Decide whether to move the target on. Returns true if it advanced (the caller stops,
	because SetTargetIndex already redrew the panel). Rules, in order:
	1. Detection: within DETECT_RANGE of the spot, soft-interact sees nothing for
	   ABSENT_DELAY -> the node isn't there -> next. A soft-targeted mining node -> "present"
	   (shown on the panel; it only cancels the empty-spot skip, since it may be a neighbour).
	2. Jump ahead: not at the target and no longer approaching it, but within JUMP_RADIUS of
	   one of the next LOOKAHEAD stops -> target it (you're following the route your own way).
	3. Passed: after reaching the target, moved LEAVE_EXTRA beyond arriveDistance, or at
	   least as close to the following stop (<=, so same-spot duplicates pass too).
	4. Catch up: never reached, but drifted VEER yards back out from the closest approach
	   (saw it was empty and rode on, or farmed your own way): jump to the nearest of the
	   next CATCHUP stops if it is closer than the target.
]]
function GR:EvaluateAdvance(t, route, zone, px, py, dist)
	local n = #route.stops
	local arrive = self.db.profile.arriveDistance
	local now = GetTime()
	if not t.minDist or dist < t.minDist then t.minDist, t.minTime = dist, now end
	if dist <= arrive then t.reached = true end
	-- still closing in on the target (distance improved recently, not drifted back out)?
	local approaching = (now - t.minTime) < STILL_APPROACHING and dist - t.minDist <= JUMP_AWAY

	-- 1. detection. t.seen is sticky for this target so the state doesn't flicker at the edge
	-- of DETECT_RANGE (a neighbour drifting in and out of soft-target range)
	t.state = t.seen and "present" or nil
	if dist <= DETECT_RANGE and self.db.profile.detectNodes then
		local s = softState()
		if s == "present" then
			t.state, t.seen, t.absentSince = "present", true, nil
		elseif s == "absent" then
			t.absentSince = t.absentSince or now
			if now - t.absentSince >= ABSENT_DELAY then
				self:RecordStopVisit(zone, route.stops[t.index], false) -- learning: spot was empty
				t.seen = false -- it's gone now (taken, or never there): don't record it as found
				self:SkipTarget(1)
				return true
			end
			t.state = "checking"
		else
			t.absentSince = nil
		end
	else
		t.absentSince = nil
	end
	-- "present" only means *a* mining node is soft-targeted (it may be a neighbour), so it
	-- just stops the empty-spot skip above; moving on (below) still works once you clearly do
	if n < 2 then return false end

	-- 2. jump ahead: standing on a later stop while the target was never reached and you're no
	-- longer closing in on it (the path to a node can brush past the one after it; once the
	-- target is reached, rule 3 moves on, so a zig-zag route can't skip the stop in between)
	if not t.reached and dist > arrive and not approaching then
		for k = 1, math.min(LOOKAHEAD, n - 1) do
			local i = wrap(t.index + k * t.dir, n)
			local d = stopDistance(route, zone, i, px, py)
			if d and d <= JUMP_RADIUS then
				self:SetTargetIndex(i)
				return true
			end
		end
	end

	-- 3. passed: reached it, then walked away or toward the following stop
	-- (while a node is soft-targeted and you're at the spot, only walking away counts: in a
	-- dense cluster you can be nearer the following stop while still going for this node)
	if t.reached then
		local holding = t.state == "present" and dist <= arrive
		local nd = not holding and stopDistance(route, zone, wrap(t.index + t.dir, n), px, py)
		if dist > arrive + LEAVE_EXTRA or (nd and nd <= dist) then
			self:SkipTarget(1)
			return true
		end
		return false
	end

	-- 4. catch up: never reached, and clearly left it (VEER yards beyond the closest approach):
	-- target the nearest of the next CATCHUP stops if it is closer than this one
	if dist - t.minDist > VEER then
		local bestI, bestD
		for k = 1, math.min(CATCHUP, n - 1) do
			local i = wrap(t.index + k * t.dir, n)
			local d = stopDistance(route, zone, i, px, py)
			if d and (not bestD or d < bestD) then bestI, bestD = i, d end
		end
		if bestI and bestD <= dist then
			self:SetTargetIndex(bestI)
			return true
		end
	end
	return false
end

-- Distance (yards) to the nearest side node hanging off the leg you're on, if within
-- SIDE_HINT yards. Segment j joins ring stops j and j+1; walking prev -> target, that is
-- j = target-1 going forward (dir 1) and j = target going backward (dir -1).
function GR:NearestSideNode(route, zone, t, px, py)
	local pickups = route.pickups
	if not pickups or #pickups == 0 then return nil end
	local n = #route.stops
	local seg = t.dir == 1 and wrap(t.index - 1, n) or t.index
	local best
	for _, pk in ipairs(pickups) do
		if pk.seg == seg then
			local x, y = HBD:GetWorldCoordinatesFromZone(pk.stop.x, pk.stop.y, zone)
			if x then
				local dx, dy = px - x, py - y
				local d = sqrt(dx * dx + dy * dy)
				if d <= SIDE_HINT and (not best or d < best) then best = d end
			end
		end
	end
	return best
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
	local name = GatherMate:GetNameForNode(nodeType, stop.nodeID) or "?"
	if #stop.members > 1 then name = name .. string.format(" |cffaaaaaa(+%d)|r", #stop.members - 1) end
	nameText:SetText(name)
	local tex = GatherMate.nodeTextures and GatherMate.nodeTextures[nodeType] and GatherMate.nodeTextures[nodeType][stop.nodeID]
	icon:SetTexture(tex)

	-- loop line: which loop, its estimated rate and your measured rate on it
	local cand = route.candidates and route.candidates[route.loopIndex or 1]
	local measured = cand and self:MeasuredRate(route, cand)
	local mine = measured and string.format("  ·  |cff66ddffyou %.1f|r", measured) or ""
	if route.mode == "loop" then
		loopText:SetFormattedText("Loop %d/%d  ·  ~%.1f ores/min%s", route.loopIndex or 1, #route.candidates,
			route.rate or 0, mine)
	else
		loopText:SetFormattedText("Whole zone  ·  ~%.1f ores/min%s", route.rate or 0, mine)
	end
	local ores, minutes, rate = self:SessionStats()
	local session = rate and string.format("Session %d ores  ·  %.1f/min", ores, rate)
		or string.format("Session %d ores  ·  %d min", ores, floor(minutes))
	sessionText:SetText(session)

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

	if self:EvaluateAdvance(t, route, zone, px, py, dist) then return end

	local status = ""
	if t.state == "present" then
		status = "  ·  |cff33ff33node here|r"
	elseif t.state == "checking" then
		status = "  ·  |cffaaaaaachecking...|r"
	else
		local sd = self:NearestSideNode(route, zone, t, px, py)
		if sd then status = string.format("  ·  |cffff66ccside node %d yd|r", floor(sd + 0.5)) end
	end
	infoText:SetText(string.format("%d yd  ·  stop %d / %d%s", floor(dist + 0.5), t.index, #route.stops, status))

	local facing = GetPlayerFacing()
	if not facing or isSecret(facing) then
		hideArrow()
		return
	end
	local angle = atan2(-dx, -dy) - facing
	if dist <= p.arriveDistance then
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

	if self:DetectionAvailable() then
		local events = CreateFrame("Frame")
		if pcall(events.RegisterEvent, events, "PLAYER_SOFT_INTERACT_CHANGED") then
			events:SetScript("OnEvent", onSoftInteractChanged)
			self.detectionReady = true
			self:ApplyDetectionCVars()
		end
	end

	local driver = CreateFrame("Frame")
	driver:SetScript("OnUpdate", function(_, elapsed)
		elapsedSince = elapsedSince + elapsed
		if elapsedSince < UPDATE_INTERVAL then return end
		local dt = elapsedSince
		elapsedSince = 0
		local zone = GR:GetCurrentZone()
		if zone ~= lastZone then
			lastZone = zone
			if GR.target and GR.target.zone ~= zone then GR.target = nil end
		end
		local px, py = HBD:GetPlayerWorldPosition()
		if px and not isSecret(px) then GR:TickSession(dt, zone, px, py) end
		GR:UpdateArrowPanel()
	end)
end
