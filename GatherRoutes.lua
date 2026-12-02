--[[
	GatherRoutes: builds efficient gathering routes from GatherMate2's node database.
	Ace libraries are not embedded; they come from GatherMate2's copies via LibStub
	(GatherMate2 is a hard dependency, so it always loads first).
]]
local ADDON_NAME = ...
local GatherRoutes = LibStub("AceAddon-3.0"):NewAddon(ADDON_NAME, "AceConsole-3.0", "AceEvent-3.0")
_G.GatherRoutes = GatherRoutes

local GatherMate -- set in OnInitialize

local defaults = {
	profile = {
		nodeType = "Mining",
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
end

-- Returns node count for a zone and node type, ignoring GM2's display filter.
function GatherRoutes:CountNodes(zone, nodeType)
	local count = 0
	for _ in GatherMate:GetNodesForZone(zone, nodeType, true) do
		count = count + 1
	end
	return count
end

function GatherRoutes:SlashCommand(input)
	local zone = GatherMate.HBD:GetPlayerZone()
	if not zone then
		self:Print("Could not determine your current zone.")
		return
	end
	local nodeType = self.db.profile.nodeType
	local zoneName = GatherMate:MapLocalize(zone) or tostring(zone)
	self:Print(string.format("%s (map %d): %d %s nodes in GatherMate2.",
		zoneName, zone, self:CountNodes(zone, nodeType), nodeType))
end

-- Addon compartment launcher (must be a global, named in the TOC).
function GatherRoutes_OnCompartmentClick()
	GatherRoutes:SlashCommand("")
end
