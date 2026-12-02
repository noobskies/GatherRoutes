--[[
	Loops.lua: "farm loop" planner. Pure Lua 5.1 (uses ns.Tour), no WoW API, so it can be
	ported and tested offline (tools/test_loops.py is a line-for-line Python port).

	Model. GatherMate2 records spawn POINTS; only some hold a live node at any moment.
	Each point has a live probability p (learned per map cell in Stats.lua, prior ~0.25).
	A loop is a ring of stops you ride through, plus side nodes within `corridor` yards of
	the ring that you only detour to when they are live. Expected cost of one lap:
	    seconds = (ringYards + sum(side.v * 2 * side.detour)) / speed + value * gather
	    value   = sum of stop values (expected live nodes per lap)
	    rate    = value / seconds * 60           (expected ores per minute)
	The planner looks for the highest-rate loops of a chosen length, which is what hand-made
	routes (e.g. Method's) do by eye: smooth rings through dense pockets, outliers dropped.

	API
	  Loops.MergeStops(points, mergeYards) -> stops
	      points: { {X, Y (yards), x, y (0..1), coord, nodeID, p}, ... }
	      stop:   { X, Y, x, y, members = {points}, v (value), id (smallest member coord), nodeID }
	  Loops.FinishStop(stop)                 recompute centroid / value / id after edits
	  Loops.Plan(stops, opts, checkpoint)    -> up to opts.count candidates, best first
	  Loops.WholeZone(stops, opts, checkpoint) -> one candidate visiting every stop
	      opts: { lmin, lmax (yards), speed (yd/s), gather (s), corridor (yd), count, overlap }
	      candidate: { stops = {ring stop objects in order}, pickups = { {stop, detour, seg} },
	                   length (ring yards), value, seconds, rate (ores/min) }
	  Loops.Evaluate(cand, opts)             recompute length/value/seconds/rate in place
]]
local _, ns = ...
ns = ns or {}

local sqrt, floor, max = math.sqrt, math.floor, math.max
local EPS = 1e-6
local NEAR = 12        -- insertion candidates considered per growth step
local MAX_SEEDS = 60   -- seed stops tried per plan
local REFINE_MAX = 12  -- distinct snapshots refined per plan
local MIN_RING = 4     -- a loop keeps at least this many ring stops
local PRIOR_P = 0.25

local Loops = {}
ns.Loops = Loops

local function dist(a, b)
	local dx, dy = a.X - b.X, a.Y - b.Y
	return sqrt(dx * dx + dy * dy)
end

-- distance from p to segment a-b
local function segDist(p, a, b)
	local vx, vy = b.X - a.X, b.Y - a.Y
	local wx, wy = p.X - a.X, p.Y - a.Y
	local l2 = vx * vx + vy * vy
	local t = 0
	if l2 > 0 then t = (wx * vx + wy * vy) / l2 end
	if t < 0 then t = 0 elseif t > 1 then t = 1 end
	local dx, dy = wx - t * vx, wy - t * vy
	return sqrt(dx * dx + dy * dy)
end
Loops.SegDist = segDist

---------------------------------------------------------------------------
-- Stops
---------------------------------------------------------------------------
function Loops.FinishStop(s)
	local n = #s.members
	local sx, sy, fx, fy, miss = 0, 0, 0, 0, 1
	local counts, id = {}, nil
	for _, m in ipairs(s.members) do
		sx, sy, fx, fy = sx + m.X, sy + m.Y, fx + m.x, fy + m.y
		miss = miss * (1 - (m.p or PRIOR_P))
		counts[m.nodeID] = (counts[m.nodeID] or 0) + 1
		if not id or m.coord < id then id = m.coord end
	end
	if n == 0 then s.v = 0 return s end
	s.X, s.Y, s.x, s.y = sx / n, sy / n, fx / n, fy / n
	s.v = 1 - miss -- chance at least one member holds a node
	s.id = id
	local best, bestC
	for nodeID, c in pairs(counts) do
		if not bestC or c > bestC or (c == bestC and nodeID < best) then best, bestC = nodeID, c end
	end
	s.nodeID = best
	return s
end

-- Greedy merge: each point joins the nearest existing stop within `merge` yards, else starts one.
function Loops.MergeStops(points, merge)
	local stops, grid = {}, {}
	local function key(cx, cy) return cx * 100000 + cy end
	for _, pt in ipairs(points) do
		local cx, cy = floor(pt.X / merge), floor(pt.Y / merge)
		local best, bestD
		for gx = cx - 1, cx + 1 do
			for gy = cy - 1, cy + 1 do
				local list = grid[key(gx, gy)]
				if list then
					for _, s in ipairs(list) do
						local dx, dy = s.X - pt.X, s.Y - pt.Y
						local d = dx * dx + dy * dy
						if d <= merge * merge and (not bestD or d < bestD) then best, bestD = s, d end
					end
				end
			end
		end
		if best then
			local m = #best.members
			best.members[m + 1] = pt
			best.X, best.Y = (best.X * m + pt.X) / (m + 1), (best.Y * m + pt.Y) / (m + 1)
		else
			local s = { X = pt.X, Y = pt.Y, members = { pt } }
			stops[#stops + 1] = s
			local k = key(cx, cy)
			grid[k] = grid[k] or {}
			table.insert(grid[k], s)
		end
	end
	for _, s in ipairs(stops) do Loops.FinishStop(s) end
	return stops
end

---------------------------------------------------------------------------
-- Growth: cheapest yards per expected node, best value-per-yard snapshot in [lmin, lmax]
---------------------------------------------------------------------------
local function grow(stops, seed, opts, checkpoint)
	local n = #stops
	local ring, inRing, near = { seed }, { [seed] = true }, {}
	for i = 1, n do near[i] = dist(stops[i], stops[seed]) end
	local L, V = 0, stops[seed].v
	local best
	local cand = {}
	while true do
		-- the NEAR closest unvisited stops (insertion-sorted by distance to the ring)
		local nc = 0
		for i = 1, n do
			if not inRing[i] then
				local d = near[i]
				if nc < NEAR then
					nc = nc + 1
					cand[nc] = i
				elseif d < near[cand[nc]] then
					cand[nc] = i
				else
					d = nil
				end
				if d then
					local k = nc
					while k > 1 and near[cand[k]] < near[cand[k - 1]] do
						cand[k], cand[k - 1] = cand[k - 1], cand[k]
						k = k - 1
					end
				end
			end
		end
		if nc == 0 then break end
		local m = #ring
		local bc, bpos, bcost, bscore
		for ci = 1, nc do
			local c = cand[ci]
			local sc = stops[c]
			local cost, pos
			if m == 1 then
				cost, pos = 2 * dist(stops[ring[1]], sc), 2
			else
				for j = 1, m do
					local a, b = stops[ring[j]], stops[ring[j == m and 1 or j + 1]]
					local d = dist(a, sc) + dist(sc, b) - dist(a, b)
					if not cost or d < cost then cost, pos = d, j + 1 end
				end
			end
			local score = cost / max(sc.v, 0.01)
			if not bscore or score < bscore then bc, bpos, bcost, bscore = c, pos, cost, score end
		end
		if L + bcost > opts.lmax then break end
		table.insert(ring, bpos, bc)
		inRing[bc] = true
		L, V = L + bcost, V + stops[bc].v
		local sb = stops[bc]
		for i = 1, n do
			if not inRing[i] then
				local d = dist(stops[i], sb)
				if d < near[i] then near[i] = d end
			end
		end
		if L >= opts.lmin then
			local s = V / L
			if not best or s > best.score then
				local copy = {}
				for k = 1, #ring do copy[k] = ring[k] end
				best = { score = s, ring = copy, L = L }
			end
		end
		if checkpoint then checkpoint() end
	end
	return best
end

---------------------------------------------------------------------------
-- Evaluation, refinement
---------------------------------------------------------------------------
function Loops.Evaluate(c, opts)
	local ring, m = c.stops, #c.stops
	local L = 0
	for j = 1, m do L = L + dist(ring[j], ring[j == m and 1 or j + 1]) end
	local V, detour = 0, 0
	for j = 1, m do V = V + ring[j].v end
	for _, pk in ipairs(c.pickups) do
		V = V + pk.stop.v
		detour = detour + pk.stop.v * 2 * pk.detour
	end
	c.length, c.value = L, V
	c.seconds = (L + detour) / opts.speed + V * opts.gather
	c.rate = c.seconds > 0 and V / c.seconds * 60 or 0
	return c
end

-- Side nodes: every non-ring stop within `corridor` yards of a ring segment.
function Loops.AssignPickups(c, allStops, opts)
	local ring, m = c.stops, #c.stops
	local onRing = {}
	for j = 1, m do onRing[ring[j]] = true end
	local pickups = {}
	for _, s in ipairs(allStops) do
		if not onRing[s] and m >= 2 then
			local bestD, bestJ
			for j = 1, m do
				local d = segDist(s, ring[j], ring[j == m and 1 or j + 1])
				if not bestD or d < bestD then bestD, bestJ = d, j end
			end
			if bestD <= opts.corridor then
				pickups[#pickups + 1] = { stop = s, detour = bestD, seg = bestJ }
			end
		end
	end
	c.pickups = pickups
	return c
end

local function refine(stops, ringIdx, opts, checkpoint, keepAll)
	local Tour = ns.Tour
	local X, Y = {}, {}
	for k, i in ipairs(ringIdx) do X[k], Y[k] = stops[i].X, stops[i].Y end
	local order = Tour.Solve(X, Y, checkpoint)
	local ring = {}
	for k, o in ipairs(order) do ring[k] = stops[ringIdx[o]] end
	-- straighten: a ring stop becomes a side node when riding past saves more yards than the
	-- expected detours cost: its own (value * 2 * distance to the new segment) plus the change
	-- for side nodes already hanging off the two segments being merged. Every side node must
	-- stay within the corridor, so each accepted step strictly shortens the expected lap.
	if not keepAll then
		local demoted = {} -- { stop, a, b (segment endpoints), dd }
		local changed = true
		while changed and #ring > MIN_RING do
			changed = false
			local m = #ring
			for j = 1, m do
				local a = ring[j == 1 and m or j - 1]
				local b = ring[j]
				local c = ring[j == m and 1 or j + 1]
				local dd = segDist(b, a, c)
				if dd <= opts.corridor then
					local cost = 2 * b.v * dd
					local ok = true
					for _, k in ipairs(demoted) do
						if (k.a == a and k.b == b) or (k.a == b and k.b == c) then
							local nd = segDist(k.stop, a, c)
							if nd > opts.corridor then ok = false break end
							cost = cost + 2 * k.stop.v * (nd - k.dd)
						end
					end
					local save = dist(a, b) + dist(b, c) - dist(a, c)
					if ok and save > cost + EPS then
						for _, k in ipairs(demoted) do
							if (k.a == a and k.b == b) or (k.a == b and k.b == c) then
								k.a, k.b, k.dd = a, c, segDist(k.stop, a, c)
							end
						end
						demoted[#demoted + 1] = { stop = b, a = a, b = c, dd = dd }
						table.remove(ring, j)
						changed = true
						break
					end
				end
			end
			if checkpoint then checkpoint() end
		end
	end
	local cand = { stops = ring, pickups = {} }
	if not keepAll then Loops.AssignPickups(cand, stops, opts) end
	return Loops.Evaluate(cand, opts)
end

local function stopSet(c)
	local set, n = {}, 0
	for _, s in ipairs(c.stops) do set[s] = true; n = n + 1 end
	for _, pk in ipairs(c.pickups) do
		if not set[pk.stop] then set[pk.stop] = true; n = n + 1 end
	end
	return set, n
end

-- shared / smaller set
local function overlap(a, b)
	local sa, na = stopSet(a)
	local sb, nb = stopSet(b)
	local shared = 0
	for s in pairs(sa) do if sb[s] then shared = shared + 1 end end
	local small = na < nb and na or nb
	return small > 0 and shared / small or 0
end

local function ringOverlap(ringA, ringB)
	local set = {}
	for _, i in ipairs(ringB) do set[i] = true end
	local shared = 0
	for _, i in ipairs(ringA) do if set[i] then shared = shared + 1 end end
	local small = #ringA < #ringB and #ringA or #ringB
	return small > 0 and shared / small or 0
end

function Loops.Plan(stops, opts, checkpoint)
	local n = #stops
	if n < MIN_RING then return {} end
	local step = max(1, floor(n / MAX_SEEDS))
	local snaps = {}
	for s = 1, n, step do
		local b = grow(stops, s, opts, checkpoint)
		if b then snaps[#snaps + 1] = b end
	end
	table.sort(snaps, function(a, b) return a.score > b.score end)
	local refined, taken = {}, {}
	for _, sn in ipairs(snaps) do
		if #refined >= REFINE_MAX then break end
		local distinct = true
		for _, r in ipairs(taken) do
			if ringOverlap(sn.ring, r) > 0.6 then distinct = false break end
		end
		if distinct then
			taken[#taken + 1] = sn.ring
			refined[#refined + 1] = refine(stops, sn.ring, opts, checkpoint)
		end
	end
	table.sort(refined, function(a, b) return a.rate > b.rate end)
	local chosen = {}
	for _, c in ipairs(refined) do
		local ok = #c.stops >= MIN_RING
		for _, o in ipairs(chosen) do
			if overlap(c, o) > opts.overlap then ok = false break end
		end
		if ok then chosen[#chosen + 1] = c end
		if #chosen >= opts.count then break end
	end
	return chosen
end

function Loops.WholeZone(stops, opts, checkpoint)
	local idx = {}
	for i = 1, #stops do idx[i] = i end
	if #idx == 0 then return { stops = {}, pickups = {}, length = 0, value = 0, seconds = 0, rate = 0 } end
	return refine(stops, idx, opts, checkpoint, true)
end

return Loops
