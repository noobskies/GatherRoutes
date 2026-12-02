--[[
	Route.lua: builds and caches routes per zone from GatherMate2's DB.

	Pipeline (time-sliced coroutine): spawn points (with learned live probability) ->
	stops (points within MERGE yards merged, Loops.MergeStops) -> either
	  "loop" mode: Loops.Plan -> up to 3 farm loops of the chosen length, best first, or
	  "zone" mode: Loops.WholeZone -> one loop through every stop.

	Public:
	  GR:GetCurrentZone()          player's zone as GatherMate2 stores it (phasing applied)
	  GR:GetRoute(zone)            cached route or nil (queues a build when missing/stale)
	  GR:RequestBuild(zone, force) queue a solve; result via "GatherRoutes_RouteUpdated"(zone, route)
	  GR:SelectLoop(zone, i)       choose candidate i (remembered per zone)
	  GR:CycleLoop(delta)          next/previous candidate in the current zone
	  GR:Replan()                  rebuild every route with the latest learned data
	  GR:GetClosestRouteIndex(route, x, y)  nearest ring stop to a 0..1 map position -> index, yards
	  GR:GetMiningSkill(), GR:GetActiveOres()

	Route table:
	  { zone, nodeType, key, mode ("loop"/"zone"), built, solveMs,
	    allStops = {every stop}, candidates = {Loops candidates}, loopIndex,
	    -- the selected candidate, flattened for display modules:
	    stops = {ring stops in travel order (loop closes)}, pickups = { {stop, detour, seg} },
	    length (ring yards), rate (expected ores/min), seconds (expected lap) }
	  stop = { x, y (0..1), X, Y (yards), members = {spawn points}, v, id, nodeID }

	Stability: gathering makes GatherMate2 delete the old point and re-add it at your
	position. Small changes are reconciled per spawn point inside stops (moved points patched,
	new ones joined to the nearest stop, vanished ones dropped) without re-planning.
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes
local Loops = ns.Loops

local GatherMate -- resolved in InitRoutes
local sqrt = math.sqrt

-- Classic-era minimum Mining skill per GatherMate2 node ID.
-- NOTE: classic values; not yet confirmed against the WoW Forever client.
local ORE_SKILL = {
	[201] = 1,   -- Copper Vein
	[202] = 65,  -- Tin Vein
	[219] = 65,  -- Incendicite Mineral Vein
	[204] = 75,  -- Silver Vein
	[209] = 75,  -- Ooze Covered Silver Vein
	[218] = 75,  -- Lesser Bloodstone Deposit
	[203] = 125, -- Iron Deposit
	[220] = 150, -- Indurium Mineral Vein
	[205] = 155, -- Gold Vein
	[210] = 155, -- Ooze Covered Gold Vein
	[206] = 175, -- Mithril Deposit
	[207] = 175, -- Ooze Covered Mithril Deposit
	[208] = 230, -- Truesilver Deposit
	[211] = 230, -- Ooze Covered Truesilver Deposit
	[217] = 230, -- Dark Iron Deposit
	[214] = 245, -- Small Thorium Vein
	[213] = 245, -- Ooze Covered Thorium Vein
	[215] = 275, -- Rich Thorium Vein (method.gg: Mount Hyjal needs at least 275)
	[212] = 275, -- Ooze Covered Rich Thorium Vein
	-- Heavy Thorium Vein (Forever-only, Mount Hyjal): method.gg says it needs "full 300";
	-- Forever's "Smelt Heavy Thorium" is also orange at 300 (CraftersJournal Data/Mining.lua).
	[4201] = 300,
}
GR.ORE_SKILL = ORE_SKILL

-- loop length presets in minutes of riding at the travel speed
GR.LOOP_LENGTHS = {
	short = { 3, 5 },
	medium = { 6, 10 },
	long = { 10, 16 },
}

local MINING_SKILL_LINE = 186
local FRAME_BUDGET_MS = 6     -- max solver time per frame
local REBUILD_DELAY = 1.5     -- seconds; debounces bursts of GM2 changes
local MOVE_TOLERANCE = 25     -- yards; a re-added point this close to a vanished one is "the same node"
local MAX_INCREMENTAL = 5     -- more changes than this -> full solve
local MERGE = 25              -- yards; spawn points this close share one stop
local CANDIDATES = 3
local MAX_OVERLAP = 0.3       -- loops may share at most this share of their stops

GR.routes = {}
GR.planEpoch = 0

---------------------------------------------------------------------------
-- Zone, skill and filter
---------------------------------------------------------------------------
function GR:GetCurrentZone()
	local zone = GatherMate.HBD:GetPlayerZone()
	if zone and GatherMate.phasing and GatherMate.phasing[zone] then
		zone = GatherMate.phasing[zone]
	end
	return zone
end

function GR:GetMiningSkill()
	if not (GetProfessions and GetProfessionInfo) then return nil end
	local p1, p2 = GetProfessions()
	for _, idx in pairs({ p1 or false, p2 or false }) do
		if idx then
			local _, _, skillLevel, maxSkill, _, _, skillLine = GetProfessionInfo(idx)
			if skillLine == MINING_SKILL_LINE then
				return skillLevel, maxSkill
			end
		end
	end
	return nil
end

-- Set of node IDs the active filter allows (nil = everything), plus a short description.
function GR:GetActiveOres()
	local p = self.db.profile
	local mode = p.oreFilter
	if mode == "custom" then
		return p.customOres, "custom"
	elseif mode == "skill" then
		local skill = self:GetMiningSkill()
		if skill then
			local set = {}
			for id, req in pairs(ORE_SKILL) do
				if req <= skill then set[id] = true end
			end
			return set, "skill " .. skill
		end
		return nil, "all (no Mining skill found)"
	end
	return nil, "all"
end

-- Everything a cached route depends on; a change triggers a rebuild.
function GR:CurrentKey()
	local p = self.db.profile
	local allowed, desc = self:GetActiveOres()
	local key = string.format("%s|%s|%s|%s|%.1f|%.1f|%d|%d", p.nodeType, desc, p.routeMode, p.loopLength,
		p.travelSpeed, p.gatherTime, p.corridor, self.planEpoch)
	if allowed then
		local ids = {}
		for id, on in pairs(allowed) do if on then ids[#ids + 1] = id end end
		table.sort(ids)
		key = key .. ":" .. table.concat(ids, ",")
	end
	return key
end

function GR:PlanOptions()
	local p = self.db.profile
	local len = self.LOOP_LENGTHS[p.loopLength] or self.LOOP_LENGTHS.medium
	return {
		lmin = len[1] * 60 * p.travelSpeed,
		lmax = len[2] * 60 * p.travelSpeed,
		speed = p.travelSpeed,
		gather = p.gatherTime,
		corridor = p.corridor,
		count = CANDIDATES,
		overlap = MAX_OVERLAP,
	}
end

---------------------------------------------------------------------------
-- Spawn points
---------------------------------------------------------------------------
-- Returns spawn points { X, Y (yards), x, y, coord, nodeID, p } or nil without zone size data.
function GR:CollectPoints(zone, nodeType)
	local allowed = self:GetActiveOres()
	local w, h = GatherMate.HBD:GetZoneSize(zone)
	if not w or w == 0 or not h or h == 0 then return nil end
	local points = {}
	for coord, nodeID in GatherMate:GetNodesForZone(zone, nodeType, true) do
		if not allowed or allowed[nodeID] then
			local x, y = GatherMate:DecodeLoc(coord)
			points[#points + 1] = {
				coord = coord, nodeID = nodeID, x = x, y = y, X = x * w, Y = y * h,
				p = self:LiveProbability(zone, x, y),
			}
		end
	end
	return points
end

---------------------------------------------------------------------------
-- Candidate selection
---------------------------------------------------------------------------
function GR:ApplyCandidate(route, index)
	local cands = route.candidates or {}
	if #cands == 0 then
		route.loopIndex, route.stops, route.pickups = 1, {}, {}
		route.length, route.rate, route.seconds = 0, 0, 0
		return
	end
	if not index or index < 1 or index > #cands then index = 1 end
	local c = cands[index]
	route.loopIndex = index
	route.stops, route.pickups = c.stops, c.pickups
	route.length, route.rate, route.seconds = c.length, c.rate, c.seconds
end

function GR:SelectLoop(zone, index)
	local route = zone and self.routes[zone]
	if not route or not route.candidates or #route.candidates == 0 then return false end
	index = ((index - 1) % #route.candidates) + 1
	self:ApplyCandidate(route, index)
	if route.mode == "loop" then self.db.profile.loopChoice[zone] = index end
	self:SendMessage("GatherRoutes_RouteUpdated", zone, route)
	return true
end

function GR:CycleLoop(delta)
	local zone = self:GetCurrentZone()
	local route = zone and self.routes[zone]
	if not route then return false end
	return self:SelectLoop(zone, (route.loopIndex or 1) + (delta or 1))
end

function GR:Replan()
	self.planEpoch = self.planEpoch + 1
	self:RequestBuild(nil, true)
end

---------------------------------------------------------------------------
-- Time-sliced build (one at a time; other zones queue)
---------------------------------------------------------------------------
local runner = CreateFrame("Frame")
local job -- { co, zone, key }
local queue = {} -- zones waiting for a solve, oldest first
local sliceStart = 0

local function checkpoint()
	if debugprofilestop() - sliceStart > FRAME_BUDGET_MS then
		coroutine.yield()
	end
end

local function finishJob()
	job = nil
	runner:SetScript("OnUpdate", nil)
	while #queue > 0 do
		local zone = table.remove(queue, 1)
		local route = GR.routes[zone]
		if not route or route.key ~= GR:CurrentKey() then
			GR:StartBuild(zone)
			return
		end
	end
end

local function runJob()
	sliceStart = debugprofilestop()
	local ok, err = coroutine.resume(job.co)
	if not ok then
		GR:Print("Route build failed: " .. tostring(err))
		finishJob()
	elseif coroutine.status(job.co) == "dead" then
		finishJob()
	end
end

function GR:StartBuild(zone)
	local p = self.db.profile
	local nodeType = p.nodeType
	local key = self:CurrentKey()
	local mode = p.routeMode
	local co = coroutine.create(function()
		local started = debugprofilestop()
		local route = { zone = zone, nodeType = nodeType, key = key, mode = mode, allStops = {}, candidates = {} }
		local points = self:CollectPoints(zone, nodeType)
		if points and #points > 0 then
			local opts = self:PlanOptions()
			route.opts = opts
			route.allStops = Loops.MergeStops(points, MERGE)
			if mode == "loop" then
				route.candidates = Loops.Plan(route.allStops, opts, checkpoint)
			end
			if #route.candidates == 0 then
				-- whole-zone mode, or too few stops for a loop of this length
				route.mode = "zone"
				route.candidates = { Loops.WholeZone(route.allStops, opts, checkpoint) }
			end
		end
		self:ApplyCandidate(route, route.mode == "loop" and p.loopChoice[zone] or 1)
		route.built = GetTime()
		route.solveMs = debugprofilestop() - started
		self.routes[zone] = route
		self:SendMessage("GatherRoutes_RouteUpdated", zone, route)
	end)
	job = { co = co, zone = zone, key = key }
	runner:SetScript("OnUpdate", runJob)
	runJob()
end

function GR:IsBuilding(zone)
	return job ~= nil and (zone == nil or job.zone == zone)
end

function GR:RequestBuild(zone, force)
	zone = zone or self:GetCurrentZone()
	if not zone then return end
	if force then self.routes[zone] = nil end
	if job then
		if job.zone == zone then
			if job.key == self:CurrentKey() then return end -- already solving this
			self:StartBuild(zone) -- same zone, stale settings: restart
			return
		end
		for _, z in ipairs(queue) do if z == zone then return end end
		queue[#queue + 1] = zone
		return
	end
	self:StartBuild(zone)
end

function GR:GetRoute(zone)
	local route = self.routes[zone]
	if route and route.key == self:CurrentKey() then
		return route
	end
	self:RequestBuild(zone)
	return nil
end

---------------------------------------------------------------------------
-- Incremental reconcile after GM2 node changes (per spawn point, inside stops)
---------------------------------------------------------------------------
local function removeValue(list, value)
	for i = #list, 1, -1 do
		if list[i] == value then table.remove(list, i) end
	end
end

-- Returns true if handled in place, false if a full solve is needed.
function GR:Reconcile(zone)
	local route = self.routes[zone]
	if not route or route.key ~= self:CurrentKey() or not route.opts then return false end
	local fresh = self:CollectPoints(zone, route.nodeType)
	if not fresh then return false end

	local freshByCoord = {}
	for _, pt in ipairs(fresh) do freshByCoord[pt.coord] = pt end
	local known, missing = {}, {}
	for _, s in ipairs(route.allStops) do
		for _, m in ipairs(s.members) do
			local f = freshByCoord[m.coord]
			if f and f.nodeID == m.nodeID then
				known[m.coord] = true
			else
				missing[#missing + 1] = { stop = s, member = m }
			end
		end
	end
	local added = {}
	for _, pt in ipairs(fresh) do
		if not known[pt.coord] then added[#added + 1] = pt end
	end
	if #missing == 0 and #added == 0 then return true end
	if #missing + #added > MAX_INCREMENTAL * 2 then return false end

	local function yd(a, b)
		local dx, dy = a.X - b.X, a.Y - b.Y
		return sqrt(dx * dx + dy * dy)
	end
	local touched, newStops = {}, {}

	-- 1) moved points: patch the member in place (keeps every reference valid)
	local used, unplaced = {}, {}
	for _, pt in ipairs(added) do
		local bestK, bestD
		for k, ms in ipairs(missing) do
			if not used[k] then
				local d = yd(pt, ms.member)
				if d <= MOVE_TOLERANCE and (not bestD or d < bestD) then bestK, bestD = k, d end
			end
		end
		if bestK then
			used[bestK] = true
			local ms = missing[bestK]
			for _, f in ipairs({ "X", "Y", "x", "y", "coord", "nodeID", "p" }) do ms.member[f] = pt[f] end
			touched[ms.stop] = true
		else
			unplaced[#unplaced + 1] = pt
		end
	end
	if #unplaced > MAX_INCREMENTAL then return false end

	-- 2) vanished points
	for k, ms in ipairs(missing) do
		if not used[k] then
			removeValue(ms.stop.members, ms.member)
			touched[ms.stop] = true
		end
	end

	-- 3) new points: join the nearest stop within MERGE, else become a new stop
	for _, pt in ipairs(unplaced) do
		local best, bestD
		for _, s in ipairs(route.allStops) do
			local d = yd(pt, s)
			if not bestD or d < bestD then best, bestD = s, d end
		end
		if best and bestD <= MERGE then
			table.insert(best.members, pt)
			touched[best] = true
		else
			local s = Loops.FinishStop({ members = { pt } })
			table.insert(route.allStops, s)
			newStops[#newStops + 1] = s
		end
	end

	-- 4) finish touched stops, drop empty ones everywhere
	local dead = {}
	for s in pairs(touched) do
		if #s.members > 0 then Loops.FinishStop(s) else dead[#dead + 1] = s end
	end
	for _, s in ipairs(dead) do removeValue(route.allStops, s) end

	-- 5) fix every candidate: drop dead stops, refresh side nodes / place new stops, re-score
	for _, c in ipairs(route.candidates) do
		for _, s in ipairs(dead) do removeValue(c.stops, s) end
		if #c.stops < 2 then return false end
		if route.mode == "loop" then
			Loops.AssignPickups(c, route.allStops, route.opts)
		else
			for _, s in ipairs(newStops) do
				local n, bestI, bestCost = #c.stops, nil, nil
				for i = 1, n do
					local a, b = c.stops[i], c.stops[i == n and 1 or i + 1]
					local cost = yd(a, s) + yd(s, b) - yd(a, b)
					if not bestCost or cost < bestCost then bestI, bestCost = i, cost end
				end
				table.insert(c.stops, bestI + 1, s)
			end
		end
		Loops.Evaluate(c, route.opts)
	end
	self:ApplyCandidate(route, route.loopIndex)
	self:SendMessage("GatherRoutes_RouteUpdated", zone, route)
	return true
end

---------------------------------------------------------------------------
-- Event handlers
---------------------------------------------------------------------------
function GR:ScheduleRefresh()
	if self.refreshTimer then self.refreshTimer:Cancel() end
	self.refreshTimer = C_Timer.NewTimer(REBUILD_DELAY, function()
		self.refreshTimer = nil
		local zone = self:GetCurrentZone()
		if zone and not self:Reconcile(zone) then
			self:RequestBuild(zone, true)
		end
	end)
end

function GR:OnNodeChanged(message, zone, nodeType, coord)
	if nodeType ~= self.db.profile.nodeType then return end
	-- the player gathered a node: count it and let the arrow advance (before the reconcile)
	if message == "GatherMate2NodeAdded" and coord then
		self:CountOre(zone)
		if self.OnNodeGathered then self:OnNodeGathered(zone, coord) end
	end
	if zone == self:GetCurrentZone() then
		self:ScheduleRefresh()
	else
		self.routes[zone] = nil -- rebuilt on next visit
	end
end

function GR:InvalidateAll()
	wipe(self.routes)
	local zone = self:GetCurrentZone()
	if zone then
		if self.refreshTimer then self.refreshTimer:Cancel(); self.refreshTimer = nil end
		C_Timer.After(REBUILD_DELAY, function() self:RequestBuild(self:GetCurrentZone(), true) end)
	end
end

function GR:PlayerZoneChanged()
	local zone = self:GetCurrentZone()
	if zone then self:GetRoute(zone) end
end

function GR:SKILL_LINES_CHANGED()
	if self.db.profile.oreFilter ~= "skill" then return end
	local zone = self:GetCurrentZone()
	local route = zone and self.routes[zone]
	if route and route.key ~= self:CurrentKey() then
		self:RequestBuild(zone, true)
	end
end

---------------------------------------------------------------------------
-- Helpers for display modules
---------------------------------------------------------------------------
function GR:GetClosestRouteIndex(route, x, y)
	if not route or #route.stops == 0 then return nil end
	local w, h = GatherMate.HBD:GetZoneSize(route.zone)
	w, h = w or 1, h or 1
	local best, bestD
	for i, s in ipairs(route.stops) do
		local dx, dy = (s.x - x) * w, (s.y - y) * h
		local d = dx * dx + dy * dy
		if not bestD or d < bestD then best, bestD = i, d end
	end
	return best, bestD and sqrt(bestD)
end

---------------------------------------------------------------------------
-- Setup (called from GatherRoutes:OnEnable)
---------------------------------------------------------------------------
function GR:InitRoutes()
	GatherMate = self.GatherMate
	self:RegisterMessage("GatherMate2NodeAdded", "OnNodeChanged")
	self:RegisterMessage("GatherMate2NodeDeleted", "OnNodeChanged")
	self:RegisterMessage("GatherMate2Cleanup", "InvalidateAll")
	-- GatherMate2_Data sends "GatherMateData2Import"; GM2's Display listens for "GatherMate2DataImport". Handle both.
	self:RegisterMessage("GatherMateData2Import", "InvalidateAll")
	self:RegisterMessage("GatherMate2DataImport", "InvalidateAll")
	self:RegisterEvent("SKILL_LINES_CHANGED")
	GatherMate.HBD.RegisterCallback(self, "PlayerZoneChanged")
	self:PlayerZoneChanged()
end
