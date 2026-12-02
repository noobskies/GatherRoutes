--[[
	Tour.lua: closed-loop route solver (travelling-salesman heuristic).
	Pure Lua 5.1, no WoW API, so it can be tested outside the game.

	ns.Tour.Solve(X, Y, checkpoint) -> order, length
	  X, Y       arrays of point coordinates in yards (1..n)
	  checkpoint optional function called periodically from inner loops;
	             the caller uses it to coroutine.yield() when out of frame budget
	  order      array of point indices visiting every point once (loop closes back to order[1])
	  length     total loop length in yards

	Method: nearest-neighbour construction, then 2-opt and Or-opt local search
	repeated until neither finds an improvement.
]]
local _, ns = ...
ns = ns or {}

local sqrt = math.sqrt
local EPS = 1e-6
local CHECK_EVERY = 256 -- inner iterations between checkpoint calls
local MAX_ROUNDS = 50

local Tour = {}
ns.Tour = Tour

local function dist(X, Y, a, b)
	local dx, dy = X[a] - X[b], Y[a] - Y[b]
	return sqrt(dx * dx + dy * dy)
end

function Tour.Length(X, Y, order)
	local n = #order
	if n < 2 then return 0 end
	local total = 0
	for i = 1, n - 1 do
		total = total + dist(X, Y, order[i], order[i + 1])
	end
	return total + dist(X, Y, order[n], order[1])
end

-- Greedy construction: always walk to the closest unvisited point.
function Tour.NearestNeighbour(X, Y, start, checkpoint)
	local n = #X
	local visited, order = {}, {}
	local cur = start or 1
	visited[cur] = true
	order[1] = cur
	local tick = 0
	for k = 2, n do
		local best, bestD = nil, math.huge
		for j = 1, n do
			if not visited[j] then
				local d = dist(X, Y, cur, j)
				if d < bestD then best, bestD = j, d end
			end
			tick = tick + 1
			if checkpoint and tick >= CHECK_EVERY then tick = 0; checkpoint() end
		end
		visited[best] = true
		order[k] = best
		cur = best
	end
	return order
end

local function reverse(order, i, j)
	while i < j do
		order[i], order[j] = order[j], order[i]
		i, j = i + 1, j - 1
	end
end

-- One full 2-opt sweep: uncross edges (a,b)+(c,d) -> (a,c)+(b,d). Returns true if improved.
function Tour.TwoOptPass(X, Y, order, checkpoint)
	local n = #order
	local improved = false
	local tick = 0
	for i = 1, n - 2 do
		local a, b = order[i], order[i + 1]
		local dab = dist(X, Y, a, b)
		-- when i == 1, j == n would pair edge (1,2) with the closing edge (n,1): adjacent, skip
		local jmax = (i == 1) and (n - 1) or n
		for j = i + 2, jmax do
			local c = order[j]
			local d = order[j == n and 1 or j + 1]
			local delta = dist(X, Y, a, c) + dist(X, Y, b, d) - dab - dist(X, Y, c, d)
			if delta < -EPS then
				reverse(order, i + 1, j)
				improved = true
				b = order[i + 1]
				dab = dist(X, Y, a, b)
			end
			tick = tick + 1
			if checkpoint and tick >= CHECK_EVERY then tick = 0; checkpoint() end
		end
	end
	return improved
end

-- Move segment order[i..i+len-1] to sit between order[j] and its successor, optionally reversed.
local function moveSegment(order, i, len, j, reversed)
	local n = #order
	local seg = {}
	for k = 0, len - 1 do seg[k + 1] = order[i + k] end
	if reversed then
		for k = 1, math.floor(len / 2) do
			seg[k], seg[len - k + 1] = seg[len - k + 1], seg[k]
		end
	end
	local out = {}
	for k = 1, n do
		if k < i or k >= i + len then
			out[#out + 1] = order[k]
			if k == j then
				for s = 1, len do out[#out + 1] = seg[s] end
			end
		end
	end
	for k = 1, n do order[k] = out[k] end
end

-- One Or-opt sweep: relocate runs of 1..3 consecutive points to a cheaper spot. Returns true if improved.
function Tour.OrOptPass(X, Y, order, checkpoint)
	local n = #order
	local improved = false
	local tick = 0
	for len = 1, 3 do
		if n < len + 3 then break end
		local i = 2
		while i <= n - len + 1 do
			local s1, s2 = order[i], order[i + len - 1]
			local prev = order[i - 1]
			local nextIdx = i + len
			local nxt = order[nextIdx > n and 1 or nextIdx]
			local gain = dist(X, Y, prev, s1) + dist(X, Y, s2, nxt) - dist(X, Y, prev, nxt)
			local moved = false
			if gain > EPS then
				for j = 1, n do
					-- edge (order[j], order[j+1]) must not touch the segment or its endpoints' joins
					if j < i - 1 or j > i + len - 1 then
						local p = order[j]
						local q = order[j == n and 1 or j + 1]
						local dpq = dist(X, Y, p, q)
						local fwd = dist(X, Y, p, s1) + dist(X, Y, s2, q) - dpq
						local rev = dist(X, Y, p, s2) + dist(X, Y, s1, q) - dpq
						if fwd < gain - EPS or rev < gain - EPS then
							moveSegment(order, i, len, j, rev < fwd)
							improved, moved = true, true
							break
						end
					end
					tick = tick + 1
					if checkpoint and tick >= CHECK_EVERY then tick = 0; checkpoint() end
				end
			end
			if not moved then i = i + 1 end
		end
	end
	return improved
end

function Tour.Solve(X, Y, checkpoint)
	local n = #X
	if n == 0 then return {}, 0 end
	if n <= 3 then
		local order = {}
		for k = 1, n do order[k] = k end
		return order, Tour.Length(X, Y, order)
	end
	local order = Tour.NearestNeighbour(X, Y, 1, checkpoint)
	for _ = 1, MAX_ROUNDS do
		local a = Tour.TwoOptPass(X, Y, order, checkpoint)
		local b = Tour.OrOptPass(X, Y, order, checkpoint)
		if not (a or b) then break end
	end
	return order, Tour.Length(X, Y, order)
end

return Tour
