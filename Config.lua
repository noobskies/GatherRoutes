--[[
	Config.lua: settings page ("Routes", nested under "GatherMate 2" in the game's
	AddOns settings), built with GatherMate2's embedded AceConfig-3.0 / AceConfigDialog-3.0.
	Also defines the keybinding labels used by Bindings.xml.
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes

BINDING_HEADER_GATHERROUTES = "GatherRoutes"
BINDING_NAME_GATHERROUTES_SKIP = "Skip to next node"
BINDING_NAME_GATHERROUTES_BACK = "Back to previous node"
BINDING_NAME_GATHERROUTES_REVERSE = "Reverse route direction"
BINDING_NAME_GATHERROUTES_SYNC = "Target nearest node"
BINDING_NAME_GATHERROUTES_NEXTLOOP = "Next farm loop"

local APP = "GatherRoutes"
local PARENT = "GatherMate 2" -- must match GatherMate2\Config.lua's AddToBlizOptions name

local function P() return GR.db.profile end

local function colorGetter(key)
	return function()
		local c = P()[key]
		return c.r, c.g, c.b, c.a
	end
end

local function colorSetter(key, after)
	return function(_, r, g, b, a)
		P()[key] = { r = r, g = g, b = b, a = a }
		after()
	end
end

local function refreshMaps()
	GR:RefreshWorldMap()
	GR:RefreshMinimap()
end

local function routeSummary()
	local zone = GR:GetCurrentZone()
	if not zone then return "No zone." end
	local _, desc = GR:GetActiveOres()
	local route = GR.routes[zone]
	local label = GR:ZoneLabel(zone)
	if not route then
		return string.format("%s: building route... (filter: %s)", label, desc)
	end
	local skill = GR:GetMiningSkill()
	local what = route.mode == "loop"
		and string.format("farm loop %d of %d", route.loopIndex or 1, #route.candidates) or "whole zone"
	return string.format("%s: %s, %d stops + %d side nodes, %d yd, ~%.1f ores/min. Filter: %s.%s", label, what,
		#route.stops, #(route.pickups or {}), math.floor(route.length), route.rate or 0, desc,
		skill and ("  Mining skill: " .. skill) or "")
end

local function currentRoute()
	local zone = GR:GetCurrentZone()
	return zone and GR.routes[zone], zone
end

-- "Loop 1: 51 stops, 3.7k yd, ~2.3/min (you 1.9)" for each candidate in the current zone
local function loopValues()
	local route = currentRoute()
	local values = {}
	if route and route.mode == "loop" then
		for i, c in ipairs(route.candidates) do
			local measured = GR:MeasuredRate(route, c)
			values[i] = string.format("Loop %d: %d stops, %.1fk yd, ~%.1f ores/min%s", i, #c.stops, c.length / 1000,
				c.rate, measured and string.format(" (you %.1f)", measured) or "")
		end
	end
	return values
end

local function learningSummary()
	local spots, visits, finds, p0 = GR:LearningSummary()
	local ores, minutes, rate = GR:SessionStats()
	local lines = {
		string.format("Learned from %d observations at %d spawn spots; %d%% had a node. Unknown spots are planned at %d%%.",
			visits, spots, visits > 0 and math.floor(finds / visits * 100 + 0.5) or 0, math.floor(p0 * 100 + 0.5)),
		string.format("This session: %d ores in %d active minutes%s.", ores, math.floor(minutes),
			rate and string.format(", %.1f ores/min", rate) or ""),
		"Every node you mine and every spot detection finds empty is recorded. Re-plan to use what's been learned.",
	}
	return table.concat(lines, "\n")
end

local function oreValues()
	local values = {}
	local nodeType = P().nodeType
	for id, req in pairs(GR.ORE_SKILL) do
		local name = GR.GatherMate:GetNameForNode(nodeType, id)
		if name then values[id] = string.format("%s (%d)", name, req) end
	end
	return values
end

local options = {
	type = "group",
	name = "GatherRoutes",
	args = {
		summary = {
			type = "description", order = 1, fontSize = "medium",
			name = function() return routeSummary() end,
		},
		plan = {
			type = "group", inline = true, order = 5, name = "Farm loops",
			args = {
				mode = {
					type = "select", order = 1, name = "Route type",
					values = { loop = "Best farm loops", zone = "Whole zone (every spawn point)" },
					sorting = { "loop", "zone" },
					get = function() return P().routeMode end,
					set = function(_, v) P().routeMode = v; GR:RequestBuild(nil, true) end,
				},
				length = {
					type = "select", order = 2, name = "Loop length",
					values = { short = "Short (3-5 min)", medium = "Medium (6-10 min)", long = "Long (10-16 min)" },
					sorting = { "short", "medium", "long" },
					disabled = function() return P().routeMode ~= "loop" end,
					get = function() return P().loopLength end,
					set = function(_, v) P().loopLength = v; GR:RequestBuild(nil, true) end,
				},
				loop = {
					type = "select", order = 3, width = "full", name = "Loop in this zone",
					desc = "The best loops for the chosen length, best first. Numbers on the world map match. "
						.. "Pick by what the data can't see: crowding, elites, terrain.",
					values = loopValues,
					hidden = function() local r = currentRoute(); return not r or r.mode ~= "loop" end,
					get = function() local r = currentRoute(); return r and r.loopIndex end,
					set = function(_, v) local _, zone = currentRoute(); GR:SelectLoop(zone, v) end,
				},
				speed = {
					type = "select", order = 4, name = "Planning speed",
					values = { [7] = "On foot", [11.2] = "60% mount", [14] = "100% mount" },
					sorting = { 7, 11.2, 14 },
					get = function() return P().travelSpeed end,
					set = function(_, v) P().travelSpeed = v; GR:RequestBuild(nil, true) end,
				},
				gather = {
					type = "range", order = 5, name = "Seconds per node", min = 2, max = 12, step = 0.5,
					desc = "Dismount, cast and loot time per node. Higher values favour routes with fewer, denser stops.",
					get = function() return P().gatherTime end,
					set = function(_, v) P().gatherTime = v; GR:RequestBuild(nil, true) end,
				},
				corridor = {
					type = "range", order = 6, name = "Side-node distance (yd)", min = 0, max = 60, step = 5,
					desc = "Spawn points this close to the loop are ridden past and only visited when a node is up. 0 = every stop is on the loop.",
					get = function() return P().corridor end,
					set = function(_, v) P().corridor = v; GR:RequestBuild(nil, true) end,
				},
			},
		},
		learning = {
			type = "group", inline = true, order = 8, name = "Learning",
			args = {
				summary = {
					type = "description", order = 1, fontSize = "medium",
					name = function() return learningSummary() end,
				},
				replan = {
					type = "execute", order = 2, name = "Re-plan now",
					desc = "Re-plan every route using what's been learned about each spawn spot.",
					func = function() GR:Replan() end,
				},
				resetSession = {
					type = "execute", order = 3, name = "Reset session",
					func = function() GR:ResetSession(); GR:NotifyConfig() end,
				},
				resetLearning = {
					type = "execute", order = 4, name = "Forget learned data",
					confirm = true, confirmText = "Forget everything GatherRoutes has learned about spawn spots and loop rates?",
					func = function() GR:ResetLearning(); GR:Replan() end,
				},
			},
		},
		route = {
			type = "group", inline = true, order = 10, name = "Ores",
			args = {
				filter = {
					type = "select", order = 1, width = "double", name = "Ores to route",
					values = {
						skill = "Ores my Mining skill can gather",
						all = "All ores",
						custom = "Only the ores ticked below",
					},
					sorting = { "skill", "all", "custom" },
					get = function() return P().oreFilter end,
					set = function(_, v) P().oreFilter = v; GR:RequestBuild(nil, true) end,
				},
				rebuild = {
					type = "execute", order = 2, name = "Rebuild route",
					desc = "Re-solve the route for your current zone from scratch.",
					func = function() GR:RequestBuild(nil, true) end,
				},
				ores = {
					type = "multiselect", order = 3, width = "full", name = "Custom ore selection",
					desc = "Used when 'Only the ores ticked below' is selected. Numbers are the classic Mining skill required.",
					values = oreValues,
					disabled = function() return P().oreFilter ~= "custom" end,
					get = function(_, id) return P().customOres[id] end,
					set = function(_, id, v)
						P().customOres[id] = v or nil
						GR:RequestBuild(nil, true)
					end,
				},
			},
		},
		arrow = {
			type = "group", inline = true, order = 20, name = "Arrow",
			args = {
				show = {
					type = "toggle", order = 1, name = "Show arrow",
					get = function() return P().showArrow end,
					set = function(_, v) P().showArrow = v; GR:ApplyArrowSettings() end,
				},
				lock = {
					type = "toggle", order = 2, name = "Lock position",
					get = function() return P().arrowLocked end,
					set = function(_, v) P().arrowLocked = v end,
				},
				scale = {
					type = "range", order = 3, name = "Scale", min = 0.5, max = 2, step = 0.05,
					get = function() return P().arrowScale end,
					set = function(_, v) P().arrowScale = v; GR:ApplyArrowSettings() end,
				},
				arrive = {
					type = "range", order = 4, name = "Arrival distance (yd)",
					desc = "Within this distance a node counts as reached; walking away afterwards moves on to the next one.",
					min = 5, max = 30, step = 1,
					get = function() return P().arriveDistance end,
					set = function(_, v) P().arriveDistance = v end,
				},
				detect = {
					type = "toggle", order = 4.5, width = "full", name = "Detect nodes (move on when a node isn't there)",
					desc = "Uses the game's soft-target interact to see whether a mining node is at the spot once you're "
						.. "within ~9 yd; if nothing is there the arrow moves on after a second. Turns on soft-target "
						.. "interact (range 15, all around); turning this off restores your previous settings. "
						.. "Without it the arrow still moves on when you pass or ride past a spot.",
					disabled = function() return not GR.detectionReady end,
					get = function() return P().detectNodes end,
					set = function(_, v) P().detectNodes = v; GR:ApplyDetectionCVars() end,
				},
				reset = {
					type = "execute", order = 5, name = "Reset position",
					func = function() GR:ResetArrowPosition() end,
				},
				highlight = {
					type = "color", order = 6, hasAlpha = true, name = "Current leg color",
					desc = "Color of the route segment you are walking now, on both maps.",
					get = colorGetter("highlightColor"),
					set = colorSetter("highlightColor", refreshMaps),
				},
			},
		},
		lines = {
			type = "group", inline = true, order = 25, name = "Line readability",
			args = {
				outline = {
					type = "toggle", order = 1, name = "Dark outline",
					desc = "Draw a thin dark edge under route lines so they stand out on any terrain.",
					get = function() return P().lineOutline end,
					set = function(_, v) P().lineOutline = v; refreshMaps() end,
				},
				gap = {
					type = "toggle", order = 2, name = "Gap around nodes",
					desc = "Stop lines a few pixels short of each node so ore icons are never covered.",
					get = function() return P().nodeGap end,
					set = function(_, v) P().nodeGap = v; refreshMaps() end,
				},
				resetColors = {
					type = "execute", order = 3, name = "Reset colours",
					desc = "Teal route and magenta current leg: colours no ore icon uses.",
					func = function()
						local p = P()
						p.mapLineColor, p.minimapLineColor, p.highlightColor = nil, nil, nil -- AceDB defaults return
						refreshMaps()
					end,
				},
			},
		},
		worldmap = {
			type = "group", inline = true, order = 30, name = "World map",
			args = {
				show = {
					type = "toggle", order = 1, name = "Show route",
					get = function() return P().showWorldMap end,
					set = function(_, v) P().showWorldMap = v; GR:RefreshWorldMap() end,
				},
				color = {
					type = "color", order = 2, hasAlpha = true, name = "Line color",
					get = colorGetter("mapLineColor"),
					set = colorSetter("mapLineColor", function() GR:RefreshWorldMap() end),
				},
				width = {
					type = "range", order = 3, name = "Line width", min = 1, max = 10, step = 0.5,
					get = function() return P().mapLineWidth end,
					set = function(_, v) P().mapLineWidth = v; GR:RefreshWorldMap() end,
				},
			},
		},
		minimap = {
			type = "group", inline = true, order = 40, name = "Minimap",
			args = {
				show = {
					type = "toggle", order = 1, name = "Show route",
					get = function() return P().showMinimap end,
					set = function(_, v) P().showMinimap = v; GR:RefreshMinimap() end,
				},
				color = {
					type = "color", order = 2, hasAlpha = true, name = "Line color",
					get = colorGetter("minimapLineColor"),
					set = colorSetter("minimapLineColor", function() GR:RefreshMinimap() end),
				},
				width = {
					type = "range", order = 3, name = "Line width", min = 1, max = 10, step = 0.5,
					get = function() return P().minimapLineWidth end,
					set = function(_, v) P().minimapLineWidth = v; GR:RefreshMinimap() end,
				},
			},
		},
	},
}

function GR:NotifyConfig()
	local acr = LibStub("AceConfigRegistry-3.0", true)
	if acr and self.configRegistered then acr:NotifyChange(APP) end
end

function GR:OpenConfig()
	if self.configCategoryID and Settings and Settings.OpenToCategory then
		if pcall(Settings.OpenToCategory, self.configCategoryID) then return end
	end
	local acd = LibStub("AceConfigDialog-3.0", true)
	if acd and self.configRegistered then acd:Open(APP) end
end

function GR:InitConfig()
	local acr = LibStub("AceConfigRegistry-3.0", true)
	local acd = LibStub("AceConfigDialog-3.0", true)
	if not (acr and acd) then
		self:Print("Settings page unavailable (AceConfig not found); use /groutes commands.")
		return
	end
	acr:RegisterOptionsTable(APP, options)
	self.configRegistered = true
	-- nest under GatherMate2's page; fall back to a top-level page if that parent is missing
	local ok, _, id = pcall(acd.AddToBlizOptions, acd, APP, "Routes", PARENT)
	if not ok then
		ok, _, id = pcall(acd.AddToBlizOptions, acd, APP, "GatherRoutes")
	end
	if ok then self.configCategoryID = id end
	-- keep the page's summary current
	self:AddRouteListener(function() self:NotifyConfig() end)
end
