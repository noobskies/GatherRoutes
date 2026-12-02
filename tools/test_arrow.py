"""Checks for Arrow.lua.
1) Arrow angle == direction GatherMate2's rotating-minimap maths would show the node at.
2) Walking simulation on real Forever routes: a player who follows the arrow is led through
   every stop exactly once, in loop order, both when mining every node and when every node
   is missing (pass-by advancing). Ports the SyncTarget / OnNodeGathered / passing logic.
Run: python -I tools/test_arrow.py "<...>/GatherMate2_Data/forever/MiningData.lua"
"""
import math, random, sys, os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_tour  # noqa: E402  (solver port)

ARRIVE, LEAVE_EXTRA, GATHER_MATCH, SAME_SPOT = 10, 10, 15, 5


def angle_test():
    random.seed(3)
    worst = 0.0
    for _ in range(20000):
        px, py, nx, ny = (random.uniform(-500, 500) for _ in range(4))
        f = random.uniform(0, 2 * math.pi)
        dx, dy = px - nx, py - ny
        arrow = math.atan2(-dx, -dy) - f                       # Arrow.lua
        rx = dx * math.cos(f) - dy * math.sin(f)               # GatherMate2 addMiniPin rotation
        ry = dx * math.sin(f) + dy * math.cos(f)
        sx, sy = rx, -ry                                        # screen offset (x right, y up)
        screen = math.atan2(-sx, sy)                            # CCW from up
        diff = (arrow - screen + math.pi) % (2 * math.pi) - math.pi
        worst = max(worst, abs(diff))
    print(f"arrow angle vs rotating-minimap position: worst difference {worst:.2e} rad")
    assert worst < 1e-9


def wrap(i, n):
    return (i - 1) % n + 1


def simulate(P, gather):
    """P: 1-based list of (x, y) in travel order. Returns sequence of targets reached."""
    n = len(P) - 1
    d = lambda a, b: math.hypot(a[0] - b[0], a[1] - b[1])
    # start somewhere off-route
    player = [P[1][0] + 37.0, P[1][1] - 23.0]
    # SyncTarget
    idx = min(range(1, n + 1), key=lambda i: d(player, P[i]))
    direction = 1
    if n >= 3:
        direction = 1 if d(player, P[wrap(idx + 1, n)]) >= d(player, P[wrap(idx - 1, n)]) else -1
    start, reached, seq = idx, False, [idx]
    steps, limit = 0, int(sum(d(P[i], P[wrap(i + 1, n)]) for i in range(1, n + 1)) * 3) + 2000
    while len(seq) <= n and steps < limit:
        steps += 1
        tgt = P[idx]
        # the player walks to the target; once it counts as reached (or mined), on toward the next
        goal = P[wrap(idx + direction, n)] if reached else tgt
        gd = d(player, goal)
        if gd > 0:
            s = min(1.0, gd)
            player[0] += (goal[0] - player[0]) / gd * s
            player[1] += (goal[1] - player[1]) / gd * s
        dist = d(player, tgt)
        if gather and dist <= 4:
            # OnNodeGathered: prefer the target, else nearest stop within GATHER_MATCH
            best, bestD = None, None
            for i in range(1, n + 1):
                di = d(tgt, P[i])
                if di <= GATHER_MATCH and (i == idx or bestD is None or di < bestD):
                    best, bestD = i, di
                    if i == idx:
                        break
            # skip following stops at the same spot (shared spawn point), as Arrow.lua does
            k = best + direction  # best (normally the target) is already in seq
            for _ in range(n - 1):
                if d(tgt, P[wrap(k, n)]) > SAME_SPOT:
                    break
                seq.append(wrap(k, n))
                k += direction
            idx, reached = wrap(k, n), False
            seq.append(idx)
            continue
        if dist <= ARRIVE:
            reached = True
        if reached:
            passed = dist > ARRIVE + LEAVE_EXTRA
            if not passed and n > 1:
                passed = d(player, P[wrap(idx + direction, n)]) <= dist
            if passed:
                idx, reached = wrap(idx + direction, n), False
                seq.append(idx)
    expected = [wrap(start + k * direction, n) for k in range(n + 1)]
    return seq[: n + 1], expected, steps, limit


def main():
    angle_test()
    zones = test_tour.load_zones(sys.argv[1])
    ok = 0
    for zone, pts in sorted(zones.items(), key=lambda kv: -len(kv[1])):
        if len(pts) < 3:
            continue
        X = [None] + [p[0] * 1000 for p in pts]
        Y = [None] + [p[1] * 1000 for p in pts]
        order, *_ = test_tour.solve(X, Y)
        P = [None] + [(X[i], Y[i]) for i in order[1:]]
        for gather in (True, False):
            seq, expected, steps, limit = simulate(P, gather)
            assert seq == expected, f"zone {zone} gather={gather}: led off-order or stalled " \
                                    f"(first mismatch at {next((k for k, (a, b) in enumerate(zip(seq, expected)) if a != b), len(seq))}, steps {steps}/{limit})"
        ok += 1
    print(f"walking simulation: {ok} zones x (mine every node, all nodes missing): every stop visited once, in loop order")


if __name__ == "__main__":
    main()
