#!/usr/bin/env python3
"""Numeric audit of the mobile boards against fixture renders of the app.

    board-audit.py --boards /tmp/mob-boards --dom <dir from board-audit-dom.py> --renders <dir from board-audit-render.sh> \
                   --out report.md [--json report.json] [--board Name ...]

For every board in board-audit-map.json it finds the render (the best of its candidate screens), brings both to 2 px per
point and reports, in points:
  * the overall difference: mean luma difference of 4 pt blocks (status bar masked), and the three most different cells;
  * every box the board's CSS draws (fill, border or radius: composer, sidebar, cards, rows, pills): where its four edges
    are in the board (the CSS rect) against where the render's are (strongest luma edge near it, median across the box),
    and its corner radius (fitted on both);
  * text lines: the board's ink bands against the render's, matched by position within each pane (title, rows, composer);
  * row pitch: the largest difference in spacing between neighbouring lines.
Boards rank worst first by score = 1.5 * diff% + mean of the five largest mismatches (pt, capped at 40).
"""
import argparse, glob, json, math, os, re, sys
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
PX = 2  # board pixels per point

LANES = {"thread": "thread", "nav": "nav", "pane": "pane", "settings": "settings"}


def load_luma(path, size=None):
    im = Image.open(path)
    if im.mode in ("RGBA", "LA"):
        bg = Image.new("RGB", im.size, (255, 255, 255)); bg.paste(im, mask=im.split()[-1]); im = bg
    im = im.convert("RGB")
    if size and im.size != size:
        im = im.resize(size, Image.LANCZOS)
    return np.asarray(im.convert("L"), dtype=np.float32)


# ---------------------------------------------------------------- edges
def _peaks(profile, thr):
    g = np.zeros_like(profile)
    g[1:-1] = profile[2:] - profile[:-2]
    a = np.abs(g)
    out = []
    for i in range(1, len(a) - 1):
        if a[i] >= thr and a[i] >= a[i - 1] and a[i] > a[i + 1]:
            d = a[i - 1] - 2 * a[i] + a[i + 1]
            off = 0.0 if d == 0 else 0.5 * (a[i - 1] - a[i + 1]) / d
            out.append((i + off, a[i], np.sign(g[i])))
    return out


def edge_profile(L, side, box, margin):
    """1-D luma profile across an edge of box (x,y,w,h in px), median along the middle half of the box."""
    H, W = L.shape
    x, y, w, h = box
    if side in ("top", "bottom"):
        ye = y if side == "top" else y + h
        c0, c1 = int(x + w * 0.25), int(x + w * 0.75)
        r0, r1 = int(ye - margin), int(ye + margin)
        if c1 - c0 < 4 or r1 <= 0 or r0 >= H: return None
        c0, c1 = max(c0, 0), min(c1, W); r0c, r1c = max(r0, 0), min(r1, H)
        prof = np.median(L[r0c:r1c, c0:c1], axis=1)
        return r0c, prof
    xe = x if side == "left" else x + w
    r0, r1 = int(y + h * 0.25), int(y + h * 0.75)
    c0, c1 = int(xe - margin), int(xe + margin)
    if r1 - r0 < 4 or c1 <= 0 or c0 >= W: return None
    r0, r1 = max(r0, 0), min(r1, H); c0c, c1c = max(c0, 0), min(c1, W)
    prof = np.median(L[r0:r1, c0c:c1c], axis=0)
    return c0c, prof


def find_edge(L, side, box, near, margin, thr, sign=None):
    """Position (px) of the strongest edge nearest `near` along the box side, or None."""
    ep = edge_profile(L, side, box, margin)
    if ep is None: return None
    start, prof = ep
    best = None
    for pos, strength, sg in _peaks(prof, thr):
        if sign is not None and sg != sign: continue
        p = start + pos
        score = abs(p - near) - 0.15 * strength
        if best is None or score < best[0]: best = (score, p, strength, sg)
    return None if best is None else (best[1], best[2], best[3])


def fit_radius(L, box, max_r_px=80):
    """Corner radius (px) of a box from its top-left corner, by fitting a circle; None when the contrast is too low."""
    H, W = L.shape
    x, y, w, h = [int(round(v)) for v in box]
    if w < 20 or h < 20: return None
    ym = y + h // 2
    if not (4 <= x - 8 and x + 12 < W and ym < H and y >= 0): return None
    out_c = float(np.median(L[ym - 2:ym + 3, max(x - 6, 0):x - 2])) if x > 6 else None
    in_c = float(np.median(L[ym - 2:ym + 3, x + 6:x + 10]))
    if out_c is None or abs(in_c - out_c) < 8: return None
    mid = (out_c + in_c) / 2.0; sgn = 1.0 if in_c > out_c else -1.0
    def boundary(row):
        seg = L[row, max(x - 14, 0):min(x + max_r_px + 14, W)]
        base = max(x - 14, 0)
        for i in range(len(seg) - 1):
            if (seg[i] - mid) * sgn <= 0 < (seg[i + 1] - mid) * sgn:
                f = (mid - seg[i]) / (seg[i + 1] - seg[i]) if seg[i + 1] != seg[i] else 0
                return base + i + f
        return None
    x0 = boundary(ym)
    if x0 is None: return None
    # the top edge row
    col = L[max(y - 10, 0):y + 10, min(x + w // 2, W - 1)]
    top = None
    yb = max(y - 10, 0)
    for i in range(len(col) - 1):
        if (col[i] - mid) * sgn <= 0 < (col[i + 1] - mid) * sgn: top = yb + i + 0.5; break
    if top is None: return None
    pts = []
    for d in range(1, max_r_px):
        row = int(round(top + d))
        if row >= H: break
        b = boundary(row)
        if b is None: continue
        pts.append((d, b - x0))
        if b - x0 <= 0.3 and d > 4: break
    if len(pts) < 4: return None
    best = None
    for r in np.arange(0, max_r_px, 0.5):
        err = 0.0
        for d, off in pts:
            pred = r - math.sqrt(max(r * r - (r - d) ** 2, 0)) if d < r else 0.0
            err += (off - pred) ** 2
        if best is None or err < best[0]: best = (err, r)
    return best[1]


# ---------------------------------------------------------------- text bands
def text_bands(L, x0, x1, y0, y1):
    """Ink bands (y0, y1, x0, x1) in px inside a strip, ignoring rule-like rows."""
    sub = L[y0:y1, x0:x1]
    if sub.size == 0: return []
    bg = np.median(sub, axis=1, keepdims=True)
    ink = np.abs(sub - bg) > 40
    counts = ink.sum(axis=1)
    width = x1 - x0
    rows = (counts >= 3) & (counts < 0.6 * width)
    bands, i, n = [], 0, len(rows)
    while i < n:
        if rows[i]:
            j = i
            while j + 1 < n and (rows[j + 1] or (j + 2 < n and rows[j + 2])): j += 1
            cols = np.where(ink[i:j + 1].any(axis=0))[0]
            if j - i + 1 >= 6 and len(cols): bands.append((y0 + i, y0 + j + 1, x0 + int(cols[0]), x0 + int(cols[-1]) + 1))
            i = j + 1
        else:
            i += 1
    return bands


def match_bands(bb, rb, limit=40.0):
    """DP alignment of band lists by vertical centre; returns [(bi, ri)] matched pairs."""
    n, m = len(bb), len(rb)
    skip = 14.0
    cost = np.zeros((n + 1, m + 1)); back = np.zeros((n + 1, m + 1), dtype=int)
    for i in range(1, n + 1): cost[i, 0] = i * skip; back[i, 0] = 1
    for j in range(1, m + 1): cost[0, j] = j * skip; back[0, j] = 2
    cy = lambda b: (b[0] + b[1]) / 2 / PX
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d = abs(cy(bb[i - 1]) - cy(rb[j - 1]))
            opts = [(cost[i - 1, j] + skip, 1), (cost[i, j - 1] + skip, 2)]
            if d <= limit: opts.append((cost[i - 1, j - 1] + d + 0.5 * abs((bb[i - 1][1] - bb[i - 1][0]) - (rb[j - 1][1] - rb[j - 1][0])) / PX, 0))
            c, b = min(opts); cost[i, j] = c; back[i, j] = b
    i, j, pairs = n, m, []
    while i > 0 or j > 0:
        b = back[i, j]
        if b == 0: pairs.append((i - 1, j - 1)); i -= 1; j -= 1
        elif b == 1: i -= 1
        else: j -= 1
    return pairs[::-1]


# ---------------------------------------------------------------- one board
def short(cls, tag):
    c = (cls or "").strip().split()
    return ".".join(c[:2]) if c else tag.lower()


def audit_board(name, board_png, dom, render_png, geom):
    Lb = load_luma(board_png)
    Hb, Wb = Lb.shape
    ptw, pth = Wb / PX, Hb / PX
    ri = Image.open(render_png)
    aspect_off = abs((ri.size[0] / ri.size[1]) / (Wb / Hb) - 1)
    Lr = load_luma(render_png, (Wb, Hb))
    res = {"board": name, "render": os.path.basename(render_png), "size_pt": [ptw, pth], "render_px": list(ri.size),
           "aspect_off": aspect_off, "items": []}
    sb = geom.get("mask_top", 0) * PX
    # overall difference on 4 pt blocks
    blk = 4 * PX
    hh, ww = (Hb // blk) * blk, (Wb // blk) * blk
    d = np.abs(Lb[:hh, :ww] - Lr[:hh, :ww]).reshape(hh // blk, blk, ww // blk, blk).mean(axis=(1, 3))
    d[: int(sb // blk), :] = 0
    valid = d.copy()
    cnt = d.size - int(sb // blk) * d.shape[1]
    res["diff_pct"] = float(d.sum() / max(cnt, 1) / 255 * 100)
    cells = []
    gr, gc = (8, 4) if ptw < 700 else (6, 6)
    ch, cw = d.shape[0] // gr, d.shape[1] // gc
    for r in range(gr):
        for c in range(gc):
            v = d[r * ch:(r + 1) * ch, c * cw:(c + 1) * cw]
            cells.append((float(v.mean() / 255 * 100), [c * cw * 4, r * ch * 4, cw * 4, ch * 4]))
    cells.sort(key=lambda t: -t[0])
    res["regions"] = [{"pct": round(p, 1), "rect_pt": rc} for p, rc in cells[:3]]

    mism = []  # (magnitude pt, text)
    texts = [i for i in dom["items"] if i["k"] == "text"]
    boxes = [i for i in dom["items"] if i["k"] == "box"]

    # ---- boxes (CSS rect vs render)
    box_rows = []
    for b in boxes:
        x, y, w, h = b["r"]
        if w >= ptw * 0.97 and h >= pth * 0.97: continue
        if w < 24 or h < 24: continue
        if y + h <= geom.get("mask_top", 0) or y >= pth - geom.get("mask_bottom", 0): continue
        px = (x * PX, y * PX, w * PX, h * PX)
        sides = {}
        for side in ("top", "bottom", "left", "right"):
            exp = {"top": px[1], "bottom": px[1] + px[3], "left": px[0], "right": px[0] + px[2]}[side]
            eb = find_edge(Lb, side, px, exp, 6, 3.0)
            if eb is None or abs(eb[0] - exp) > 4: continue
            er = find_edge(Lr, side, px, eb[0], 40 * PX // 2 * 2, max(3.0, eb[1] * 0.4), sign=eb[2])
            sides[side] = {"board": eb[0] / PX, "render": None if er is None else er[0] / PX,
                           "d": None if er is None else (er[0] - eb[0]) / PX, "strength": float(eb[1])}
        if not sides: continue
        row = {"cls": short(b["cls"], b["tag"]), "css": b["r"], "css_radius": b["rad"], "sides": sides}
        if b["rad"] >= 6:
            rb_, rr_ = fit_radius(Lb, px), fit_radius(Lr, tuple(sides_px(px, sides)))
            if rb_ is not None: row["radius_board"] = rb_ / PX
            if rr_ is not None: row["radius_render"] = rr_ / PX
        box_rows.append(row)
    res["boxes"] = box_rows
    for row in box_rows:
        s = row["sides"]
        dv = {k: v["d"] for k, v in s.items()}
        missing = [k for k, v in dv.items() if v is None]
        known = {k: v for k, v in dv.items() if v is not None}
        label = f"{row['cls']} {row['css'][2]:.0f}x{row['css'][3]:.0f} at ({row['css'][0]:.0f},{row['css'][1]:.0f})"
        if len(missing) >= 3:
            mism.append((30.0, f"{label}: not in the render ({'/'.join(missing)} edge not found)")); continue
        parts = []
        mag = 0.0
        t, bt, l, r = known.get("top"), known.get("bottom"), known.get("left"), known.get("right")
        if t is not None and bt is not None:
            hd = bt - t
            if abs(hd) >= 2: parts.append(f"{'taller' if hd > 0 else 'shorter'} by {abs(hd):.0f}pt ({row['css'][3]:.0f}->{row['css'][3] + hd:.0f})"); mag = max(mag, abs(hd))
            if abs(t) >= 2 and abs(hd) < 2: parts.append(f"{abs(t):.0f}pt {'lower' if t > 0 else 'higher'}"); mag = max(mag, abs(t))
            elif abs(t) >= 2: parts.append(f"top {abs(t):.0f}pt {'lower' if t > 0 else 'higher'}"); mag = max(mag, abs(t))
        else:
            for k, v in known.items():
                if k in ("top", "bottom") and abs(v) >= 2: parts.append(f"{k} edge {abs(v):.0f}pt {'lower' if v > 0 else 'higher'}"); mag = max(mag, abs(v))
        if l is not None and r is not None:
            wd = r - l
            if abs(wd) >= 2: parts.append(f"{'wider' if wd > 0 else 'narrower'} by {abs(wd):.0f}pt ({row['css'][2]:.0f}->{row['css'][2] + wd:.0f})"); mag = max(mag, abs(wd))
            if abs(l) >= 2: parts.append(f"left {abs(l):.0f}pt {'right' if l > 0 else 'left'}"); mag = max(mag, abs(l))
        else:
            for k, v in known.items():
                if k in ("left", "right") and abs(v) >= 2: parts.append(f"{k} edge {abs(v):.0f}pt {'right' if v > 0 else 'left'}"); mag = max(mag, abs(v))
        rb_, rr_ = row.get("radius_board"), row.get("radius_render")
        if rb_ is not None and rr_ is not None and abs(rb_ - rr_) >= 3:
            parts.append(f"corner radius {rr_:.0f} vs {rb_:.0f}"); mag = max(mag, abs(rb_ - rr_))
        if parts and mag >= 2: mism.append((mag, f"{label}: " + ", ".join(parts)))

    # ---- text bands per pane
    pane_edges = {0.0, ptw}
    for b in boxes:
        x, y, w, h = b["r"]
        if h >= pth * 0.7 and w < ptw * 0.9 and w >= 60:
            pane_edges.update([round(x), round(x + w)])
    edges = sorted(pane_edges)
    merged = [edges[0]]
    for e in edges[1:]:
        if e - merged[-1] >= 80: merged.append(e)
    if merged[-1] != ptw: merged[-1] = ptw
    strips = list(zip(merged[:-1], merged[1:]))
    text_rows = []
    y_top, y_bot = int(geom.get("mask_top", 0) * PX), Hb - int(geom.get("mask_bottom", 0) * PX)
    for (sx0, sx1) in strips:
        xa, xb = int((sx0 + 6) * PX), int((sx1 - 6) * PX)
        bb = text_bands(Lb, xa, xb, y_top, y_bot)
        rb = text_bands(Lr, xa, xb, y_top, y_bot)
        pairs = match_bands(bb, rb)
        pane = f"x{sx0:.0f}-{sx1:.0f}"
        res.setdefault("unmatched", []).append({"pane": pane, "board_bands": len(bb), "render_bands": len(rb), "matched": len(pairs)})
        def name_of(b):
            cy = (b[0] + b[1]) / 2 / PX; cx0 = b[2] / PX
            best = None
            for t in texts:
                tx, ty, tw, th = t["r"]
                if ty - 3 <= cy <= ty + th + 3 and tx - 6 <= cx0 <= tx + tw + 6:
                    dist = abs(ty + th / 2 - cy)
                    if best is None or dist < best[0]: best = (dist, t)
            if not best: return "text"
            t = best[1]
            return f"\"{t['t'][:22]}\" ({short(t['cls'], t['tag'])}, {t['fs']:.0f}px)"
        for k, (bi, ri_) in enumerate(pairs):
            b, r = bb[bi], rb[ri_]
            text_rows.append({"pane": pane, "name": name_of(b), "board_y": (b[0] + b[1]) / 2 / PX, "dy": ((r[0] + r[1]) - (b[0] + b[1])) / 2 / PX,
                              "dx0": (r[2] - b[2]) / PX, "h_board": (b[1] - b[0]) / PX, "h_render": (r[1] - r[0]) / PX,
                              "first": k == 0 and b[0] / PX < y_top / PX + 120, "last": k == len(pairs) - 1 and b[1] / PX > pth - 140})
        # row pitch
        worst = None
        for (b1, r1), (b2, r2) in zip(pairs, pairs[1:]):
            pb = (bb[b2][0] + bb[b2][1] - bb[b1][0] - bb[b1][1]) / 2 / PX
            pr = (rb[r2][0] + rb[r2][1] - rb[r1][0] - rb[r1][1]) / 2 / PX
            if pb < 12: continue
            diff = pr - pb
            if worst is None or abs(diff) > abs(worst[0]): worst = (diff, pb, pr, name_of(bb[b1]), name_of(bb[b2]))
        if worst and abs(worst[0]) >= 2:
            mism.append((abs(worst[0]), f"line pitch in {pane}: {worst[3]} -> {worst[4]} is {worst[2]:.0f}pt in the render vs {worst[1]:.0f}pt"))
    res["text"] = text_rows
    for tr in text_rows:
        role = "header title" if tr["first"] else ("composer/footer text" if tr["last"] else "text")
        if (tr["first"] or tr["last"]) and abs(tr["dy"]) >= 2:
            mism.append((abs(tr["dy"]), f"{role} {tr['name']} {abs(tr['dy']):.0f}pt {'lower' if tr['dy'] > 0 else 'higher'}"))
        if abs(tr["dx0"]) >= 3 and (tr["first"] or tr["last"] or abs(tr["dx0"]) >= 6):
            mism.append((abs(tr["dx0"]), f"{role} {tr['name']} starts {abs(tr['dx0']):.0f}pt {'right' if tr['dx0'] > 0 else 'left'} (padding)"))
        if abs(tr["h_render"] - tr["h_board"]) >= 3 and tr["h_board"] > 5:
            mism.append((abs(tr["h_render"] - tr["h_board"]) * 1.5, f"{role} {tr['name']} ink {tr['h_render']:.0f}pt tall vs {tr['h_board']:.0f}pt (type size)"))
    # whole-content offset per pane (median dy of matched lines)
    for (sx0, sx1) in strips:
        pane = f"x{sx0:.0f}-{sx1:.0f}"
        dys = [t["dy"] for t in text_rows if t["pane"] == pane]
        if len(dys) >= 4:
            med = float(np.median(dys))
            if abs(med) >= 3 and sum(abs(v - med) < 2 for v in dys) >= 0.6 * len(dys):
                mism.append((abs(med), f"all text in {pane} sits {abs(med):.0f}pt {'lower' if med > 0 else 'higher'} ({len(dys)} lines)"))
    mism.sort(key=lambda t: -t[0])
    # drop near duplicates (same sentence head)
    seen, uniq = set(), []
    for m in mism:
        key = re.sub(r"[0-9.]+", "#", m[1])[:60]
        if key in seen: continue
        seen.add(key); uniq.append(m)
    res["mismatches"] = [{"mag": round(m, 1), "text": t} for m, t in uniq]
    top5 = [min(m, 40) for m, _ in uniq[:5]]
    res["score"] = 1.5 * res["diff_pct"] + (sum(top5) / 5 if top5 else 0)
    return res


def sides_px(px, sides):
    """The box as the render draws it (edges moved by their measured offsets), in px."""
    x, y, w, h = px
    l = x + (sides.get("left", {}).get("d") or 0) * PX
    r = x + w + (sides.get("right", {}).get("d") or 0) * PX
    t = y + (sides.get("top", {}).get("d") or 0) * PX
    b = y + h + (sides.get("bottom", {}).get("d") or 0) * PX
    return (l, t, r - l, b - t)


GEOM = {
    "iphone": {"mask_top": 54, "mask_bottom": 34},
    "ipad": {"mask_top": 24, "mask_bottom": 0}, "ipad-portrait": {"mask_top": 24, "mask_bottom": 0}, "ipad-portrait-sidebar": {"mask_top": 24, "mask_bottom": 0},
    "duo-closed": {"mask_top": 0, "mask_bottom": 0}, "duo-open": {"mask_top": 0, "mask_bottom": 0}, "duo-book": {"mask_top": 0, "mask_bottom": 0}, "duo-laptop": {"mask_top": 0, "mask_bottom": 0},
}


def find_render(renders, pose, screen):
    pats = glob.glob(os.path.join(renders, pose, f"{screen}-audit-light*.png"))
    return pats[0] if pats else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--boards", required=True); ap.add_argument("--dom", required=True); ap.add_argument("--renders", required=True)
    ap.add_argument("--out", required=True); ap.add_argument("--json"); ap.add_argument("--board", nargs="*")
    ap.add_argument("--map", default=os.path.join(HERE, "board-audit-map.json"))
    a = ap.parse_args()
    m = json.load(open(a.map))
    results, missing = [], []
    for name, (pose, cands, lane) in m["boards"].items():
        if a.board and name not in a.board: continue
        board_png = os.path.join(a.boards, name + "@2x.png")
        domp = os.path.join(a.dom, name + ".json")
        if not os.path.exists(domp): missing.append((name, "no DOM probe")); continue
        dom = json.load(open(domp))
        best = None
        for c in cands.split():
            rp = find_render(a.renders, pose, c)
            if not rp: continue
            try:
                r = audit_board(name, board_png, dom, rp, GEOM[pose])
            except Exception as e:  # keep going: one bad board must not stop the audit
                print("ERROR", name, c, repr(e), file=sys.stderr); continue
            r["screen"] = c; r["pose"] = pose; r["lane"] = lane.split(":")[1]; r["tried"] = cands
            if best is None or r["score"] < best["score"]: best = r
        if best is None: missing.append((name, f"no render of {cands} ({pose})")); continue
        results.append(best)
        print(f"{name:28s} {best['screen']:26s} diff {best['diff_pct']:5.1f}%  score {best['score']:5.1f}", flush=True)
    results.sort(key=lambda r: -r["score"])
    if a.json: json.dump({"results": results, "missing": missing}, open(a.json, "w"), indent=1, default=float)
    write_report(a.out, results, missing, m)


def write_report(path, results, missing, m):
    L = ["# Mobile board audit (light)", "",
         "Boards ranked worst first. Score = 1.5 x overall diff % + mean of the five largest mismatches (pt, each capped at 40). All offsets are points; "
         "`+`/lower/right/taller means the **app is larger/lower** than the board. Truth is the board HTML's CSS box and text rects (headless Chrome); "
         "the render is the fixture screen at the board's device size, measured at its strongest luma edge / ink band near the CSS position. "
         "Caveat: fixtures can hold different content than the board's mock, so a lone large offset on a line may be content, not layout; "
         "the repeated ones (header, composer, rows, panes) are layout.", ""]
    skipped = m["system"]
    L += [f"Not compared: {len(skipped)} system-drawn boards ({', '.join(f'{k}' for k in skipped)}), "
          f"{len(m['skipped'])} others ({', '.join(f'{k} ({v})' for k, v in m['skipped'].items())}).", ""]
    if missing:
        L += [f"No render or DOM for {len(missing)} boards: " + "; ".join(f"{n} ({why})" for n, why in missing), ""]
    byl = {}
    for r in results: byl.setdefault(r["lane"], []).append(r)
    L += ["## Per lane (mean score, boards)", ""]
    for lane, rs in sorted(byl.items(), key=lambda kv: -sum(x["score"] for x in kv[1]) / len(kv[1])):
        L.append(f"- **{lane}**: {sum(x['score'] for x in rs) / len(rs):.1f} mean over {len(rs)} boards; worst {max(rs, key=lambda x: x['score'])['board']}")
    L += ["", "## Boards, worst first", ""]
    for i, r in enumerate(results, 1):
        L.append(f"### {i}. {r['board']} — lane **{r['lane']}** — score {r['score']:.1f}, diff {r['diff_pct']:.1f}%")
        L.append(f"render `{r['pose']}/{r['screen']}` {r['render_px'][0]}x{r['render_px'][1]}px"
                 + (f" (aspect off {r['aspect_off'] * 100:.1f}%)" if r["aspect_off"] > 0.01 else "")
                 + ("; tried " + r["tried"] if len(r["tried"].split()) > 1 else ""))
        for mm in r["mismatches"][:3]: L.append(f"- {mm['mag']:.0f}pt: {mm['text']}")
        if not r["mismatches"]: L.append("- no layout offset of 2pt or more found")
        L.append("- most different areas (pt rect x,y,w,h): " + "; ".join(f"{g['pct']}% at {tuple(int(v) for v in g['rect_pt'])}" for g in r["regions"]))
        L.append("")
    open(path, "w").write("\n".join(L))


if __name__ == "__main__":
    main()
