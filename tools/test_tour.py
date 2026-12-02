"""Line-for-line Python port of GatherRoutes/Tour.lua (1-based arrays, index 0 unused),
run against the real Forever mining data."""
import itertools, math, random, re, sys, time

EPS = 1e-6
MAX_ROUNDS = 50
ops = 0  # distance evaluations (proxy for WoW CPU time)


def dist(X, Y, a, b):
    global ops
    ops += 1
    dx, dy = X[a] - X[b], Y[a] - Y[b]
    return math.sqrt(dx * dx + dy * dy)


def length(X, Y, order):
    n = len(order) - 1
    if n < 2:
        return 0
    t = sum(math.dist((X[order[i]], Y[order[i]]), (X[order[i + 1]], Y[order[i + 1]])) for i in range(1, n))
    return t + math.dist((X[order[n]], Y[order[n]]), (X[order[1]], Y[order[1]]))


def nearest_neighbour(X, Y, start=1):
    n = len(X) - 1
    visited = {start}
    order = [None, start]
    cur = start
    for k in range(2, n + 1):
        best, bestD = None, math.inf
        for j in range(1, n + 1):
            if j not in visited:
                d = dist(X, Y, cur, j)
                if d < bestD:
                    best, bestD = j, d
        visited.add(best)
        order.append(best)
        cur = best
    return order


def reverse(order, i, j):
    while i < j:
        order[i], order[j] = order[j], order[i]
        i, j = i + 1, j - 1


def two_opt_pass(X, Y, order):
    n = len(order) - 1
    improved = False
    for i in range(1, n - 1):  # 1 .. n-2
        a, b = order[i], order[i + 1]
        dab = dist(X, Y, a, b)
        jmax = (n - 1) if i == 1 else n
        for j in range(i + 2, jmax + 1):
            c = order[j]
            d = order[1 if j == n else j + 1]
            delta = dist(X, Y, a, c) + dist(X, Y, b, d) - dab - dist(X, Y, c, d)
            if delta < -EPS:
                reverse(order, i + 1, j)
                improved = True
                b = order[i + 1]
                dab = dist(X, Y, a, b)
    return improved


def move_segment(order, i, ln, j, reversed_):
    n = len(order) - 1
    seg = [order[i + k] for k in range(ln)]
    if reversed_:
        seg.reverse()
    out = [None]
    for k in range(1, n + 1):
        if k < i or k >= i + ln:
            out.append(order[k])
            if k == j:
                out.extend(seg)
    order[:] = out


def or_opt_pass(X, Y, order):
    n = len(order) - 1
    improved = False
    for ln in (1, 2, 3):
        if n < ln + 3:
            break
        i = 2
        while i <= n - ln + 1:
            s1, s2 = order[i], order[i + ln - 1]
            prev = order[i - 1]
            nxt_idx = i + ln
            nxt = order[1 if nxt_idx > n else nxt_idx]
            gain = dist(X, Y, prev, s1) + dist(X, Y, s2, nxt) - dist(X, Y, prev, nxt)
            moved = False
            if gain > EPS:
                for j in range(1, n + 1):
                    if j < i - 1 or j > i + ln - 1:
                        p = order[j]
                        q = order[1 if j == n else j + 1]
                        dpq = dist(X, Y, p, q)
                        fwd = dist(X, Y, p, s1) + dist(X, Y, s2, q) - dpq
                        rev = dist(X, Y, p, s2) + dist(X, Y, s1, q) - dpq
                        if fwd < gain - EPS or rev < gain - EPS:
                            move_segment(order, i, ln, j, rev < fwd)
                            improved = moved = True
                            break
            if not moved:
                i += 1
    return improved


def solve(X, Y):
    n = len(X) - 1
    if n == 0:
        return [None], 0, 0, 0
    if n <= 3:
        order = [None] + list(range(1, n + 1))
        return order, length(X, Y, order), length(X, Y, order), 0
    order = nearest_neighbour(X, Y, 1)
    nn_len = length(X, Y, order)
    rounds = 0
    for _ in range(MAX_ROUNDS):
        rounds += 1
        a = two_opt_pass(X, Y, order)
        b = or_opt_pass(X, Y, order)
        if not (a or b):
            break
    return order, length(X, Y, order), nn_len, rounds


def brute(X, Y):
    n = len(X) - 1
    best = math.inf
    for perm in itertools.permutations(range(2, n + 1)):
        best = min(best, length(X, Y, [None, 1, *perm]))
    return best


def load_zones(path):
    zones, cur = {}, None
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^\t\[(\d+)\] = \{", line)
        if m:
            cur = int(m.group(1)); zones[cur] = []; continue
        m = re.match(r"^\t\t\[(\d+)\] = (\d+)", line)
        if m and cur is not None:
            coord = int(m.group(1))
            zones[cur].append((coord // 1000000 / 10000, coord % 1000000 // 100 / 10000, int(m.group(2))))
    return zones


def main():
    random.seed(1)
    # 1) optimality vs brute force on small random instances
    worst = 0
    for trial in range(200):
        n = random.randint(4, 9)
        X = [None] + [random.uniform(0, 1000) for _ in range(n)]
        Y = [None] + [random.uniform(0, 1000) for _ in range(n)]
        order, L, *_ = solve(X, Y)
        assert sorted(order[1:]) == list(range(1, n + 1)), "not a permutation"
        opt = brute(X, Y)
        worst = max(worst, L / opt - 1)
    print(f"small instances: 200 trials, worst gap vs optimal = {worst*100:.2f}%")

    # 2) real Forever zones (zone treated as 1000x1000 yd; real sizes come from HBD in game)
    zones = load_zones(sys.argv[1])
    global ops
    print(f"{'zone':>6} {'nodes':>5} {'NN yd':>8} {'final yd':>8} {'gain':>6} {'rounds':>6} {'dist evals':>11} {'py ms':>7}")
    tot_ops_max = 0
    for zone, pts in sorted(zones.items(), key=lambda kv: -len(kv[1])):
        X = [None] + [p[0] * 1000 for p in pts]
        Y = [None] + [p[1] * 1000 for p in pts]
        ops = 0
        t0 = time.perf_counter()
        order, L, nn, rounds = solve(X, Y)
        ms = (time.perf_counter() - t0) * 1000
        assert sorted(order[1:]) == list(range(1, len(pts) + 1)), f"zone {zone}: not a permutation"
        assert abs(L - length(X, Y, order)) < 1e-6
        tot_ops_max = max(tot_ops_max, ops)
        print(f"{zone:>6} {len(pts):>5} {nn:>8.0f} {L:>8.0f} {(100*(1-L/nn) if nn else 0):>5.1f}% {rounds:>6} {ops:>11,} {ms:>7.0f}")
    print(f"max distance evaluations in one zone: {tot_ops_max:,}")


if __name__ == "__main__":
    main()
