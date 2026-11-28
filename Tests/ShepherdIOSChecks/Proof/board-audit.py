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
  * text: every string Vision reads in the board and in the render (same reader, so no ink-vs-line-box error), matched by
    content: offset, left padding, type size (width of an identical string), strings missing from the render;
  * row pitch: the largest difference in spacing between neighbouring lines.
Boards rank worst first by score = 2 x overall diff % + mean of the eight largest mismatches (pt, each capped at 30) + 20 x share of board strings missing from the render.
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


def find_edge(L, side, box, near, margin, thr, sign=None, strength=None):
    """Position (px) of the edge along the box side nearest `near` (and, with `strength`, closest in strength: a glyph
    inside the box is far stronger than its fill edge), or None."""
    ep = edge_profile(L, side, box, margin)
    if ep is None: return None
    start, prof = ep
    best = None
    for pos, strength_, sg in _peaks(prof, thr):
        if sign is not None and sg != sign: continue
        p = start + pos
        score = abs(p - near) + (15 * abs(math.log(strength_ / strength)) if strength else -0.15 * strength_)
        if best is None or score < best[0]: best = (score, p, strength_, sg)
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


# ---------------------------------------------------------------- text (Vision OCR, board and render read the same way)
OCR_BIN = os.environ.get("BOARD_AUDIT_OCR", os.path.join(os.environ.get("TMPDIR", "/tmp"), "board-audit-ocr"))
OCR_CACHE = {}


def ocr_lines(path):
    """[(text, x, y, w, h)] in px of every text line Vision reads in the image (cached on disk next to OCR_BIN)."""
    import subprocess
    if not os.path.exists(OCR_BIN) or os.path.getmtime(OCR_BIN) < os.path.getmtime(os.path.join(HERE, "board-audit-ocr.swift")):
        subprocess.run(["swiftc", "-O", os.path.join(HERE, "board-audit-ocr.swift"), "-o", OCR_BIN], check=True, capture_output=True)
    key = f"{path}:{os.path.getmtime(path)}:{os.path.getsize(path)}"
    cache_file = OCR_BIN + ".cache.json"
    if not OCR_CACHE and os.path.exists(cache_file):
        try: OCR_CACHE.update(json.load(open(cache_file)))
        except ValueError: pass
    if key not in OCR_CACHE:
        out = subprocess.run([OCR_BIN, path], check=True, capture_output=True, text=True).stdout
        OCR_CACHE[key] = [(l["t"], l["x"], l["y"], l["w"], l["h"]) for l in json.loads(out)[path]]
        json.dump(OCR_CACHE, open(cache_file, "w"))
    return OCR_CACHE[key]


def norm(t):
    return re.sub(r"[^a-z0-9]", "", t.lower())


def match_lines(bl, rl):
    """Match board lines to render lines by their text; returns [(board line, render line, exact)] and unmatched board lines."""
    import difflib
    used, pairs, missing = set(), [], []
    for b in sorted(bl, key=lambda l: l[2]):
        nb = norm(b[0])
        if len(nb) < 3: continue
        best = None
        for j, r in enumerate(rl):
            if j in used: continue
            nr = norm(r[0])
            if len(nr) < 3: continue
            exact = nb == nr
            if exact: score = 1.0
            elif min(len(nb), len(nr)) >= 6 and (nb in nr or nr in nb): score = 0.9
            else:
                score = difflib.SequenceMatcher(None, nb, nr).ratio()
                if score < 0.85: continue
            dist = math.hypot(b[1] - r[1], b[2] - r[2])
            if dist > 150 * PX: continue  # a copy of the string elsewhere (a sidebar row, say) is not the same element
            cost = dist - 100 * score  # the nearest copy of a repeated string
            if best is None or cost < best[0]: best = (cost, j, exact)
        if best: used.add(best[1]); pairs.append((b, rl[best[1]], best[2]))
        else: missing.append(b)
    return pairs, missing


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
            # the same kind of edge (same direction, at least a third as strong) within 30% of the box's short side (6 to 18 pt): anything farther is another element
            er = find_edge(Lr, side, px, eb[0], int(min(18, max(6, 0.3 * min(w, h))) * PX), max(3.0, eb[1] * 0.3), sign=eb[2], strength=eb[1])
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
            mism.append((18.0, f"{label}: no matching edge near its CSS position in the render (moved by more than a third of its size, restyled or absent)")); continue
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
        if rb_ is not None and rr_ is not None and rb_ >= 1.5 and rr_ >= 1.5 and abs(rb_ - rr_) >= 3:  # a fit of ~0 is a failed fit
            parts.append(f"corner radius {rr_:.0f} vs {rb_:.0f}"); mag = max(mag, abs(rb_ - rr_))
        if parts and mag >= 2: mism.append((mag, f"{label}: " + ", ".join(parts)))

    # ---- text: the same strings in the board and in the render
    bl = ocr_lines(board_png)
    rscale = ri.size[0] / ptw
    rl = [(t, x * PX / rscale, y * PX / rscale, w * PX / rscale, h * PX / rscale) for t, x, y, w, h in ocr_lines(render_png)]
    top_pt, bot_pt = geom.get("mask_top", 0) * PX, (Hb - geom.get("mask_bottom", 0) * PX)
    bl = [l for l in bl if l[2] >= top_pt and l[2] + l[4] <= bot_pt]
    rl = [l for l in rl if l[2] >= top_pt and l[2] + l[4] <= bot_pt]
    pairs, missing_lines = match_lines(bl, rl)

    def dom_name(l):
        cy = (l[2] + l[4] / 2) / PX; cx = l[1] / PX
        best = None
        for t in texts:
            tx, ty, tw, th = t["r"]
            if ty - 4 <= cy <= ty + th + 4 and tx - 8 <= cx <= tx + tw + 8:
                dist = abs(ty + th / 2 - cy)
                if best is None or dist < best[0]: best = (dist, t)
        c = f" [{short(best[1]['cls'], best[1]['tag'])} {best[1]['fs']:.0f}px]" if best else ""
        return f"\"{l[0][:26]}\"{c}", (best[1] if best else None)

    text_rows = []
    for b, r, exact in pairs:
        nm, item = dom_name(b)
        text_rows.append({"name": nm, "fs": item["fs"] if item else 0, "fw": int(item["fw"]) if item else 400, "text": b[0], "board_y": (b[2] + b[4] / 2) / PX, "board_x": b[1] / PX,
                          "dy": ((r[2] + r[4] / 2) - (b[2] + b[4] / 2)) / PX, "dx": (r[1] - b[1]) / PX,
                          "scale": (r[3] / b[3]) if exact and b[3] > 20 else None, "exact": exact})
    res["text"] = text_rows
    res["text_missing"] = [l[0] for l in missing_lines if len(norm(l[0])) >= 4]
    res["text_total"] = len([l for l in bl if len(norm(l[0])) >= 3])
    ys = sorted(text_rows, key=lambda t: t["board_y"])
    # the header title: the biggest bold line in the top 110pt (a sidebar's first row is smaller or lighter)
    heads = [t for t in ys if t["board_y"] < top_pt / PX + 110 and t["fs"] >= 15 and t["fw"] >= 600]
    head = max(heads, key=lambda t: (t["fs"], -t["board_y"])) if heads else None
    if head:
        res["header"] = {"name": head["name"], "dy": head["dy"], "dx": head["dx"], "scale": head["scale"]}
    for idx, tr in enumerate(ys):
        role = "header title" if tr is head else ("last text line" if tr["board_y"] > pth - 130 and idx == len(ys) - 1 else "text")
        if abs(tr["dy"]) >= 2 and (role != "text" or abs(tr["dy"]) >= 4):
            # a far-moved ordinary line is the design differing, not an offset: it sorts below the layout measurements
            mism.append((abs(tr["dy"]) if role != "text" and abs(tr["dy"]) <= 60 else min(abs(tr["dy"]), 30) * 0.6, f"{role} {tr['name']} sits {abs(tr['dy']):.0f}pt {'lower' if tr['dy'] > 0 else 'higher'}"))
        if abs(tr["dx"]) >= 3:
            mism.append((abs(tr["dx"]) if role != "text" and abs(tr["dx"]) <= 60 else min(abs(tr["dx"]), 30) * 0.6, f"{role} {tr['name']} starts {abs(tr['dx']):.0f}pt {'right' if tr['dx'] > 0 else 'left'} (padding)"))
        if tr["scale"] and abs(tr["scale"] - 1) >= 0.08:
            mism.append((abs(tr["scale"] - 1) * 40, f"{role} {tr['name']} renders {abs(tr['scale'] - 1) * 100:.0f}% {'larger' if tr['scale'] > 1 else 'smaller'} (type size)"))
    # line pitch: neighbouring matched lines in one column
    worst = None
    for a_, b_ in zip(ys, ys[1:]):
        pb = b_["board_y"] - a_["board_y"]
        if pb < 12 or pb > 70 or abs(a_["board_x"] - b_["board_x"]) > 40: continue
        diff = (b_["board_y"] + b_["dy"]) - (a_["board_y"] + a_["dy"]) - pb
        if abs(diff) > 25: continue  # not the same two lines any more: the content differs
        if worst is None or abs(diff) > abs(worst[0]): worst = (diff, pb, a_["name"], b_["name"])
    if worst and abs(worst[0]) >= 2:
        mism.append((abs(worst[0]), f"line pitch {worst[2]} -> {worst[3]} is {worst[1] + worst[0]:.0f}pt in the render vs {worst[1]:.0f}pt"))
    dys = [t["dy"] for t in text_rows]
    if len(dys) >= 4:
        med = float(np.median(dys))
        if abs(med) >= 3 and sum(abs(v - med) < 2 for v in dys) >= 0.5 * len(dys):
            mism.append((abs(med), f"{sum(abs(v - med) < 2 for v in dys)} of {len(dys)} matched text lines sit {abs(med):.0f}pt {'lower' if med > 0 else 'higher'}"))
    miss_frac = len(res["text_missing"]) / max(res["text_total"], 1)
    if res["text_total"] >= 4 and miss_frac >= 0.3:
        mism.append((miss_frac * 40, f"{len(res['text_missing'])} of {res['text_total']} board strings are not in the render within 150pt of where the board has them (different content or design): "
                     + ", ".join(f"\"{t[:20]}\"" for t in res["text_missing"][:4])))
    mism.sort(key=lambda t: -t[0])
    # drop near duplicates (same sentence head)
    seen, uniq = set(), []
    for m in mism:
        key = re.sub(r"[0-9.]+", "#", m[1])[:60]
        if key in seen: continue
        seen.add(key); uniq.append(m)
    res["mismatches"] = [{"mag": round(m, 1), "text": t} for m, t in uniq]
    # the worst three, with at most one ordinary-text line offset among them
    top3, plain = [], 0
    for m, t in uniq:
        if "board strings are not in the render" in t: continue
        is_plain = t.startswith("text ") and ("sits" in t or "starts" in t)
        if is_plain and plain >= 1: continue
        plain += is_plain; top3.append({"mag": round(m, 1), "text": t})
        if len(top3) == 3: break
    res["worst3"] = top3
    top8 = [min(m, 30) for m, _ in uniq[:8]]
    res["score"] = 2 * res["diff_pct"] + (sum(top8) / 8 if top8 else 0) + 20 * (len(res.get("text_missing", [])) / max(res.get("text_total", 1), 1))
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


KINDS = {"gt-cmp": "composer", "gt-tb": "tab bar", "gpad-side": "iPad sidebar", "gduo-sb": "Duo sidebar", "gt-gl": "round glass buttons (header)",
         "gt-card": "cards", "gt-cf": "card rows", "gpad-tr": "sidebar thread rows", "gduo-pill": "Duo dock pills", "gt-you": "your message bubble",
         "gt-search": "search field", "gpad-pane": "side panes", "gt-btn": "buttons", "gt-seg": "segmented controls", "gt-sheet": "sheets"}


def aggregate(results):
    """Median measured offsets per element kind and device family, over every board that draws it."""
    fam = lambda r: "iPhone" if r["pose"] == "iphone" else ("iPad" if r["pose"].startswith("ipad") else "Duo")
    acc = {}
    for r in results:
        for b in r.get("boxes", []):
            kind = KINDS.get(b["cls"].split(".")[0])
            if not kind: continue
            d = {k: v["d"] for k, v in b["sides"].items() if v["d"] is not None}
            row = acc.setdefault((fam(r), kind), {"n": 0, "top": [], "h": [], "w": [], "left": [], "rad": [], "css_h": [], "css_w": [], "css_rad": []})
            row["n"] += 1
            if "top" in d: row["top"].append(d["top"])
            if "top" in d and "bottom" in d: row["h"].append(d["bottom"] - d["top"]); row["css_h"].append(b["css"][3])
            if "left" in d and "right" in d: row["w"].append(d["right"] - d["left"]); row["css_w"].append(b["css"][2])
            if "left" in d: row["left"].append(d["left"])
            if b.get("radius_board") and b.get("radius_render") and b["radius_board"] >= 1.5 and b["radius_render"] >= 1.5:
                row["rad"].append(b["radius_render"] - b["radius_board"]); row["css_rad"].append(b["css_radius"])
        h = r.get("header")
        if h:
            row = acc.setdefault((fam(r), "header title (first text line)"), {"n": 0, "top": [], "h": [], "w": [], "left": [], "rad": [], "css_h": [], "css_w": [], "css_rad": []})
            row["n"] += 1; row["top"].append(h["dy"]); row["left"].append(h["dx"])
    med = lambda v: f"{float(np.median(v)):+.1f}" if v else "-"
    css = lambda v: f" (css {float(np.median(v)):.0f})" if v else ""
    out = ["| device | element | boards | top / y | height | width | left / x | radius |", "|---|---|---|---|---|---|---|---|"]
    for (f, kind), row in sorted(acc.items(), key=lambda kv: (kv[0][0], -kv[1]["n"])):
        if row["n"] < 3: continue
        out.append(f"| {f} | {kind} | {row['n']} | {med(row['top'])} | {med(row['h'])}{css(row['css_h'])} | {med(row['w'])}{css(row['css_w'])} | "
                   f"{med(row['left'])} | {med(row['rad'])}{css(row['css_rad'])} |")
    return out


def write_report(path, results, missing, m):
    L = ["# Mobile board audit (light)", "",
         "Boards ranked worst first. Score = 2 x overall diff % + mean of the eight largest mismatches (pt, each capped at 30) + 20 x share of board strings missing from the render. All offsets are points; "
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
        worst = sorted(rs, key=lambda x: -x["score"])[:5]
        L.append(f"- **{lane}**: {sum(x['score'] for x in rs) / len(rs):.1f} mean over {len(rs)} boards; worst: " + ", ".join(f"{x['board']} ({x['score']:.0f})" for x in worst))
    L += ["", "## Systematic differences (median across boards; render minus board, points; + = lower / larger / further right)", ""]
    L += aggregate(results)
    L += ["", "## Top 30 measured mismatches (at most 3 per board; boxes measured against their CSS rect and header titles within 60pt; 'no matching edge' and far-moved text left out)", ""]
    pool = []
    for r in results:
        k = 0
        for mm in r["mismatches"]:
            if "no matching edge" in mm["text"] or "board strings are not in the render" in mm["text"]: continue
            if mm["text"].startswith(("text ", "last text line")): continue  # a line anywhere, or the last line, is not a layout measure
            if mm["text"].startswith("header title") and mm["mag"] > 60: continue  # far from the board's position: the design differs
            pool.append((mm["mag"], r, mm["text"])); k += 1
            if k == 3: break
    pool.sort(key=lambda t: -t[0])
    for i, (mag, r, text) in enumerate(pool[:30], 1):
        L.append(f"{i}. **{r['board']}** ({r['lane']}): {text}")
    L += ["", "## Boards, worst first", ""]
    for i, r in enumerate(results, 1):
        L.append(f"### {i}. {r['board']} — lane **{r['lane']}** — score {r['score']:.1f}, diff {r['diff_pct']:.1f}%")
        L.append(f"render `{r['pose']}/{r['screen']}` {r['render_px'][0]}x{r['render_px'][1]}px"
                 + (f" (aspect off {r['aspect_off'] * 100:.1f}%)" if r["aspect_off"] > 0.01 else "")
                 + ("; tried " + r["tried"] if len(r["tried"].split()) > 1 else ""))
        for mm in r["worst3"]: L.append(f"- {mm['text']}")
        if not r["mismatches"]: L.append("- no layout offset of 2pt or more found")
        if r.get("text_missing"): L.append(f"- {len(r['text_missing'])} of {r['text_total']} board strings not in the render (or more than 150pt from the board's position): " + ", ".join(f'"{t[:24]}"' for t in r["text_missing"][:6]))
        L.append("- most different areas (pt rect x,y,w,h): " + "; ".join(f"{g['pct']}% at {tuple(int(v) for v in g['rect_pt'])}" for g in r["regions"]))
        L.append("")
    L += ["## How this was measured, and what it cannot say", "",
          "- Renders: `board-audit-render.sh` (run-simulator.sh fixtures, light only, status bar 9:41) on iPhone 17e (390x844 pt), iPad Air 11-inch (1180x820 landscape, 820x1180 portrait) and iPhone Duo (closed 466x678; open and book 951x669 with the hinge vertical; Duo Laptop 669x951). Dark was not run.",
          "- Truth: `board-audit-dom.py` loads each board HTML in headless Chrome and saves every text rect and every box with a fill, border or radius (CSS px = pt). The board PNG is read the same way as the render, so measured offsets are not font or antialiasing artefacts.",
          "- Boxes: for each CSS edge the render's nearest luma edge of the same direction and comparable strength is found (median along the middle half of the side); an edge farther than 30% of the box's short side is reported as 'no matching edge', not as an offset. Radius is a circle fit on the top-left corner of the board and the render.",
          "- Text: Vision OCR of board and render, matched by string within 150pt; type size is the width ratio of an identical string.",
          "- A fixture can show different data than the board's mock (different rows, different thread), so ordinary text and row offsets are weaker evidence than header title, composer, sidebar, tab bar and pane edges. When a board has several candidate fixtures the best-scoring one is used (`tried`).",
          "- Skipped: system-drawn boards, the two five-state strips, the three Mac boards."]
    open(path, "w").write("\n".join(L))


if __name__ == "__main__":
    main()
