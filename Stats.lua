--[[
	Stats.lua: learning from your own runs, and ores-per-minute tracking.

	Live probability per spawn location. The map is cut into CELLS x CELLS cells
	(0.5% of the zone, roughly one spawn spot). Each cell counts visits (v) and finds (f):
	  - mined a node there                 -> v+1, f+1
	  - detection saw the spot empty       -> v+1 for each spawn point of the stop
	  - detection saw a node, you moved on -> v+1, f+1 (it was there)
	p(cell) = (f + p0 * K) / (v + K), with p0 learned from all your visits (prior 0.25).
	The planner (Loops.lua) uses these as stop values, so routes drift toward spots that
	actually produce for you and away from camped or dead ones. Re-planning is explicit
	(zone entry, settings, "Re-plan") so routes don't shift under you mid-loop.

	Rates. A session clock runs while you're in the zone with a route, pausing after
	IDLE_AFTER seconds without moving. Every node you mine in the zone counts. The same
	time and ores are also credited to the selected loop (keyed by zone, length class
	and rough position), giving a measured ores/min per loop next to the planner's estimate.

	Saved in db.global.learn = { cells = { [zone] = { [cell] = {v, f} } },
	                             totals = {v, f}, loops = { [sig] = {sec, ores} } }
]]
local ADDON_NAME, ns = ...
local GR = _G.GatherRoutes

local floor = math.floor
local CELLS = 200          -- cells per map axis
local K = 4                -- prior weight (pseudo-visits) per cell
local DEFAULT_P = 0.25     -- live share before we know anything
local GLOBAL_K = 10        -- prior weight for the learned global share
local IDLE_AFTER = 45      -- seconds without moving pauses the clocks
local RECORD_DEBOUNCE = 90 -- seconds before the same stop can be recorded again
local MIN_MEASURED_SEC = 120

GR.session = nil

local function learn()
	return GR.db.global.learn
end

local function cellKey(x, y)
	return floor(x * CELLS) * 1000 + floor(y * CELLS)
end

-- Learned share of spawn points that hold a node when visited (all zones).
function GR:LearnedPrior()
	local t = learn().totals
	return (t.f + DEFAULT_P * GLOBAL_K) / (t.v + GLOBAL_K)
end

function GR:LiveProbability(zone, x, y)
	local p0 = self:LearnedPrior()
	local cells = learn().cells[zone]
	local c = cells and cells[cellKey(x, y)]
	if not c then return p0 end
	return (c.f + p0 * K) / (c.v + K)
end

function GR:RecordSpot(zone, x, y, found)
	local L = learn()
	L.cells[zone] = L.cells[zone] or {}
	local key = cellKey(x, y)
	local c = L.cells[zone][key]
	if not c then
		c = { v = 0, f = 0 }
		L.cells[zone][key] = c
	end
	c.v = c.v + 1
	L.totals.v = L.totals.v + 1
	if found then
		c.f = c.f + 1
		L.totals.f = L.totals.f + 1
	end
end

-- One observation of a stop (debounced so one pass counts once).
-- found: mined it or saw it; member: the spawn point that had the node (defaults to the first).
function GR:RecordStopVisit(zone, stop, found, member)
	if not (zone and stop and stop.members and #stop.members > 0) then return end
	local now = GetTime()
	if stop.lastRecorded and now - stop.lastRecorded < RECORD_DEBOUNCE then return end
	stop.lastRecorded = now
	if found then
		local m = member or stop.members[1]
		self:RecordSpot(zone, m.x, m.y, true)
	else
		for _, m in ipairs(stop.members) do self:RecordSpot(zone, m.x, m.y, false) end
	end
end

function GR:ResetLearning()
	local L = learn()
	wipe(L.cells)
	wipe(L.loops)
	L.totals.v, L.totals.f = 0, 0
	self.session = nil
end

-- Spawn locations with at least one observation, and observations in total.
function GR:LearningSummary()
	local L = learn()
	local spots = 0
	for _, cells in pairs(L.cells) do
		for _ in pairs(cells) do spots = spots + 1 end
	end
	return spots, L.totals.v, L.totals.f, self:LearnedPrior()
end

---------------------------------------------------------------------------
-- Loop identity for measured rates: zone, length class, rough centre of the ring.
---------------------------------------------------------------------------
function GR:LoopSignature(route, cand)
	if not (route and cand and #cand.stops > 0) then return nil end
	local cx, cy = 0, 0
	for _, s in ipairs(cand.stops) do cx, cy = cx + s.x, cy + s.y end
	cx, cy = cx / #cand.stops, cy / #cand.stops
	local class = route.mode == "loop" and self.db.profile.loopLength or "zone"
	return string.format("%d:%s:%d,%d", route.zone, class, floor(cx * 20), floor(cy * 20))
end

-- Measured ores/min for a candidate, with the minutes behind it (nil until enough time).
function GR:MeasuredRate(route, cand)
	local sig = self:LoopSignature(route, cand)
	local rec = sig and learn().loops[sig]
	if not rec or rec.sec < MIN_MEASURED_SEC then return nil, rec and rec.sec / 60 or 0 end
	return rec.ores / (rec.sec / 60), rec.sec / 60
end

---------------------------------------------------------------------------
-- Session clock (driven from Arrow.lua's 20 Hz driver)
---------------------------------------------------------------------------
function GR:TickSession(elapsed, zone, px, py)
	local route = zone and self.routes[zone]
	if not route or not px then return end
	local s = self.session
	local now = GetTime()
	if not s or s.zone ~= zone then
		s = { zone = zone, active = 0, ores = 0, lastMove = now, px = px, py = py }
		self.session = s
	end
	local dx, dy = px - s.px, py - s.py
	if dx * dx + dy * dy > 0.25 then
		s.lastMove, s.px, s.py = now, px, py
	end
	if now - s.lastMove > IDLE_AFTER then return end
	s.active = s.active + elapsed
	local cand = route.candidates and route.candidates[route.loopIndex or 1]
	local sig = self:LoopSignature(route, cand)
	if sig then
		local loops = learn().loops
		loops[sig] = loops[sig] or { sec = 0, ores = 0 }
		loops[sig].sec = loops[sig].sec + elapsed
	end
end

-- A node was mined in `zone` (any mining node, on the route or not).
function GR:CountOre(zone)
	local s = self.session
	if s and s.zone == zone then s.ores = s.ores + 1 end
	local route = self.routes[zone]
	local cand = route and route.candidates and route.candidates[route.loopIndex or 1]
	local sig = self:LoopSignature(route, cand)
	if sig then
		local loops = learn().loops
		loops[sig] = loops[sig] or { sec = 0, ores = 0 }
		loops[sig].ores = loops[sig].ores + 1
	end
end

-- ores, minutes, ores/min for the current session (nil rate until a minute has passed)
function GR:SessionStats()
	local s = self.session
	if not s then return 0, 0, nil end
	local minutes = s.active / 60
	return s.ores, minutes, minutes >= 1 and s.ores / minutes or nil
end

function GR:ResetSession()
	self.session = nil
end
