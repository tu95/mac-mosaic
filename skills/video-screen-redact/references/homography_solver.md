# Homography Solver & Zero-Leak Audit Primitives (Pure Python Stdlib)

Zero third-party dependencies (works with stock macOS `python3` even without `numpy`/`cv2`).

## 1. Exact `VNHomographicImageRegistrationRequest` Conversion

`scripts/extract_tracks.swift` runs `VNHomographicImageRegistrationRequest(targetedCGImage: curr)` on `prev`.
Apple Vision returns `warpTransform` (column-major 3x3) mapping **`curr -> prev`** in **bottom-left** pixel coordinates (`[0..regW, 0..regH]`).

To convert to a row-major 3x3 homography mapping **`prev -> curr`** in **top-left normalized** `[0..1, 0..1]` coordinates:

```python
def mat_mul(A, B):
    return [[sum(A[i][k]*B[k][j] for k in range(3)) for j in range(3)] for i in range(3)]

def mat_inv(M):
    a,b,c = M[0]; d,e,f = M[1]; g,h,i = M[2]
    det = a*(e*i - f*h) - b*(d*i - f*g) + c*(d*h - e*g)
    if abs(det) < 1e-18: return None
    return [
        [(e*i - f*h)/det, (c*h - b*i)/det, (b*f - c*e)/det],
        [(f*g - d*i)/det, (a*i - c*g)/det, (c*d - a*f)/det],
        [(d*h - e*g)/det, (b*g - a*h)/det, (a*e - b*d)/det],
    ]

def apply_H(M, x, y):
    nx = M[0][0]*x + M[0][1]*y + M[0][2]
    ny = M[1][0]*x + M[1][1]*y + M[1][2]
    nw = M[2][0]*x + M[2][1]*y + M[2][2]
    return (1e9, 1e9) if abs(nw) < 1e-12 else (nx/nw, ny/nw)

def convert_step_H_prev_to_curr_norm(h_col, regW, regH):
    M = [[h_col[0], h_col[3], h_col[6]],
         [h_col[1], h_col[4], h_col[7]],
         [h_col[2], h_col[5], h_col[8]]]
    Minv = mat_inv(M)  # bottom-left px: prev -> curr
    if Minv is None: return None
    P    = [[regW, 0, 0], [0, -regH, regH], [0, 0, 1.0]]
    Pinv = [[1.0/regW, 0, 0], [0, -1.0/regH, 1.0], [0, 0, 1.0]]
    Hnorm = mat_mul(Pinv, mat_mul(Minv, P))
    s = Hnorm[2][2]
    return [[v/s for v in row] for row in Hnorm]
```

## 2. Normalized DLT + RANSAC Homography with 2D-Spread Guard

Always reject near-collinear landmark sets (`min_std < 0.025` on the minor covariance axis) — otherwise a single column of text produces a wildly distorted projective tilt!

```python
import math, random

def solve_linear_system(A, b):
    n = len(b)
    M = [A[i][:] + [b[i]] for i in range(n)]
    for col in range(n):
        piv = max(range(col, n), key=lambda r: abs(M[r][col]))
        if abs(M[piv][col]) < 1e-14: return None
        M[col], M[piv] = M[piv], M[col]
        div = M[col][col]
        for j in range(col, n + 1): M[col][j] /= div
        for r in range(n):
            if r != col and M[r][col] != 0:
                f = M[r][col]
                for j in range(col, n + 1): M[r][j] -= f * M[col][j]
    return [M[i][n] for i in range(n)]

def normalize_pts(pts):
    n = len(pts)
    mx = sum(p[0] for p in pts) / n
    my = sum(p[1] for p in pts) / n
    dist = sum(math.hypot(p[0]-mx, p[1]-my) for p in pts) / n
    s = math.sqrt(2.0) / max(dist, 1e-9)
    T = [[s, 0, -s*mx], [0, s, -s*my], [0, 0, 1.0]]
    return [(s*(p[0]-mx), s*(p[1]-my)) for p in pts], T

def fit_homography_dlt(src_pts, dst_pts):
    if len(src_pts) < 4: return None
    nsrc, T1 = normalize_pts(src_pts)
    ndst, T2 = normalize_pts(dst_pts)
    ATA = [[0.0]*8 for _ in range(8)]
    ATb = [0.0]*8
    for (u, v), (x, y) in zip(nsrc, ndst):
        for row, rhs in (([u, v, 1, 0, 0, 0, -u*x, -v*x], x),
                         ([0, 0, 0, u, v, 1, -u*y, -v*y], y)):
            for i in range(8):
                ATb[i] += row[i] * rhs
                for j in range(8): ATA[i][j] += row[i] * row[j]
    sol = solve_linear_system(ATA, ATb)
    if sol is None: return None
    Hn = [[sol[0], sol[1], sol[2]], [sol[3], sol[4], sol[5]], [sol[6], sol[7], 1.0]]
    T2inv = mat_inv(T2)
    if T2inv is None: return None
    H = mat_mul(T2inv, mat_mul(Hn, T1))
    if abs(H[2][2]) < 1e-12: return None
    return [[v/H[2][2] for v in row] for row in H]

def check_spread(pts, min_std=0.025):
    n = len(pts)
    if n < 4: return False
    mx, my = sum(p[0] for p in pts)/n, sum(p[1] for p in pts)/n
    cxx = sum((p[0]-mx)**2 for p in pts)/n
    cyy = sum((p[1]-my)**2 for p in pts)/n
    cxy = sum((p[0]-mx)*(p[1]-my) for p in pts)/n
    tr, det = cxx + cyy, cxx*cyy - cxy*cxy
    lam_min = 0.5*(tr - math.sqrt(max(0.0, tr*tr - 4*det)))
    return math.sqrt(max(0.0, lam_min)) >= min_std

def fit_homography_ransac(src_pts, dst_pts, thresh=0.016, iters=300, min_inliers=5, min_std=0.025):
    n = len(src_pts)
    if n < max(4, min_inliers): return None, []
    best, rng, idxs = [], random.Random(42), list(range(n))
    for _ in range(iters):
        samp = idxs if n == 4 else rng.sample(idxs, 4)
        H = fit_homography_dlt([src_pts[i] for i in samp], [dst_pts[i] for i in samp])
        if H is None: continue
        inl = [i for i in range(n)
               if math.hypot(apply_H(H, *src_pts[i])[0] - dst_pts[i][0],
                             apply_H(H, *src_pts[i])[1] - dst_pts[i][1]) < thresh]
        if len(inl) > len(best):
            best = inl
            if len(best) == n: break
    if len(best) < min_inliers: return None, best
    H = fit_homography_dlt([src_pts[i] for i in best], [dst_pts[i] for i in best])
    if H is None: return None, []
    final = [i for i in range(n)
             if math.hypot(apply_H(H, *src_pts[i])[0] - dst_pts[i][0],
                           apply_H(H, *src_pts[i])[1] - dst_pts[i][1]) < thresh]
    if len(final) < min_inliers or not check_spread([dst_pts[i] for i in final], min_std):
        return None, final
    return fit_homography_dlt([src_pts[i] for i in final], [dst_pts[i] for i in final]), final
```

## 3. Bidirectional Gap Bridging & Outlier Rejection

- **Outlier rejection**: Compare each anchored frame `t` against linear interpolation of its adjacent same-segment anchors `t_prev`, `t_next` (within 25 frames). Reject if any in-frame corner (`x,y in [-0.1, 1.1]`) jumps by `> 0.015` or any corner jumps by `> 0.055`.
- **Bidirectional bridging**: For any gap `[a, b]`, propagate `quad[a]` forward via `step_H[a+1..b-1]` and `quad[b]` backward via `step_H_inv[b..a+1]`, then blend with smoothstep `w = alpha^2 * (3 - 2*alpha)`.
- **Temporal smoothing**: Apply a gentle 3-tap `[0.2, 0.6, 0.2]` pass to remove 1–2px OCR jitter without lagging fast pans.

## 4. Point-in-Convex-Quad Audit

Check all 4 corners of every sensitive OCR box against the clockwise quad `[TL, TR, BR, BL]`:

```python
def point_in_convex_quad(px, py, q):
    for k in range(4):
        ax, ay = q[k]
        bx, by = q[(k+1) % 4]
        if (bx - ax)*(py - ay) - (by - ay)*(px - ax) < -1e-6:
            return False
    return True
```

Target: **0 sensitive box corners outside mask**, **0 keep-visible box centers inside mask**.
