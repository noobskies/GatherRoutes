--[[
	Route.lua: builds and caches a closed gathering loop per zone from GatherMate2's DB.

	Public:
	  GR:GetCurrentZone()          player's zone as GatherMate2 stores it (phasing applied)
	  GR:GetRoute(zone)            cached route or nil (queues a build when missing/stale)
	  GR:RequestBuild(zone, force) queue a full solve; the result arrives via the
	                               "GatherRoutes_RouteUpdated"(zone, route) AceEvent message
	  GR:GetClosestRouteIndex(route, x, y)  nearest stop to a 0..1 map position -> index, yards
	  GR:GetMiningSkill()          current, max (nil if unknown)
	  GR:GetActiveOres()           set {nodeID=true} allowed by the filter (nil = all), description

	Route table:
	  { zone, nodeType, key, length (yards), built (GetTime()),
	    stops = { {coord, nodeID, x, y}, ... } in travel order; loop closes stops[#stops] -> stops[1] }

	Stability: gathering a node makes GatherMate2 delete the old point and re-add it at
	the player's position. Rather than re-solving (which would reshuffle the loop), small
	changes are reconciled in place: moved nodes are patched, new nodes are inserted at
	their cheapest position, vanished nodes are dropped. Only bulk changes trigger a solve.
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes
local Tour = ns.Tour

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
	[215] = 275, -- Rich Thorium Vein
	[212] = 275, -- Ooze Covered Rich Thorium Vein
	-- Heavy Thorium Vein (Forever-only). Mining requirement not in any data we have; Forever's
	-- "Smelt Heavy Thorium" is orange at 300 (CraftersJournal Data/Mining.lua, from the client DB2),
	-- and classic ore requirements sit at or just below their smelt level, so 300 is the best guess.
	[4201] = 300,
}
GR.ORE_SKILL = ORE_SKILL

local MINING_SKILL_LINE = 186
local FRAME_BUDGET_MS = 6     -- max solver time per frame
local REBUILD_DELAY = 1.5     -- seconds; debounces bursts of GM2 changes
local MOVE_TOLERANCE = 25     -- yards; a re-added node this close to a vanished one is "the same node"
local MAX_INCREMENTAL = 5     -- more changes than this -> full solve

GR.routes = {}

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

function GR:CurrentKey()
	local allowed, desc = self:GetActiveOres()
	local key = self.db.profile.nodeType .. "|" .. desc
	if allowed then
		local ids = {}
		for id, on in pairs(allowed) do if on then ids[#ids + 1] = id end end
		table.sort(ids)
		key = key .. ":" .. table.concat(ids, ",")
	end
	return key
end

---------------------------------------------------------------------------
-- Node collection
---------------------------------------------------------------------------
-- Returns stops (unordered), X, Y (yards), or nil if the zone has no size data.
function GR:CollectNodes(zone, nodeType)
	local allowed = self:GetActiveOres()
	local w, h = GatherMate.HBD:GetZoneSize(zone)
	if not w or w == 0 or not h or h == 0 then return nil end
	local stops, X, Y = {}, {}, {}
	for coord, nodeID in GatherMate:GetNodesForZone(zone, nodeType, true) do
		if not allowed or allowed[nodeID] then
			local x, y = GatherMate:DecodeLoc(coord)
			local n = #stops + 1
			stops[n] = { coord = coord, nodeID = nodeID, x = x, y = y }
			X[n], Y[n] = x * w, y * h
		end
	end
	return stops, X, Y
end

local function routeLength(route, w, h)
	local stops, n = route.stops, #route.stops
	if n < 2 then return 0 end
	local total = 0
	for i = 1, n do
		local a, b = stops[i], stops[i == n and 1 or i + 1]
		local dx, dy = (a.x - b.x) * w, (a.y - b.y) * h
		total = total + sqrt(dx * dx + dy * dy)
	end
	return total
end

---------------------------------------------------------------------------
-- Time-sliced full solve (one at a time; a new request replaces the running one)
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
	-- start the next queued zone that still lacks a current route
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
	local nodeType = self.db.profile.nodeType
	local key = self:CurrentKey()
	local co = coroutine.create(function()
		local started = debugprofilestop()
		local stops, X, Y = self:CollectNodes(zone, nodeType)
		local route = { zone = zone, nodeType = nodeType, key = key, length = 0, stops = {} }
		if stops then
			local order, length = Tour.Solve(X, Y, checkpoint)
			for i, idx in ipairs(order) do route.stops[i] = stops[idx] end
			route.length = length
		end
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
			self:StartBuild(zone) -- same zone, stale filter: restart
			return
		end
		-- another zone is solving: queue this one (once)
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
-- Incremental reconcile after GM2 node changes
---------------------------------------------------------------------------
-- Returns true if handled in place, false if a full solve is needed.
function GR:Reconcile(zone)
	local route = self.routes[zone]
	if not route or route.key ~= self:CurrentKey() then return false end
	local w, h = GatherMate.HBD:GetZoneSize(zone)
	if not w or w == 0 or not h or h == 0 then return false end
	local fresh = self:CollectNodes(zone, route.nodeType)
	if not fresh then return false end

	local freshByCoord = {}
	for _, s in ipairs(fresh) do freshByCoord[s.coord] = s end
	local inRoute, missing = {}, {}
	for i, s in ipairs(route.stops) do
		if freshByCoord[s.coord] and freshByCoord[s.coord].nodeID == s.nodeID then
			inRoute[s.coord] = true
		else
			missing[#missing + 1] = i
		end
	end
	local added = {}
	for _, s in ipairs(fresh) do
		if not inRoute[s.coord] then added[#added + 1] = s end
	end
	if #missing == 0 and #added == 0 then return true end
	if #missing + #added > MAX_INCREMENTAL * 2 then return false end

	local function yards(a, b)
		local dx, dy = (a.x - b.x) * w, (a.y - b.y) * h
		return sqrt(dx * dx + dy * dy)
	end

	-- 1) patch moved nodes: pair each added node with the nearest vanished stop within tolerance
	local used, unplaced = {}, {}
	for _, a in ipairs(added) do
		local bestK, bestD
		for k, i in ipairs(missing) do
			if not used[k] then
				local d = yards(a, route.stops[i])
				if d <= MOVE_TOLERANCE and (not bestD or d < bestD) then bestK, bestD = k, d end
			end
		end
		if bestK then
			used[bestK] = true
			route.stops[missing[bestK]] = a
		else
			unplaced[#unplaced + 1] = a
		end
	end
	if #unplaced > MAX_INCREMENTAL then return false end

	-- 2) drop stops that vanished without a replacement (highest index first)
	local drop = {}
	for k, i in ipairs(missing) do if not used[k] then drop[#drop + 1] = i end end
	table.sort(drop, function(a, b) return a > b end)
	for _, i in ipairs(drop) do table.remove(route.stops, i) end

	-- 3) insert genuinely new nodes at their cheapest position in the loop
	for _, a in ipairs(unplaced) do
		local stops, n = route.stops, #route.stops
		if n < 2 then
			stops[n + 1] = a
		else
			local bestI, bestCost
			for i = 1, n do
				local p, q = stops[i], stops[i == n and 1 or i + 1]
				local cost = yards(p, a) + yards(a, q) - yards(p, q)
				if not bestCost or cost < bestCost then bestI, bestCost = i, cost end
			end
			table.insert(stops, bestI + 1, a)
		end
	end

	route.length = routeLength(route, w, h)
	self:SendMessage("GatherRoutes_RouteUpdated", zone, route)
	return true
end

---------------------------------------------------------------------------
-- Event handlers
---------------------------------------------------------------------------
-- Debounced: reconcile the current zone, falling back to a full solve.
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
	-- the player gathered a node: let the arrow advance (before the debounced reconcile)
	if message == "GatherMate2NodeAdded" and coord and self.OnNodeGathered then
		self:OnNodeGathered(zone, coord)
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
