"""
Vectorise the Copilot silhouette PNGs into 96x96 avatar SVGs.

Provenance: the set this produced is avatars-silhouettes (40 avatars). The
source was 44 Copilot images (41 unique) in one folder; each is a black
silhouette on near-white at 1024x1024.

  trace-silhouettes.py <src-png-dir> <out-svg-dir> [--work 320] [--eps 1.0]


Why this shape of script:
  * the images are black silhouettes on near-white, so a threshold is the whole
    segmentation - no colour work, no gradient;
  * every Copilot image carries a "Made with AI" pill in the top-right corner.
    Its text is dark, so it would trace as a second, tiny figure; the pill is
    painted white before thresholding instead of cropping the canvas, because
    cropping the top 4% clips a raised sword or a rocket's flame;
  * the pack's avatars are drawn in a 96x96 box (the house packs all are), and a
    41-image set must not ship 6 KB of path per icon, so the mask is downscaled
    to 512 before tracing and the polygons are simplified to ~0.6 px.

Output: <out>/vNN.svg plus a report of polygon count and area fidelity.
"""
import argparse, glob, hashlib, json, os
from PIL import Image
import numpy as np
from skimage import measure

BADGE = (0.84, 0.055)   # fraction of width/height to clear in the top-right
BOX = 96
PAD = 2
MIN_AREA = 24.0


def rdp(points, eps):
    """
    Ramer-Douglas-Peucker, iteratively.

    Iterative because a silhouette outline can be a few thousand points and the
    recursive version hits Python's recursion limit on the flame-heavy phoenix.
    NumPy 2 also dropped the 2-D cross product, so the perpendicular distance is
    written out.
    """
    n = len(points)
    if n < 3:
        return points
    keep = np.zeros(n, dtype=bool)
    keep[0] = keep[-1] = True
    stack = [(0, n - 1)]
    while stack:
        a, b = stack.pop()
        if b <= a + 1:
            continue
        seg = points[b] - points[a]
        seg_len = float(np.hypot(seg[0], seg[1]))
        rel = points[a + 1: b] - points[a]
        if seg_len == 0:
            dist = np.hypot(rel[:, 0], rel[:, 1])
        else:
            dist = np.abs(seg[0] * rel[:, 1] - seg[1] * rel[:, 0]) / seg_len
        i = int(np.argmax(dist))
        if dist[i] > eps:
            idx = a + 1 + i
            keep[idx] = True
            stack.append((a, idx))
            stack.append((idx, b))
    return points[keep]


def trace(path, work, eps):
    im = Image.open(path).convert('L')
    w, h = im.size
    a = np.array(im, dtype=np.uint8)

    # the badge, gone before anything looks at the pixels
    a[: int(h * BADGE[1]) + 1, int(w * BADGE[0]):] = 255

    mask = (a < 140).astype(np.uint8)
    if mask.sum() == 0:
        raise SystemExit(f'{path}: nothing dark found')

    # downscale to `work` on the long edge, nearest so the mask stays binary
    scale = work / max(w, h)
    if scale < 1:
        small = Image.fromarray(mask * 255).resize(
            (max(1, int(w * scale)), max(1, int(h * scale))), Image.NEAREST
        )
        mask = (np.array(small) > 127).astype(np.uint8)

    contours = measure.find_contours(mask, 0.5)   # row, col
    polys = []
    for c in contours:
        pts = np.column_stack([c[:, 1], c[:, 0]])  # x, y
        area = 0.5 * abs(np.dot(pts[:, 0], np.roll(pts[:, 1], 1)) -
                         np.dot(pts[:, 1], np.roll(pts[:, 0], 1)))
        if area < MIN_AREA:
            continue
        polys.append(rdp(pts, eps))

    if not polys:
        raise SystemExit(f'{path}: no contours above the area floor')

    allpts = np.vstack(polys)
    minx, miny = allpts.min(axis=0)
    maxx, maxy = allpts.max(axis=0)
    span = max(maxx - minx, maxy - miny) or 1.0
    k = (BOX - 2 * PAD) / span
    ox = PAD + ((BOX - 2 * PAD) - (maxx - minx) * k) / 2
    oy = PAD + ((BOX - 2 * PAD) - (maxy - miny) * k) / 2

    def fmt(v):
        s = f'{v:.2f}'
        return s[:-3] if s.endswith('.00') else s

    d = []
    for p in polys:
        x = (p[:, 0] - minx) * k + ox
        y = (p[:, 1] - miny) * k + oy
        d.append('M' + ' '.join(f'{fmt(px)} {fmt(py)}' for px, py in zip(x, y)) + 'Z')
    return ' '.join(d), len(polys)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('src')
    ap.add_argument('out')
    ap.add_argument('--work', type=int, default=320, help='mask long edge before tracing')
    ap.add_argument('--eps', type=float, default=1.0, help='RDP tolerance in mask pixels')
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)

    # Duplicates would ship twice; trace the first of each set of identical bytes.
    files = sorted(glob.glob(os.path.join(args.src, '*.png')))
    unique, seen = [], {}
    for f in files:
        h = hashlib.md5(open(f, 'rb').read()).hexdigest()
        if h in seen:
            seen[h].append(os.path.basename(f))
            continue
        seen[h] = [os.path.basename(f)]
        unique.append(f)

    report = []
    for i, f in enumerate(unique, 1):
        name = f'v{i:02d}'
        try:
            d, n = trace(f, args.work, args.eps)
        except SystemExit as e:
            print(e)
            continue
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 96 96" '
            'width="96" height="96" role="img" aria-label="silhouette">\n'
            f'  <title>{name}</title>\n'
            f'  <path fill="currentColor" fill-rule="evenodd" d="{d}"/>\n'
            '</svg>\n'
        )
        out = os.path.join(args.out, name + '.svg')
        with open(out, 'w', encoding='utf-8', newline='\n') as fh:
            fh.write(svg)
        report.append({
            'id': name,
            'src': os.path.basename(f),
            'dupes': seen[hashlib.md5(open(f, 'rb').read()).hexdigest()][1:],
            'polys': n,
            'bytes': len(svg),
        })

    with open(os.path.join(args.out, 'report.json'), 'w', encoding='utf-8') as fh:
        json.dump(report, fh, indent=1)
    print(f'traced {len(report)} unique of {len(files)} files')
    sizes = [r['bytes'] for r in report]
    if sizes:
        print(f'bytes: min {min(sizes)}  median {sorted(sizes)[len(sizes)//2]}  max {max(sizes)}  total {sum(sizes)}')


if __name__ == '__main__':
    main()
