"""Checks for Arrow.lua.
1) Arrow angle == direction GatherMate2's rotating-minimap maths would show the node at.
2) Real-time walking simulation (20 Hz ticks) on every Forever mining zone, porting
   SyncTarget, OnNodeGathered and EvaluateAdvance line for line. Scenarios:
   mine   - every node is there and gets mined (detection on: "present" holds the target)
   walk   - every node missing, player walks up to each spot (detection off)
   sight  - every node missing, player sees it's empty from 40 yd and rides on (detection off)
   detect - every node missing, detection on (soft-interact sees nothing)
   jump   - player ignores the arrow and skips every 3rd node; the arrow must keep up
Run: python -I tools/test_arrow.py "<...>/GatherMate2_Data/forever/MiningData.lua"
"""
import math, random, sys, os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_tour  # noqa: E402  (solver port)

# Arrow.lua constants / defaults
ARRIVE, LEAVE_EXTRA, GATHER_MATCH, SAME_SPOT, TIE_SLACK = 10, 10, 15, 5, 3
LOOKAHEAD, JUMP_RADIUS, JUMP_AWAY, VEER, CATCHUP, DETECT_RANGE, ABSENT_DELAY = 3, 5, 3, 15, 10, 9, 1.0
TICK = 0.05
STILL_APPROACHING = 1.5
SOFT_RANGE = 15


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


def dist(a, b):
    return math.hypot(a[0] - b[0], a[1] - b[1])


class Arrow:
    """Port of the target logic in Arrow.lua."""

    def __init__(self, P, player, detect, present):
        self.P, self.n = P, len(P) - 1
        self.detect, self.present = detect, present   # present(i) -> node physically there?
        self.now = 0.0
        self.advances = []                             # (from_index, to_index, reason)
        # SyncTarget
        idx = min(range(1, self.n + 1), key=lambda i: dist(player, P[i]))
        self.dir = 1
        if self.n >= 3:
            self.dir = 1 if dist(player, P[wrap(idx + 1, self.n)]) >= dist(player, P[wrap(idx - 1, self.n)]) else -1
        self.set_target(idx, "sync")

    def set_target(self, i, reason):
        i = wrap(i, self.n)
        self.advances.append((getattr(self, "index", None), i, reason))
        self.index, self.reached, self.min_dist, self.absent_since, self.state = i, False, None, None, None
        self.seen = False
        self.sim_goal = None  # simulated player's committed side-trip to a visible node

    def skip(self, steps, reason):
        self.set_target(self.index + steps * self.dir, reason)

    def soft_state(self, player):
        # soft-interact: nearest physically present node within SOFT_RANGE (no other objects in the sim)
        if not self.detect:
            return "unknown"
        for i in range(1, self.n + 1):
            if self.present(i) and dist(player, self.P[i]) <= SOFT_RANGE:
                return "present"
        return "absent"

    def gathered(self, spot):
        best, best_d, target_d = None, None, None
        for i in range(1, self.n + 1):
            d = dist(self.P[i], spot)
            if i == self.index:
                target_d = d
            if d <= GATHER_MATCH and (best_d is None or d < best_d):
                best, best_d = i, d
        if best is None:
            return
        if target_d is not None and target_d <= GATHER_MATCH and target_d <= best_d + TIE_SLACK:
            best = self.index
        k = best + self.dir
        for _ in range(self.n - 1):
            if dist(self.P[wrap(k, self.n)], spot) > SAME_SPOT:
                break
            k += self.dir
        self.set_target(k, "mined")

    def evaluate(self, player):
        n, P, d = self.n, self.P, dist(player, self.P[self.index])
        if self.min_dist is None or d < self.min_dist:
            self.min_dist, self.min_time = d, self.now
        if d <= ARRIVE:
            self.reached = True
        approaching = (self.now - self.min_time) < STILL_APPROACHING and d - self.min_dist <= JUMP_AWAY
        self.state = "present" if self.seen else None
        if d <= DETECT_RANGE and self.detect:
            s = self.soft_state(player)
            if s == "present":
                self.state, self.seen, self.absent_since = "present", True, None
            elif s == "absent":
                self.absent_since = self.absent_since if self.absent_since is not None else self.now
                if self.now - self.absent_since >= ABSENT_DELAY:
                    self.skip(1, "absent")
                    return True
                self.state = "checking"
            else:
                self.absent_since = None
        else:
            self.absent_since = None
        if n < 2:
            return False
        if not self.reached and d > ARRIVE and not approaching:
            for k in range(1, min(LOOKAHEAD, n - 1) + 1):
                i = wrap(self.index + k * self.dir, n)
                if dist(player, P[i]) <= JUMP_RADIUS:
                    self.set_target(i, "jump")
                    return True
        if self.reached:
            holding = self.state == "present" and d <= ARRIVE
            nd = None if holding else dist(player, P[wrap(self.index + self.dir, n)])
            if d > ARRIVE + LEAVE_EXTRA or (nd is not None and nd <= d):
                self.skip(1, "passed")
                return True
            return False
        if d - self.min_dist > VEER:
            best_i, best_d = None, None
            for k in range(1, min(CATCHUP, n - 1) + 1):
                i = wrap(self.index + k * self.dir, n)
                dk = dist(player, P[i])
                if best_d is None or dk < best_d:
                    best_i, best_d = i, dk
            if best_i is not None and best_d <= d:
                self.set_target(best_i, "catchup")
                return True
        return False


def step_toward(player, goal, speed):
    gd = dist(player, goal)
    if gd > 0:
        s = min(speed * TICK, gd)
        player[0] += (goal[0] - player[0]) / gd * s
        player[1] += (goal[1] - player[1]) / gd * s


def run(P, scenario):
    n = len(P) - 1
    player = [P[1][0] + 37.0, P[1][1] - 23.0]
    mined = set()
    present = (lambda i: i not in mined) if scenario == "mine" else (lambda i: False)
    detect = scenario in ("mine", "detect")
    a = Arrow(P, player, detect, present)
    start, speed = a.index, (7.0 if scenario in ("walk", "detect", "mine") else 14.0)
    total = sum(dist(P[i], P[wrap(i + 1, n)]) for i in range(1, n + 1))
    limit_s = total / speed * 4 + 600
    # the order the player intends to visit (jump: skip every 3rd stop)
    plan = [wrap(start + k * a.dir, n) for k in range(1, n + 1)]
    if scenario == "jump":
        plan = [s for j, s in enumerate(plan) if j % 3 != 1]
    plan_pos, done_at = 0, None
    seen_empty = set()

    while a.now < limit_s:
        a.now += TICK
        if scenario == "jump":
            if plan_pos >= len(plan):
                # finished: stand still a few seconds so time-based rules can settle
                done_at = done_at if done_at is not None else a.now
                if a.now - done_at > 3:
                    break
                a.evaluate(player)
                continue
            goal = P[plan[plan_pos]]
            step_toward(player, goal, speed)
            if dist(player, goal) < 1:
                plan_pos += 1
        else:
            tgt = P[a.index]
            if scenario == "sight":
                # player notices the spot is empty from 40 yd and heads for the following stop
                if dist(player, tgt) <= 40:
                    seen_empty.add(a.index)
                goal = P[wrap(a.index + a.dir, n)] if a.index in seen_empty else tgt
            elif scenario == "mine" and a.index not in mined:
                goal = tgt                            # the node is there: go mine it
            elif scenario == "mine" and (a.sim_goal is not None or a.state == "present"):
                # target already gone, but the panel says a node is here: go mine the one you see
                if a.sim_goal is None or a.sim_goal in mined:
                    near = [i for i in range(1, n + 1) if i not in mined and dist(player, P[i]) <= SOFT_RANGE]
                    a.sim_goal = min(near, key=lambda i: dist(player, P[i])) if near else None
                goal = P[a.sim_goal] if a.sim_goal is not None else P[wrap(a.index + a.dir, n)]
            else:
                goal = P[wrap(a.index + a.dir, n)] if a.reached else tgt
            step_toward(player, goal, speed)
            if scenario == "mine":
                # mine whatever node you are standing on; GM2 records the player's position
                for i in range(1, n + 1):
                    if i not in mined and dist(player, P[i]) <= 4:
                        for j in range(1, n + 1):     # same-spot duplicates are the same node
                            if dist(P[j], P[i]) <= SAME_SPOT:
                                mined.add(j)
                        a.gathered(tuple(player))
                        break
                if len(mined) == n:
                    break
        a.evaluate(player)
        if scenario not in ("jump", "mine") and len(a.advances) - 1 >= n:
            break

    a.player, a.mined = player, mined
    targets = [to for _, to, _ in a.advances]
    if scenario == "jump":
        # the arrow must end up pointing just past where the player ended
        last = plan[-1]
        ok = a.index in (wrap(last + a.dir, n), wrap(last + 2 * a.dir, n), last)
        return ok, f"final target {a.index}, player finished at {last}", a
    if scenario == "mine":
        # every node mined within the time limit
        # automatic rules must never send you back; "mined" follows what you chose to mine
        backwards = [(f, t, r) for f, t, r in a.advances[1:] if r != "mined" and ((t - f) * a.dir) % n > n // 2]
        ok = len(mined) == n and not backwards
        return ok, f"mined {len(mined)}/{n}, backward moves {backwards[:3]}, t={a.now:.0f}s", a
    if scenario == "sight":
        # riding on past empty spots may legitimately skip a stop when you're nearer the one
        # after; require a full lap, no automatic backward moves, and >= 90% of stops targeted
        steps = [((t - f) * a.dir) % n for f, t, _ in a.advances[1:]]
        backwards = [s for s in steps if s > n // 2]
        lap = sum(s for s in steps if s <= n // 2)
        visited = len(set(targets))
        ok = lap >= n and not backwards and visited >= 0.9 * n
        return ok, f"lap progress {lap}/{n}, backward {len(backwards)}, targeted {visited}/{n}, t={a.now:.0f}s", a
    expected = [wrap(start + k * a.dir, n) for k in range(n + 1)]
    got = targets[: len(expected)]
    ok = got == expected
    return ok, f"got {len(got)} targets, first mismatch at " \
               f"{next((k for k, (x, y) in enumerate(zip(got, expected)) if x != y), len(got))}, t={a.now:.0f}s", a


def covers_in_order(got, expected, P):
    """Mining jumps over same-spot duplicates: allow skipping a stop only if it sits on the previous one."""
    gi = 0
    for k, e in enumerate(expected):
        if gi < len(got) and got[gi] == e:
            gi += 1
        elif k > 0 and dist(P[e], P[expected[k - 1]]) <= SAME_SPOT:
            continue
        else:
            return False
    return True


def main():
    angle_test()
    zones = test_tour.load_zones(sys.argv[1])
    counts = {}
    for zone, pts in sorted(zones.items(), key=lambda kv: -len(kv[1])):
        if len(pts) < 4:
            continue
        X = [None] + [p[0] * 1000 for p in pts]
        Y = [None] + [p[1] * 1000 for p in pts]
        order, *_ = test_tour.solve(X, Y)
        P = [None] + [(X[i], Y[i]) for i in order[1:]]
        for scenario in ("mine", "walk", "sight", "detect", "jump"):
            ok, info, a = run(P, scenario)
            assert ok, f"zone {zone} scenario {scenario}: {info}"
            for _, _, reason in a.advances[1:]:
                counts.setdefault(scenario, {}).setdefault(reason, 0)
                counts[scenario][reason] += 1
    print("walking simulation passed on all zones. advance reasons per scenario:")
    for s, c in counts.items():
        print(f"  {s:7} " + ", ".join(f"{k}={v}" for k, v in sorted(c.items())))


if __name__ == "__main__":
    main()
