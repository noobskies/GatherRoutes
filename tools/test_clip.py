"""Line-for-line Python port of the clipping in Minimap.lua (clipSquare, clipCircle,
isRoundAt, drawSegment), checked against brute-force sampling for every minimap shape.
Run: python -I tools/test_clip.py"""
import math, random

SHAPES = {
    "ROUND": (True, True, True, True), "SQUARE": (False, False, False, False),
    "CORNER-TOPLEFT": (True, False, False, False), "CORNER-TOPRIGHT": (False, False, True, False),
    "CORNER-BOTTOMLEFT": (False, True, False, False), "CORNER-BOTTOMRIGHT": (False, False, False, True),
    "SIDE-LEFT": (True, True, False, False), "SIDE-RIGHT": (False, False, True, True),
    "SIDE-TOP": (True, False, True, False), "SIDE-BOTTOM": (False, True, False, True),
    "TRICORNER-TOPLEFT": (True, True, True, False), "TRICORNER-TOPRIGHT": (True, False, True, True),
    "TRICORNER-BOTTOMLEFT": (True, True, False, True), "TRICORNER-BOTTOMRIGHT": (False, True, True, True),
}

ct = [0.0, 1.0]


def lb_edge(p, q):
    if p == 0:
        return q >= 0
    r = q / p
    if p < 0:
        if r > ct[1]: return False
        if r > ct[0]: ct[0] = r
    else:
        if r < ct[0]: return False
        if r < ct[1]: ct[1] = r
    return True


def clip_square(x0, y0, x1, y1):
    dx, dy = x1 - x0, y1 - y0
    ct[0], ct[1] = 0.0, 1.0
    return lb_edge(-dx, x0 + 1) and lb_edge(dx, 1 - x0) and lb_edge(-dy, y0 + 1) and lb_edge(dy, 1 - y0) and ct[0] < ct[1]


def clip_circle(x0, y0, x1, y1, lo, hi):
    dx, dy = x1 - x0, y1 - y0
    a = dx * dx + dy * dy
    if a == 0: return False
    b = 2 * (x0 * dx + y0 * dy)
    c = x0 * x0 + y0 * y0 - 1
    disc = b * b - 4 * a * c
    if disc <= 0: return False
    s = math.sqrt(disc)
    tA, tB = (-b - s) / (2 * a), (-b + s) / (2 * a)
    ct[0] = tA if tA > lo else lo
    ct[1] = tB if tB < hi else hi
    return ct[0] < ct[1]


def is_round_at(shape, x, y):
    i = 1 if x < 0 else 3
    if y >= 0: i += 1
    return shape[i - 1]


def draw_segment(shape, x0, y0, x1, y1):
    out = []
    emit = lambda a, b: out.append((a, b))
    if (x0 > 1 and x1 > 1) or (x0 < -1 and x1 < -1) or (y0 > 1 and y1 > 1) or (y0 < -1 and y1 < -1):
        return out
    if not clip_square(x0, y0, x1, y1):
        return out
    s0, s1 = ct[0], ct[1]
    if not any(shape):
        emit(s0, s1); return out
    if all(shape):
        if clip_circle(x0, y0, x1, y1, s0, s1): emit(ct[0], ct[1])
        return out
    dx, dy = x1 - x0, y1 - y0
    cuts = [s0]
    if dx != 0:
        t = -x0 / dx
        if s0 < t < s1: cuts.append(t)
    if dy != 0:
        t = -y0 / dy
        if s0 < t < s1: cuts.append(t)
    cuts.append(s1)
    if len(cuts) == 4 and cuts[1] > cuts[2]: cuts[1], cuts[2] = cuts[2], cuts[1]
    for k in range(len(cuts) - 1):
        a, b = cuts[k], cuts[k + 1]
        tm = (a + b) / 2
        if is_round_at(shape, x0 + dx * tm, y0 + dy * tm):
            if clip_circle(x0, y0, x1, y1, a, b): emit(ct[0], ct[1])
        else:
            emit(a, b)
    return out


def inside(shape, x, y):
    if abs(x) > 1 or abs(y) > 1: return False
    return (x * x + y * y <= 1) if is_round_at(shape, x, y) else True


def main():
    random.seed(7)
    worst = 0.0
    N = 4000  # samples per segment
    for name, shape in SHAPES.items():
        for _ in range(400):
            x0, y0, x1, y1 = (random.uniform(-2.5, 2.5) for _ in range(4))
            pieces = draw_segment(shape, x0, y0, x1, y1)
            for a, b in pieces:
                assert 0 <= a < b <= 1, (name, a, b)
                # every drawn piece must actually be inside (check its midpoint and ends, slightly inset)
                for t in (a + 1e-6, (a + b) / 2, b - 1e-6):
                    assert inside(shape, x0 + (x1 - x0) * t, y0 + (y1 - y0) * t) or abs(b - a) < 1e-5, (name, t)
            drawn = sum(b - a for a, b in pieces)
            sampled = sum(inside(shape, x0 + (x1 - x0) * (k + .5) / N, y0 + (y1 - y0) * (k + .5) / N) for k in range(N)) / N
            worst = max(worst, abs(drawn - sampled))
    print(f"{len(SHAPES)} shapes x 400 random segments: worst |drawn - sampled| = {worst:.5f} of segment length "
          f"(sampling resolution {1/N:.5f})")
    assert worst < 3 / N, "clipping disagrees with sampling"
    print("OK")


main()
