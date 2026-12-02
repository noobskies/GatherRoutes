"""Line-for-line Python port of Loops.lua, with property tests on the Forever mining data
and optional PNG renders (needs Pillow) for comparing with hand-made routes.
Run: python tools/test_loops.py "<...>/GatherMate2_Data/forever/MiningData.lua" [--png OUTDIR]
(use plain `python`, not -I, if you want the PNGs: Pillow is a user-site package)
"""
import math, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_tour as T  # noqa: E402

EPS, NEAR, MAX_SEEDS, REFINE_MAX, MIN_RING, PRIOR_P = 1e-6, 12, 60, 12, 4, 0.25

# classic zone sizes (yards); Forever-only zones are unknown offline -> assumed
SIZES = {1411: ("Durotar", 5287.5, 3525.0), 1429: ("Elwynn Forest", 3470.8, 2314.6),
         1418: ("Badlands", 2487.5, 1658.3), 1425: ("The Hinterlands", 3850.0, 2566.7),
         1413: ("The Barrens", 10133.3, 6756.2), 1433: ("Redridge Mountains", 2170.8, 1447.9),
         2482: ("Mount Hyjal (size assumed)", 3000.0, 2000.0)}


class Obj(dict):
    __getattr__ = dict.__getitem__
    def __setattr__(self, k, v): self[k] = v
    def __hash__(self): return id(self)
    def __eq__(self, o): return self is o


def dist(a, b):
    return math.hypot(a.X - b.X, a.Y - b.Y)


def seg_dist(p, a, b):
    vx, vy = b.X - a.X, b.Y - a.Y
    wx, wy = p.X - a.X, p.Y - a.Y
    l2 = vx * vx + vy * vy
    t = (wx * vx + wy * vy) / l2 if l2 > 0 else 0
    t = min(1, max(0, t))
    return math.hypot(wx - t * vx, wy - t * vy)


def finish_stop(s):
    n = len(s.members)
    sx = sy = fx = fy = 0.0
    miss, counts, sid = 1.0, {}, None
    for m in s.members:
        sx, sy, fx, fy = sx + m.X, sy + m.Y, fx + m.x, fy + m.y
        miss *= 1 - m.get("p", PRIOR_P)
        counts[m.nodeID] = counts.get(m.nodeID, 0) + 1
        if sid is None or m.coord < sid:
            sid = m.coord
    s.X, s.Y, s.x, s.y = sx / n, sy / n, fx / n, fy / n
    s.v, s.id = 1 - miss, sid
    s.nodeID = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))[0][0]
    return s


def merge_stops(points, merge):
    stops, grid = [], {}
    for pt in points:
        cx, cy = math.floor(pt.X / merge), math.floor(pt.Y / merge)
        best, best_d = None, None
        for gx in (cx - 1, cx, cx + 1):
            for gy in (cy - 1, cy, cy + 1):
                for s in grid.get((gx, gy), ()):
                    d = (s.X - pt.X) ** 2 + (s.Y - pt.Y) ** 2
                    if d <= merge * merge and (best_d is None or d < best_d):
                        best, best_d = s, d
        if best is not None:
            m = len(best.members)
            best.members.append(pt)
            best.X, best.Y = (best.X * m + pt.X) / (m + 1), (best.Y * m + pt.Y) / (m + 1)
        else:
            s = Obj(X=pt.X, Y=pt.Y, members=[pt])
            stops.append(s)
            grid.setdefault((cx, cy), []).append(s)
    for s in stops:
        finish_stop(s)
    return stops


def grow(stops, seed, opts):
    n = len(stops)
    ring, in_ring = [seed], {seed}
    near = [dist(stops[i], stops[seed]) for i in range(n)]
    L, V, best = 0.0, stops[seed].v, None
    while True:
        cand = sorted((i for i in range(n) if i not in in_ring), key=lambda i: near[i])[:NEAR]
        if not cand:
            break
        m = len(ring)
        bc = bpos = bcost = bscore = None
        for c in cand:
            sc = stops[c]
            if m == 1:
                cost, pos = 2 * dist(stops[ring[0]], sc), 1
            else:
                cost = pos = None
                for j in range(m):
                    a, b = stops[ring[j]], stops[ring[(j + 1) % m]]
                    d = dist(a, sc) + dist(sc, b) - dist(a, b)
                    if cost is None or d < cost:
                        cost, pos = d, j + 1
            score = cost / max(sc.v, 0.01)
            if bscore is None or score < bscore:
                bc, bpos, bcost, bscore = c, pos, cost, score
        if L + bcost > opts["lmax"]:
            break
        ring.insert(bpos, bc)
        in_ring.add(bc)
        L, V = L + bcost, V + stops[bc].v
        for i in range(n):
            if i not in in_ring:
                near[i] = min(near[i], dist(stops[i], stops[bc]))
        if L >= opts["lmin"]:
            s = V / L
            if best is None or s > best["score"]:
                best = {"score": s, "ring": list(ring), "L": L}
    return best


def evaluate(c, opts):
    ring, m = c["stops"], len(c["stops"])
    L = sum(dist(ring[j], ring[(j + 1) % m]) for j in range(m))
    V = sum(s.v for s in ring)
    detour = 0.0
    for pk in c["pickups"]:
        V += pk["stop"].v
        detour += pk["stop"].v * 2 * pk["detour"]
    c["length"], c["value"] = L, V
    c["seconds"] = (L + detour) / opts["speed"] + V * opts["gather"]
    c["rate"] = V / c["seconds"] * 60 if c["seconds"] > 0 else 0
    return c


def assign_pickups(c, all_stops, opts):
    ring, m = c["stops"], len(c["stops"])
    on = set(id(s) for s in ring)
    c["pickups"] = []
    for s in all_stops:
        if id(s) not in on and m >= 2:
            best_d = best_j = None
            for j in range(m):
                d = seg_dist(s, ring[j], ring[(j + 1) % m])
                if best_d is None or d < best_d:
                    best_d, best_j = d, j
            if best_d <= opts["corridor"]:
                c["pickups"].append({"stop": s, "detour": best_d, "seg": best_j})
    return c


def refine(stops, ring_idx, opts, keep_all=False):
    X = [None] + [stops[i].X for i in ring_idx]
    Y = [None] + [stops[i].Y for i in ring_idx]
    if len(ring_idx) <= 3:
        order = [None] + list(range(1, len(ring_idx) + 1))
    else:
        order, *_ = T.solve(X, Y)
    ring = [stops[ring_idx[o - 1]] for o in order[1:]]
    before = None
    if not keep_all:
        before = evaluate({"stops": list(ring), "pickups": []}, opts)["rate"]
        demoted = []  # [stop, a, b, dd]
        changed = True
        while changed and len(ring) > MIN_RING:
            changed = False
            m = len(ring)
            for j in range(m):
                a, b, c = ring[j - 1], ring[j], ring[(j + 1) % m]
                dd = seg_dist(b, a, c)
                if dd <= opts["corridor"]:
                    cost, ok = 2 * b.v * dd, True
                    for k in demoted:
                        if (k[1] is a and k[2] is b) or (k[1] is b and k[2] is c):
                            nd = seg_dist(k[0], a, c)
                            if nd > opts["corridor"]:
                                ok = False
                                break
                            cost += 2 * k[0].v * (nd - k[3])
                    save = dist(a, b) + dist(b, c) - dist(a, c)
                    if ok and save > cost + EPS:
                        for k in demoted:
                            if (k[1] is a and k[2] is b) or (k[1] is b and k[2] is c):
                                k[1], k[2], k[3] = a, c, seg_dist(k[0], a, c)
                        demoted.append([b, a, c, dd])
                        ring.pop(j)
                        changed = True
                        break
    cand = {"stops": ring, "pickups": []}
    if not keep_all:
        assign_pickups(cand, stops, opts)
    evaluate(cand, opts)
    cand["rate_before_smoothing"] = before
    return cand


def stop_set(c):
    return {id(s) for s in c["stops"]} | {id(pk["stop"]) for pk in c["pickups"]}


def overlap(a, b):
    sa, sb = stop_set(a), stop_set(b)
    small = min(len(sa), len(sb))
    return len(sa & sb) / small if small else 0


def ring_overlap(ra, rb):
    small = min(len(ra), len(rb))
    return len(set(ra) & set(rb)) / small if small else 0


def plan(stops, opts):
    n = len(stops)
    if n < MIN_RING:
        return []
    step = max(1, n // MAX_SEEDS)
    snaps = [b for b in (grow(stops, s, opts) for s in range(0, n, step)) if b]
    snaps.sort(key=lambda b: -b["score"])
    refined, taken = [], []
    for sn in snaps:
        if len(refined) >= REFINE_MAX:
            break
        if all(ring_overlap(sn["ring"], r) <= 0.6 for r in taken):
            taken.append(sn["ring"])
            refined.append(refine(stops, sn["ring"], opts))
    refined.sort(key=lambda c: -c["rate"])
    chosen = []
    for c in refined:
        if len(c["stops"]) >= MIN_RING and all(overlap(c, o) <= opts["overlap"] for o in chosen):
            chosen.append(c)
        if len(chosen) >= opts["count"]:
            break
    return chosen


def whole_zone(stops, opts):
    return refine(stops, list(range(len(stops))), opts, keep_all=True)


def make_opts(minutes, speed=11.2):
    lo, hi = minutes
    return {"lmin": lo * 60 * speed, "lmax": hi * 60 * speed, "speed": speed, "gather": 5.0,
            "corridor": 35.0, "count": 3, "overlap": 0.25}


LENGTHS = {"short": (3, 5), "medium": (6, 10), "long": (10, 16)}


def zone_points(zones, zone, pfn=None):
    _, w, h = SIZES[zone]
    pts = []
    for x, y, nid in zones[zone]:
        o = Obj(X=x * w, Y=y * h, x=x, y=y, coord=T_encode(x, y), nodeID=nid)
        if pfn:
            o.p = pfn(x, y)
        pts.append(o)
    return pts


def T_encode(x, y):
    return math.floor(x * 10000 + 0.5) * 1000000 + math.floor(y * 10000 + 0.5) * 100


def render(path, zone, stops, cands, whole):
    try:
        from PIL import Image, ImageDraw
    except ImportError:
        return False
    name, w, h = SIZES[zone]
    W = 600
    H = int(W * h / w)
    colors = [(194, 65, 12), (29, 111, 184), (47, 138, 76)]

    def panel(loops, grey):
        im = Image.new("RGB", (W, H), (236, 228, 207))
        d = ImageDraw.Draw(im)
        sx = lambda s: (s.x * W, s.y * H)
        for k, c in enumerate(loops):
            col = (140, 132, 115) if grey else colors[k % 3]
            pts = [sx(s) for s in c["stops"] + c["stops"][:1]]
            d.line(pts, fill=col, width=2 if grey else 3)
            for pk in c["pickups"]:
                x, y = sx(pk["stop"])
                d.rectangle((x - 3, y - 3, x + 3, y + 3), outline=col)
        for s in stops:
            x, y = sx(s)
            d.ellipse((x - 2, y - 2, x + 2, y + 2), fill=(70, 64, 52))
        return im
    a, b = panel([whole], True), panel(cands, False)
    out = Image.new("RGB", (W * 2 + 10, H), (40, 40, 40))
    out.paste(a, (0, 0))
    out.paste(b, (W + 10, 0))
    out.save(path)
    return True


def main():
    data = sys.argv[1]
    png_dir = sys.argv[sys.argv.index("--png") + 1] if "--png" in sys.argv else None
    zones = T.load_zones(data)
    print(f"{'zone':26} {'len':6} {'whole: stops yd rate':>24} | loops: ring+side stops, yd, ores/min")
    for zone in (1411, 1429, 1418, 1425, 1413, 2482):
        name = SIZES[zone][0]
        stops = merge_stops(zone_points(zones, zone), 25)
        assert sum(len(s.members) for s in stops) == len(zones[zone])
        for length, minutes in LENGTHS.items():
            opts = make_opts(minutes)
            whole = evaluate(whole_zone(stops, opts), opts)
            cands = plan(stops, opts)
            for i, c in enumerate(cands):
                # side nodes really are within the corridor; ring is a valid loop
                assert all(pk["detour"] <= opts["corridor"] + 1e-9 for pk in c["pickups"])
                assert len(c["stops"]) >= MIN_RING
                assert c["length"] <= opts["lmax"] + 1e-6, (name, length, c["length"])
                # straightening never made the loop worse
                assert c["rate"] >= c["rate_before_smoothing"] - 1e-9
                for o in cands[:i]:
                    assert overlap(c, o) <= opts["overlap"] + 1e-9
            if cands:
                assert cands[0]["rate"] >= whole["rate"] - 1e-9, (name, length)
            desc = "; ".join(f"{len(c['stops'])}+{len(c['pickups'])} {c['length']:.0f}yd {c['rate']:.2f}" for c in cands)
            print(f"{name:26} {length:6} {len(stops):>5} {whole['length']:>7.0f} {whole['rate']:>6.2f}/min | {desc}")
            if png_dir and length == "medium":
                render(os.path.join(png_dir, f"loops_{zone}_{length}.png"), zone, stops, cands, whole)

    # learning: make one area mostly empty and check the best loop moves away from it
    zone = 1411
    opts = make_opts(LENGTHS["medium"])
    base = plan(merge_stops(zone_points(zones, zone), 25), opts)[0]
    bx = sum(s.x for s in base["stops"]) / len(base["stops"])
    by = sum(s.y for s in base["stops"]) / len(base["stops"])
    dead = lambda x, y: 0.03 if math.hypot(x - bx, y - by) < 0.12 else 0.25
    moved = plan(merge_stops(zone_points(zones, zone, dead), 25), opts)[0]
    inside = sum(1 for s in moved["stops"] if math.hypot(s.x - bx, s.y - by) < 0.12) / len(moved["stops"])
    print(f"learning: best loop centred ({bx:.2f},{by:.2f}); after marking that area mostly empty, "
          f"{inside:.0%} of the new best loop's stops are still there")
    assert inside < 0.3
    print("OK")


if __name__ == "__main__":
    main()
