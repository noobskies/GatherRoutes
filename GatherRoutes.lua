--[[
	GatherRoutes: builds efficient gathering routes from GatherMate2's node database.
	Ace libraries are not embedded; they come from GatherMate2's copies via LibStub
	(GatherMate2 is a hard dependency, so it always loads first).
]]
local ADDON_NAME = ...
local GatherRoutes = LibStub("AceAddon-3.0"):NewAddon(ADDON_NAME, "AceConsole-3.0", "AceEvent-3.0")
_G.GatherRoutes = GatherRoutes

local GatherMate -- set in OnInitialize

-- travel speed presets (yards per second)
GatherRoutes.SPEEDS = { foot = 7, mount60 = 11.2, mount100 = 14 }

-- Colours avoid every ore icon (copper/gold/yellow/grey): teal route, magenta current leg.
local defaults = {
	profile = {
		nodeType = "Mining",
		oreFilter = "skill", -- "skill" | "all" | "custom"
		customOres = {},     -- [nodeID] = true
		routeMode = "loop",  -- "loop" (best farm loops) | "zone" (every spawn point)
		loopLength = "medium", -- "short" | "medium" | "long" (GR.LOOP_LENGTHS)
		loopChoice = {},     -- [zone] = selected candidate index
		travelSpeed = 11.2,  -- yd/s used for planning (60% ground mount)
		gatherTime = 5,      -- seconds per node mined (dismount, cast, loot)
		corridor = 35,       -- yards: side nodes this close to the ring are detours, not stops
		showWorldMap = true,
		mapLineWidth = 3,    -- on-screen pixels
		mapLineColor = { r = 0.2, g = 0.85, b = 1, a = 0.9 },
		showMinimap = true,
		minimapLineWidth = 2,
		minimapLineColor = { r = 0.2, g = 0.85, b = 1, a = 0.9 },
		highlightColor = { r = 1, g = 0.3, b = 0.85, a = 1 }, -- current leg, both maps
		lineOutline = true,  -- dark casing under route lines
		nodeGap = true,      -- lines stop short of nodes so icons stay visible
		showArrow = true,
		arrowLocked = false,
		arrowScale = 1,
		arriveDistance = 10, -- yards
		arrowPos = { point = "TOP", relPoint = "TOP", x = 0, y = -140 },
		detectNodes = true,  -- soft-interact presence detection (sets SoftTarget* CVars)
	},
	global = {
		learnedObjects = {}, -- [gameObjectID] = true: mining nodes seen while gathering
		-- savedCVars = { name = original } while detection has changed them
		learn = { cells = {}, totals = { v = 0, f = 0 }, loops = {} }, -- Stats.lua
	},
}

function GatherRoutes:OnInitialize()
	GatherMate = LibStub("AceAddon-3.0"):GetAddon("GatherMate2")
	self.GatherMate = GatherMate
	self.db = LibStub("AceDB-3.0"):New("GatherRoutesDB", defaults, true)
	self:RegisterChatCommand("groutes", "SlashCommand")
	self:RegisterChatCommand("gatherroutes", "SlashCommand")
end

function GatherRoutes:OnEnable()
	-- AceEvent keeps one handler per message per object, so modules subscribe via AddRouteListener.
	self:RegisterMessage("GatherRoutes_RouteUpdated", "OnRouteUpdated")
	self:InitRoutes()   -- must run first: display modules call into Route.lua
	self:InitWorldMap()
	self:InitMinimap()
	self:InitArrow()
	self:InitConfig()
end

GatherRoutes.routeListeners = {}

-- fn(zone, route) is called whenever a zone's route is (re)built or reconciled.
function GatherRoutes:AddRouteListener(fn)
	table.insert(self.routeListeners, fn)
end

---------------------------------------------------------------------------
-- Reporting
---------------------------------------------------------------------------
local function fmtMinutes(seconds)
	if seconds < 60 then return string.format("%ds", math.floor(seconds)) end
	return string.format("%.1fm", seconds / 60)
end

function GatherRoutes:CountNodes(zone, nodeType)
	local count = 0
	for _ in GatherMate:GetNodesForZone(zone, nodeType, true) do count = count + 1 end
	return count
end

function GatherRoutes:ZoneLabel(zone)
	return string.format("%s (map %d)", GatherMate:MapLocalize(zone) or "?", zone)
end

function GatherRoutes:PrintInfo(zone)
	local nodeType = self.db.profile.nodeType
	local _, desc = self:GetActiveOres()
	self:Print(string.format("%s: %d %s nodes in GatherMate2. Filter: %s.",
		self:ZoneLabel(zone), self:CountNodes(zone, nodeType), nodeType, desc))
	local route = self:GetRoute(zone)
	if route then
		local n = #route.stops
		if n == 0 then
			self:Print("No nodes match the filter here. Try /groutes ores or /groutes filter all.")
		else
			for i, c in ipairs(route.candidates) do
				local label = route.mode == "loop" and string.format("Loop %d", i) or "Whole zone"
				local measured, mins = self:MeasuredRate(route, c)
				self:Print(string.format("%s%s: %d stops + %d side nodes, %d yd, ~%s per lap, ~%.1f ores/min%s",
					i == route.loopIndex and "> " or "  ", label, #c.stops, #c.pickups, math.floor(c.length),
					fmtMinutes(c.seconds), c.rate,
					measured and string.format(" (you: %.1f over %d min)", measured, math.floor(mins)) or ""))
			end
			self:Print(string.format("Planned in %d ms. /groutes loop next to switch, /groutes length short|medium|long.",
				math.floor(route.solveMs or 0)))
		end
	else
		self.reportZone = zone
		self:Print("Building route...")
	end
end

function GatherRoutes:OnRouteUpdated(_, zone, route)
	for _, fn in ipairs(self.routeListeners) do fn(zone, route) end
	if self.reportZone and self.reportZone == zone then
		self.reportZone = nil
		self:PrintInfo(zone)
	end
end

-- Ores present in the zone, with counts, skill requirement and whether the filter includes them.
function GatherRoutes:PrintOres(zone)
	local nodeType = self.db.profile.nodeType
	local counts, ids = {}, {}
	for _, nodeID in GatherMate:GetNodesForZone(zone, nodeType, true) do
		if not counts[nodeID] then ids[#ids + 1] = nodeID end
		counts[nodeID] = (counts[nodeID] or 0) + 1
	end
	if #ids == 0 then
		self:Print(self:ZoneLabel(zone) .. ": no " .. nodeType .. " nodes in GatherMate2.")
		return
	end
	table.sort(ids, function(a, b) return (self.ORE_SKILL[a] or 0) < (self.ORE_SKILL[b] or 0) end)
	local allowed, desc = self:GetActiveOres()
	self:Print(self:ZoneLabel(zone) .. " ores (filter: " .. desc .. "):")
	for _, id in ipairs(ids) do
		local on = (not allowed or allowed[id]) and "|cff00ff00on|r " or "|cff808080off|r"
		local req = self.ORE_SKILL[id]
		self:Print(string.format("  %s %s [%d]: %d nodes%s", on,
			GatherMate:GetNameForNode(nodeType, id) or "?", id, counts[id],
			req and (", skill " .. req) or ""))
	end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local HELP = {
	"/groutes: route info for this zone (every loop, estimated and measured ores/min)",
	"/groutes loop [next|prev|1-3]: switch farm loop",
	"/groutes mode loop|zone: best farm loops, or one route through every spawn point",
	"/groutes length short|medium|long: farm loop length (3-5, 6-10, 10-16 min)",
	"/groutes speed foot|60|100: travel speed used for planning",
	"/groutes stats: what GatherRoutes has learned, and this session's ores/min",
	"/groutes replan: re-plan with the latest learned data",
	"/groutes build: force a full rebuild",
	"/groutes ores: ores here and whether the filter includes them",
	"/groutes filter skill|all|custom: choose which ores to route",
	"/groutes ore <name or id>: toggle an ore in the custom filter (switches to custom)",
	"/groutes map: toggle the route on the world map",
	"/groutes width <1-10>: world map line width",
	"/groutes minimap: toggle the route on the minimap",
	"/groutes mmwidth <1-10>: minimap line width",
	"/groutes arrow: show/hide the arrow panel",
	"/groutes skip | back | reverse | sync: arrow controls (also keybindable under AddOns)",
	"/groutes detect: toggle node detection (soft-target interact)",
	"/groutes config: open the settings page",
}

function GatherRoutes:SlashCommand(input)
	local cmd, rest = (input or ""):match("^%s*(%S*)%s*(.-)%s*$")
	cmd = (cmd and cmd ~= "") and cmd:lower() or "info"
	local zone = self:GetCurrentZone()
	self:ScheduleConfigNotify()
	if cmd == "config" or cmd == "options" then
		self:OpenConfig()
		return
	elseif cmd == "loop" then
		local arg = rest and rest:lower() or ""
		local n = tonumber(arg)
		local ok
		if n then
			ok = self:SelectLoop(zone, n)
		else
			ok = self:CycleLoop(arg == "prev" and -1 or 1)
		end
		if not ok then self:Print("No farm loops here yet (still planning, or whole-zone mode).") end
		return
	elseif cmd == "mode" then
		local m = rest and rest:lower()
		if m == "loop" or m == "zone" then
			self.db.profile.routeMode = m
			self:Print(m == "loop" and "Route type: best farm loops." or "Route type: whole zone (every spawn point).")
			self:RequestBuild(zone, true)
		else
			self:Print("Usage: /groutes mode loop|zone (current: " .. self.db.profile.routeMode .. ")")
		end
		return
	elseif cmd == "length" then
		local l = rest and rest:lower()
		if self.LOOP_LENGTHS[l] then
			self.db.profile.loopLength = l
			self:Print("Farm loop length: " .. l .. ".")
			self:RequestBuild(zone, true)
		else
			self:Print("Usage: /groutes length short|medium|long (current: " .. self.db.profile.loopLength .. ")")
		end
		return
	elseif cmd == "speed" then
		local key = ({ foot = "foot", ["60"] = "mount60", ["100"] = "mount100" })[rest or ""]
		if key then
			self.db.profile.travelSpeed = self.SPEEDS[key]
			self:Print(string.format("Planning speed: %.1f yd/s.", self.SPEEDS[key]))
			self:RequestBuild(zone, true)
		else
			self:Print(string.format("Usage: /groutes speed foot|60|100 (current: %.1f yd/s)", self.db.profile.travelSpeed))
		end
		return
	elseif cmd == "stats" then
		local spots, visits, finds, p0 = self:LearningSummary()
		local ores, minutes, rate = self:SessionStats()
		self:Print(string.format("Learned from %d observations at %d spawn spots: %d%% had a node (planning uses %d%% where a spot is unknown).",
			visits, spots, visits > 0 and math.floor(finds / visits * 100 + 0.5) or 0, math.floor(p0 * 100 + 0.5)))
		self:Print(string.format("This session: %d ores in %d active minutes%s.", ores, math.floor(minutes),
			rate and string.format(" (%.1f ores/min)", rate) or ""))
		return
	elseif cmd == "replan" then
		self:Replan()
		self:Print("Re-planning with the latest learned data...")
		self.reportZone = zone
		return
	elseif cmd == "arrow" then
		local p = self.db.profile
		p.showArrow = not p.showArrow
		self:Print("Arrow " .. (p.showArrow and "shown." or "hidden."))
		self:ApplyArrowSettings()
		return
	elseif cmd == "skip" then
		self:SkipTarget(1)
		return
	elseif cmd == "back" then
		self:SkipTarget(-1)
		return
	elseif cmd == "detect" then
		local p = self.db.profile
		p.detectNodes = not p.detectNodes
		self:ApplyDetectionCVars()
		if not self.detectionReady then
			self:Print("Node detection is not available on this client.")
		else
			self:Print("Node detection " .. (p.detectNodes and "on." or "off (soft-target settings restored)."))
		end
		return
	elseif cmd == "reverse" then
		self:ReverseDirection()
		return
	elseif cmd == "sync" then
		self:SyncTarget()
		return
	elseif cmd == "map" then
		local p = self.db.profile
		p.showWorldMap = not p.showWorldMap
		self:Print("World map route " .. (p.showWorldMap and "shown." or "hidden."))
		self:RefreshWorldMap()
		return
	elseif cmd == "width" then
		local w = tonumber(rest)
		if w and w >= 1 and w <= 10 then
			self.db.profile.mapLineWidth = w
			self:Print("World map line width: " .. w)
			self:RefreshWorldMap()
		else
			self:Print("Usage: /groutes width <1-10> (current: " .. self.db.profile.mapLineWidth .. ")")
		end
		return
	elseif cmd == "minimap" then
		local p = self.db.profile
		p.showMinimap = not p.showMinimap
		self:Print("Minimap route " .. (p.showMinimap and "shown." or "hidden."))
		self:RefreshMinimap()
		return
	elseif cmd == "mmwidth" then
		local w = tonumber(rest)
		if w and w >= 1 and w <= 10 then
			self.db.profile.minimapLineWidth = w
			self:Print("Minimap line width: " .. w)
			self:RefreshMinimap()
		else
			self:Print("Usage: /groutes mmwidth <1-10> (current: " .. self.db.profile.minimapLineWidth .. ")")
		end
		return
	end
	if not zone and cmd ~= "help" and cmd ~= "filter" then
		self:Print("Could not determine your current zone.")
		return
	end

	if cmd == "info" then
		self:PrintInfo(zone)
	elseif cmd == "build" then
		self.reportZone = zone
		self:RequestBuild(zone, true)
		self:Print("Rebuilding route...")
	elseif cmd == "ores" then
		self:PrintOres(zone)
	elseif cmd == "filter" then
		local mode = rest and rest:lower()
		if mode == "skill" or mode == "all" or mode == "custom" then
			self.db.profile.oreFilter = mode
			self:Print("Ore filter: " .. mode)
			if zone then self:PrintInfo(zone) end
		else
			self:Print("Usage: /groutes filter skill|all|custom (current: " .. self.db.profile.oreFilter .. ")")
		end
	elseif cmd == "ore" then
		if not rest or rest == "" then
			self:Print("Usage: /groutes ore <name or id>")
			return
		end
		local nodeType = self.db.profile.nodeType
		local id = tonumber(rest)
		if not id then
			local needle = rest:lower()
			for nodeID in pairs(self.ORE_SKILL) do
				local name = GatherMate:GetNameForNode(nodeType, nodeID)
				if name and name:lower():find(needle, 1, true) then
					-- prefer the shortest match ("iron" -> Iron Deposit, not Dark Iron Deposit)
					if not id or #name < #(GatherMate:GetNameForNode(nodeType, id) or "") then id = nodeID end
				end
			end
		end
		local name = id and GatherMate:GetNameForNode(nodeType, id)
		if not name then
			self:Print("Unknown ore: " .. rest)
			return
		end
		local custom = self.db.profile.customOres
		custom[id] = (not custom[id]) or nil
		self.db.profile.oreFilter = "custom"
		self:Print(string.format("%s %s in custom filter.", name, custom[id] and "added to" or "removed from"))
		self:PrintInfo(zone)
	else
		for _, line in ipairs(HELP) do self:Print(line) end
	end
end

-- Slash commands change settings the open settings page shows; refresh it after this frame.
function GatherRoutes:ScheduleConfigNotify()
	C_Timer.After(0, function() self:NotifyConfig() end)
end

-- Addon compartment launcher (must be a global, named in the TOC).
function GatherRoutes_OnCompartmentClick()
	GatherRoutes:OpenConfig()
end
