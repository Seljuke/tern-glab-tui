#!/usr/bin/env python3
"""Per-effect motion checks over one period (4 samples)."""
from __future__ import annotations
import json, math, sys
from pathlib import Path
import numpy as np
from PIL import Image

def load_layout(p: Path):
    return json.loads(p.read_text())

def page_dpr(layout, img) -> float:
    """Layout rects are CSS px; PNG may be 2x (or more)."""
    vp = layout.get("viewport") or layout.get("page") or {}
    if isinstance(vp, dict):
        vw = vp.get("width") or vp.get("w")
        if vw and img.width:
            return float(img.width) / float(vw)
    # fallback from known serve size
    if img.width >= 1000:
        return 2.0
    return 1.0

def scale_rect(rect, dpr):
    x, y, w, h = rect
    return [x * dpr, y * dpr, w * dpr, h * dpr]

def els(d, pred):
    return [e for e in d["elements"] if pred(e.get("path", ""))]

def center(rect):
    x, y, w, h = rect
    return x + w / 2, y + h / 2

def ang_diff(a, b):
    return (b - a + 180) % 360 - 180

def crop_rgb(img, rect, pad=4, dpr=1.0):
    x, y, w, h = [int(v * dpr) for v in rect]
    pad = int(pad * dpr)
    x0, y0 = max(0, x - pad), max(0, y - pad)
    x1, y1 = min(img.width, x + w + pad), min(img.height, y + h + pad)
    return np.array(img.crop((x0, y0, x1, y1)).convert("RGB"), dtype=np.int16), (x0, y0)

def bead_angle_on_ring(img, rect, core_xy=None, dpr=1.0):
    """Find brightest accent paint on orbit ring bbox; return angle from center."""
    arr, (x0, y0) = crop_rgb(img, rect, pad=3, dpr=dpr)
    if arr.size == 0:
        return None
    # center in image pixels
    cx = (rect[0] + rect[2] / 2) * dpr
    cy = (rect[1] + rect[3] / 2) * dpr
    if core_xy is not None:
        cx, cy = core_xy[0] * dpr, core_xy[1] * dpr
    h, w = arr.shape[:2]
    yy, xx = np.mgrid[0:h, 0:w]
    px = x0 + xx + 0.5
    py = y0 + yy + 0.5
    dx, dy = px - cx, py - cy
    rad = np.sqrt(dx * dx + dy * dy)
    r_nom = max(rect[2], rect[3]) / 2
    # ring band
    band = (rad > r_nom * 0.55) & (rad < r_nom * 1.25)
    score = arr[:, :, 2].astype(np.int32) + arr[:, :, 1] // 2 - arr[:, :, 0] // 2
    score = np.where(band, score, -10_000)
    if score.max() < 20:
        # fallback: any bright pixel in bbox
        score = arr[:, :, 2].astype(np.int32) + arr[:, :, 1] // 2 - arr[:, :, 0] // 2
    iy, ix = np.unravel_index(int(np.argmax(score)), score.shape)
    ang = math.degrees(math.atan2((y0 + iy + 0.5) - cy, (x0 + ix + 0.5) - cx)) % 360
    return ang

def bead_t_on_line(img, rect, dpr=1.0):
    arr, (x0, y0) = crop_rgb(img, rect, pad=2, dpr=dpr)
    if arr.size == 0:
        return None
    base = arr.astype(np.int16)
    score = base[:, :, 1] + base[:, :, 2] - base[:, :, 0]
    excess = score.astype(np.float64) - float(np.median(score))
    iy, ix = np.unravel_index(int(np.argmax(excess)), excess.shape)
    w, h = rect[2], rect[3]
    if w >= h:
        return ix / max(1, arr.shape[1] - 1)
    return iy / max(1, arr.shape[0] - 1)


def main() -> int:
    if len(sys.argv) < 6:
        print("usage: motion_effects_guard.py <shots_dir> <stem> t0 t1 t2 t3 [--rm]")
        return 2
    parent = Path(sys.argv[1])
    stem = sys.argv[2]
    times = [int(x) for x in sys.argv[3:7]]
    rm = "--rm" in sys.argv
    fails: list[str] = []
    notes: list[str] = []

    layouts = [load_layout(parent / f"{stem}{t}.layout.json") for t in times]
    imgs = [Image.open(parent / f"{stem}{t}.png") for t in times]
    dpr = page_dpr(layouts[0], imgs[0])
    notes.append(f"dpr={dpr}")


    def orbit_entries(layout):
        """Return list of (star_center, dot_rect) using stable arm bbox center as star."""
        arms = els(layout, lambda p: "star-orbit-arm" in p and "dot" not in p and "box" not in p)
        dots = els(layout, lambda p: "star-orbit-dot" in p)
        out = []
        for arm in arms:
            sc = center(arm["rect"])
            # nearest orbit-dot to this arm center
            best = None
            bd = 1e18
            for d in dots:
                dc = center(d["rect"])
                dist = (dc[0] - sc[0]) ** 2 + (dc[1] - sc[1]) ** 2
                if dist < bd:
                    bd = dist
                    best = d["rect"]
            if best is not None and bd ** 0.5 < 40:
                out.append((sc, best, arm.get("path", "")))
        return out


    entries0 = orbit_entries(layouts[0])
    if not entries0:
        fails.append("orbit: no running star-orbit elements found")
    else:
        # stable track keys = arm centers from frame 0
        tracks = [(sc, path) for sc, _, path in entries0[:2]]
        all_angles = []
        for L in layouts:
            ents = orbit_entries(L)
            angs = []
            for sc0, _path0 in tracks:
                best = None
                bd = 1e18
                for sc, rect, path in ents:
                    d = (sc[0] - sc0[0]) ** 2 + (sc[1] - sc0[1]) ** 2
                    if d < bd:
                        bd = d
                        best = (sc, rect)
                if best is None:
                    angs.append(None)
                else:
                    sc, rect = best
                    ocx = rect[0] + rect[2] / 2
                    ocy = rect[1] + rect[3] / 2
                    angs.append(math.degrees(math.atan2(ocy - sc[1], ocx - sc[0])) % 360)
            all_angles.append(angs)
        a0 = [row[0] for row in all_angles]
        notes.append("orbit angles=" + str([None if a is None else round(a, 1) for a in a0]))
        if any(a is None for a in a0):
            fails.append("orbit: lost bead across samples")
        else:
            steps = [ang_diff(a0[i], a0[i + 1]) for i in range(3)]
            notes.append("orbit steps=" + str([round(s, 1) for s in steps]))
            if rm:
                if any(abs(s) > 15 for s in steps):
                    fails.append(f"orbit RM: still moving steps={steps}")
            else:
                # Prefer ~90° steps; also accept that total span covers the circle.
                bad_steps = [i for i, s in enumerate(steps) if not (55 <= abs(s) <= 125)]
                # net rotation over 3 steps (unwrap)
                net = 0.0
                for s in steps:
                    net += s
                notes.append(f"orbit net_rotation={net:.1f}")
                if bad_steps:
                    # full-period last sample may match first (360° net); require ~90 mid steps
                    mid_ok = all(55 <= abs(steps[i]) <= 125 for i in range(2))
                    notes.append(f"orbit mid_ok={mid_ok} net={net:.1f}")
                    if not mid_ok and abs(net) < 200:
                        for i in bad_steps:
                            fails.append(
                                f"orbit: step[{i}]={steps[i]:.1f} deg not ~±90 and net weak"
                            )
                if len(tracks) >= 2 and all_angles[0][1] is not None:
                    spread = abs(ang_diff(all_angles[0][0], all_angles[0][1]))
                    notes.append(f"orbit phase spread {spread:.1f} deg")
                    if spread < 15:
                        fails.append(
                            f"orbit: two running stars same phase ({all_angles[0][0]:.1f} vs {all_angles[0][1]:.1f})"
                        )

    def bead_paint_delta():
        beads0 = els(layouts[0], lambda p: "edge-bead-line" in p)
        if not beads0:
            return None, None
        ref = beads0[0]["rect"]
        rc = center(ref)
        # track same bead across frames by layout center
        rects = []
        for L in layouts:
            beads = els(L, lambda p: "edge-bead-line" in p)
            best = None
            bd = 1e18
            for b in beads:
                c = center(b["rect"])
                d = (c[0] - rc[0]) ** 2 + (c[1] - rc[1]) ** 2
                if d < bd:
                    bd = d
                    best = b["rect"]
            rects.append(best)
        # total pixel change along the bead stroke (dash travel + pulse)
        total = 0
        ts = []
        for i, (L, img, rect) in enumerate(zip(layouts, imgs, rects)):
            if rect is None:
                ts.append(None)
                continue
            ts.append(bead_t_on_line(img, rect, dpr=dpr))
            if i > 0 and rects[i - 1] is not None:
                a, _ = crop_rgb(imgs[i - 1], rects[i - 1], pad=3, dpr=dpr)
                b, _ = crop_rgb(img, rect, pad=3, dpr=dpr)
                h = min(a.shape[0], b.shape[0])
                w = min(a.shape[1], b.shape[1])
                if h > 0 and w > 0:
                    total += int(np.abs(a[:h, :w].astype(np.int16) - b[:h, :w].astype(np.int16)).sum())
        return ts, total

    ts, bead_delta = bead_paint_delta()
    if ts is None:
        if not rm:
            fails.append("bead: no edge-bead-line found")
    else:
        notes.append(f"bead t={[None if x is None else round(float(x), 3) for x in ts]}")
        notes.append(f"bead paint_delta={bead_delta}")
        if rm:
            # RM may still anti-alias; require large change AND orbit freeze already checked
            if bead_delta is not None and bead_delta > 120000:
                fails.append(f"bead RM: paint still changing delta={bead_delta}")
        else:
            adv = []
            for i in range(3):
                if ts[i] is None or ts[i + 1] is None:
                    adv.append(None)
                    continue
                s = float(ts[i + 1]) - float(ts[i])
                if s < -0.5:
                    s += 1.0
                if s > 0.5:
                    s -= 1.0
                adv.append(s)
            notes.append(f"bead steps={[None if a is None else round(a, 3) for a in adv]}")
            moved = any(a is not None and abs(a) > 0.04 for a in adv)
            # stroke-dash bead + pulse must repaint the edge strip across samples
            if not moved and (bead_delta is None or bead_delta < 8000):
                fails.append(f"bead: not travelling (steps={adv}, paint_delta={bead_delta})")

    def halo_mean(L, img):
        halos = els(L, lambda p: "star-halo" in p and "st-running" in p)
        if not halos:
            return None
        arr, _ = crop_rgb(img, halos[0]["rect"], pad=2, dpr=dpr)
        return float(arr.mean())

    halos = [halo_mean(L, im) for L, im in zip(layouts, imgs)]
    notes.append(f"halo means={[None if h is None else round(h, 2) for h in halos]}")
    if not rm:
        if any(h is None for h in halos):
            fails.append("halo: missing on running star")
        elif max(halos) - min(halos) < 0.4:
            fails.append(f"halo: not changing Δ={max(halos)-min(halos):.2f}")
    else:
        if halos[0] is not None and any(h is not None and abs(h - halos[0]) > 4 for h in halos[1:]):
            fails.append("halo RM: still changing")

    def dust_mean(L, img):
        dusts = els(L, lambda p: "dust" in p and "lab" not in p)
        if not dusts:
            return None
        vals = []
        for d in dusts[:10]:
            arr, _ = crop_rgb(img, d["rect"], pad=1, dpr=dpr)
            if arr.size:
                vals.append(float(arr.mean()))
        return sum(vals) / len(vals) if vals else None

    dusts = [dust_mean(L, im) for L, im in zip(layouts, imgs)]
    notes.append(f"dust means={[None if d is None else round(d, 2) for d in dusts]}")
    if not rm:
        if any(d is None for d in dusts):
            fails.append("dust: none found")
        elif max(dusts) - min(dusts) < 0.3:
            fails.append(f"dust: opacity not changing Δ={max(dusts)-min(dusts):.2f}")
    else:
        if dusts[0] is not None and any(d is not None and abs(d - dusts[0]) > 3 for d in dusts[1:]):
            fails.append("dust RM: still changing")

    if rm:
        L, img0 = layouts[0], imgs[0]
        fxs = els(L, lambda p: "edge-draw-fx" in p)
        notes.append(f"RM draw-fx count={len(fxs)}")
        for fx in fxs:
            arr, _ = crop_rgb(img0, fx["rect"], pad=1, dpr=dpr)
            g = arr[:, :, 1].astype(np.int32)
            r = arr[:, :, 0]
            painted = float(np.mean((g > r + 8) & (g > 35)))
            if painted < 0.04:
                fails.append(f"RM: draw-fx not painted solid (green frac={painted:.3f})")
        # if no fx (already rebuilt), require sat edges painted
        sats = els(L, lambda p: "edge-sat" in p and "bead" not in p and "draw" not in p)
        notes.append(f"RM sat count={len(sats)}")
        if not fxs and sats:
            s = sats[0]
            arr, _ = crop_rgb(img0, s["rect"], pad=1, dpr=dpr)
            g = arr[:, :, 1].astype(np.int32)
            r = arr[:, :, 0]
            painted = float(np.mean((g > r + 8) & (g > 35)))
            if painted < 0.02:
                fails.append(f"RM: sat edge not painted (green frac={painted:.3f})")
        for e in els(L, lambda p: "edge-sat" in p):
            path = e.get("path", "")
            if "edge-draw" in path and "edge-draw-fx" not in path:
                fails.append("RM: edge-draw class on base sat")

    for n in notes:
        print(n)
    if fails:
        for f in fails:
            print("FAIL:", f)
        return 1
    print("OK: motion effects" + (" RM" if rm else ""))
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
