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
	return string.format("%s: %d stops, %d yd per loop. Filter: %s.%s", label, #route.stops,
		math.floor(route.length), desc, skill and ("  Mining skill: " .. skill) or "")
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
		route = {
			type = "group", inline = true, order = 10, name = "Route",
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
