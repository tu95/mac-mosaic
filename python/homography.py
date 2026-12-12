"""Zero-dependency pure-Python planar homography, bidirectional gap bridging,
temporal smoothing, and zero-leak mask audit primitives for mac-mosaic.

Designed to work with stock macOS python3 (no numpy / opencv required).
"""

from __future__ import annotations

import math
import random
from typing import Dict, List, Optional, Sequence, Tuple

Point = Tuple[float, float]
Quad = List[Point]  # Clockwise [TL, TR, BR, BL] in normalized top-left [0..1, 0..1]
Matrix3 = List[List[float]]


# ---------- 3x3 Matrix Operations ----------

def mat_mul(A: Matrix3, B: Matrix3) -> Matrix3:
    return [[sum(A[i][k] * B[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def mat_inv(M: Matrix3) -> Optional[Matrix3]:
    a, b, c = M[0]
    d, e, f = M[1]
    g, h, i = M[2]
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    if abs(det) < 1e-18:
        return None
    return [
        [(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
        [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
        [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det],
    ]


def apply_H(M: Matrix3, x: float, y: float) -> Point:
    nx = M[0][0] * x + M[0][1] * y + M[0][2]
    ny = M[1][0] * x + M[1][1] * y + M[1][2]
    nw = M[2][0] * x + M[2][1] * y + M[2][2]
    if abs(nw) < 1e-12:
        return (1e9, 1e9)
    return (nx / nw, ny / nw)


def warp_quad(q: Quad, H: Optional[Matrix3]) -> Quad:
    if H is None:
        return list(q)
    return [apply_H(H, p[0], p[1]) for p in q]


def convert_vision_step_homography(
    h_col_major: Sequence[float], reg_width: int, reg_height: int
) -> Optional[Matrix3]:
    """Convert Vision VNHomographicImageRegistrationRequest warpTransform.

    extract_tracks.swift performs VNHomographicImageRegistrationRequest(targetedCGImage: curr)
    on prev, yielding a column-major 3x3 matrix mapping curr -> prev in bottom-left pixel coords.
    This returns a row-major 3x3 matrix mapping prev -> curr in top-left normalized [0..1] coords.
    """
    M = [
        [h_col_major[0], h_col_major[3], h_col_major[6]],
        [h_col_major[1], h_col_major[4], h_col_major[7]],
        [h_col_major[2], h_col_major[5], h_col_major[8]],
    ]
    Minv = mat_inv(M)
    if Minv is None:
        return None
    P = [[float(reg_width), 0.0, 0.0], [0.0, -float(reg_height), float(reg_height)], [0.0, 0.0, 1.0]]
    Pinv = [[1.0 / reg_width, 0.0, 0.0], [0.0, -1.0 / reg_height, 1.0], [0.0, 0.0, 1.0]]
    Hnorm = mat_mul(Pinv, mat_mul(Minv, P))
    s = Hnorm[2][2]
    if abs(s) < 1e-12:
        return None
    return [[v / s for v in row] for row in Hnorm]


# ---------- Normalized DLT + RANSAC Homography ----------

def _solve_linear_system(A: List[List[float]], b: List[float]) -> Optional[List[float]]:
    n = len(b)
    M = [A[i][:] + [b[i]] for i in range(n)]
    for col in range(n):
        piv = max(range(col, n), key=lambda r: abs(M[r][col]))
        if abs(M[piv][col]) < 1e-14:
            return None
        M[col], M[piv] = M[piv], M[col]
        div = M[col][col]
        for j in range(col, n + 1):
            M[col][j] /= div
        for r in range(n):
            if r != col and M[r][col] != 0.0:
                f = M[r][col]
                for j in range(col, n + 1):
                    M[r][j] -= f * M[col][j]
    return [M[i][n] for i in range(n)]


def _normalize_pts(pts: Sequence[Point]) -> Tuple[List[Point], Matrix3]:
    n = len(pts)
    mx = sum(p[0] for p in pts) / n
    my = sum(p[1] for p in pts) / n
    dist = sum(math.hypot(p[0] - mx, p[1] - my) for p in pts) / n
    s = math.sqrt(2.0) / max(dist, 1e-9)
    T = [[s, 0.0, -s * mx], [0.0, s, -s * my], [0.0, 0.0, 1.0]]
    return [(s * (p[0] - mx), s * (p[1] - my)) for p in pts], T


def fit_homography_dlt(src_pts: Sequence[Point], dst_pts: Sequence[Point]) -> Optional[Matrix3]:
    """Fit 3x3 projective homography mapping src_pts -> dst_pts via Hartley-normalized DLT."""
    if len(src_pts) < 4 or len(src_pts) != len(dst_pts):
        return None
    nsrc, T1 = _normalize_pts(src_pts)
    ndst, T2 = _normalize_pts(dst_pts)
    ATA = [[0.0] * 8 for _ in range(8)]
    ATb = [0.0] * 8
    for (u, v), (x, y) in zip(nsrc, ndst):
        for row, rhs in (
            ([u, v, 1.0, 0.0, 0.0, 0.0, -u * x, -v * x], x),
            ([0.0, 0.0, 0.0, u, v, 1.0, -u * y, -v * y], y),
        ):
            for i in range(8):
                ATb[i] += row[i] * rhs
                for j in range(8):
                    ATA[i][j] += row[i] * row[j]
    sol = _solve_linear_system(ATA, ATb)
    if sol is None:
        return None
    Hn = [[sol[0], sol[1], sol[2]], [sol[3], sol[4], sol[5]], [sol[6], sol[7], 1.0]]
    T2inv = mat_inv(T2)
    if T2inv is None:
        return None
    H = mat_mul(T2inv, mat_mul(Hn, T1))
    s = H[2][2]
    if abs(s) < 1e-12:
        return None
    return [[v / s for v in row] for row in H]


def has_2d_spread(pts: Sequence[Point], min_std: float = 0.025) -> bool:
    """Reject degenerate collinear landmark configurations via minor covariance eigenvalue."""
    n = len(pts)
    if n < 4:
        return False
    mx = sum(p[0] for p in pts) / n
    my = sum(p[1] for p in pts) / n
    cxx = sum((p[0] - mx) ** 2 for p in pts) / n
    cyy = sum((p[1] - my) ** 2 for p in pts) / n
    cxy = sum((p[0] - mx) * (p[1] - my) for p in pts) / n
    tr = cxx + cyy
    det = cxx * cyy - cxy * cxy
    lam_min = 0.5 * (tr - math.sqrt(max(0.0, tr * tr - 4.0 * det)))
    return math.sqrt(max(0.0, lam_min)) >= min_std


def fit_homography_ransac(
    src_pts: Sequence[Point],
    dst_pts: Sequence[Point],
    thresh: float = 0.016,
    iters: int = 300,
    min_inliers: int = 5,
    min_std: float = 0.025,
    seed: int = 42,
) -> Tuple[Optional[Matrix3], List[int]]:
    """Robust RANSAC homography fit with non-collinearity spread guard."""
    n = len(src_pts)
    if n < max(4, min_inliers):
        return None, []
    best: List[int] = []
    rng = random.Random(seed)
    idxs = list(range(n))
    for _ in range(iters):
        samp = idxs if n == 4 else rng.sample(idxs, 4)
        H = fit_homography_dlt([src_pts[i] for i in samp], [dst_pts[i] for i in samp])
        if H is None:
            continue
        inl = [
            i
            for i in range(n)
            if math.hypot(
                apply_H(H, src_pts[i][0], src_pts[i][1])[0] - dst_pts[i][0],
                apply_H(H, src_pts[i][0], src_pts[i][1])[1] - dst_pts[i][1],
            )
            < thresh
        ]
        if len(inl) > len(best):
            best = inl
            if len(best) == n:
                break
    if len(best) < min_inliers:
        return None, best
    H = fit_homography_dlt([src_pts[i] for i in best], [dst_pts[i] for i in best])
    if H is None:
        return None, []
    final = [
        i
        for i in range(n)
        if math.hypot(
            apply_H(H, src_pts[i][0], src_pts[i][1])[0] - dst_pts[i][0],
            apply_H(H, src_pts[i][0], src_pts[i][1])[1] - dst_pts[i][1],
        )
        < thresh
    ]
    if len(final) < min_inliers or not has_2d_spread([dst_pts[i] for i in final], min_std=min_std):
        return None, final
    H = fit_homography_dlt([src_pts[i] for i in final], [dst_pts[i] for i in final])
    return H, final


# ---------- Temporal Bridging, Outlier Rejection & Smoothing ----------

def reject_outlier_anchors(
    anchor_quads: List[Optional[Quad]],
    segment_ids: Optional[Sequence[str]] = None,
    max_gap: int = 25,
    max_all_jump: float = 0.055,
    max_visible_jump: float = 0.015,
) -> List[int]:
    """Reject single-frame anchor spikes relative to adjacent same-segment anchors."""
    anchored = [t for t, q in enumerate(anchor_quads) if q is not None]
    rejected: List[int] = []
    for i in range(1, len(anchored) - 1):
        tp, tc, tn = anchored[i - 1], anchored[i], anchored[i + 1]
        if segment_ids is not None:
            if segment_ids[tp] != segment_ids[tc] or segment_ids[tc] != segment_ids[tn]:
                continue
        if tn - tp > max_gap:
            continue
        alpha = (tc - tp) / (tn - tp)
        qp, qc, qn = anchor_quads[tp], anchor_quads[tc], anchor_quads[tn]
        assert qp is not None and qc is not None and qn is not None
        q_interp = [
            (qp[k][0] * (1.0 - alpha) + qn[k][0] * alpha, qp[k][1] * (1.0 - alpha) + qn[k][1] * alpha)
            for k in range(4)
        ]
        max_d = max(math.hypot(qc[k][0] - q_interp[k][0], qc[k][1] - q_interp[k][1]) for k in range(4))
        vis_d = max(
            (
                math.hypot(qc[k][0] - q_interp[k][0], qc[k][1] - q_interp[k][1])
                for k in range(4)
                if -0.1 <= q_interp[k][0] <= 1.1 and -0.1 <= q_interp[k][1] <= 1.1
            ),
            default=0.0,
        )
        if max_d > max_all_jump or vis_d > max_visible_jump:
            rejected.append(tc)
    for tc in rejected:
        anchor_quads[tc] = None
    return rejected


def bridge_gap_bidirectional(
    qa: Quad,
    qb: Quad,
    a: int,
    b: int,
    step_H: Sequence[Optional[Matrix3]],
    step_H_inv: Sequence[Optional[Matrix3]],
) -> Dict[int, Quad]:
    """Bridge frames (a+1 .. b-1) by propagating forward from a and backward from b with smoothstep blend."""
    fwd: Dict[int, Quad] = {a: qa}
    for t in range(a + 1, b):
        fwd[t] = warp_quad(fwd[t - 1], step_H[t])
    bwd: Dict[int, Quad] = {b: qb}
    for t in range(b - 1, a, -1):
        bwd[t] = warp_quad(bwd[t + 1], step_H_inv[t + 1])

    out: Dict[int, Quad] = {}
    for t in range(a + 1, b):
        alpha = (t - a) / (b - a)
        w = alpha * alpha * (3.0 - 2.0 * alpha)
        out[t] = [
            (fwd[t][k][0] * (1.0 - w) + bwd[t][k][0] * w, fwd[t][k][1] * (1.0 - w) + bwd[t][k][1] * w)
            for k in range(4)
        ]
    return out


def smooth_quads(quads: Sequence[Quad], weights: Tuple[float, float, float] = (0.2, 0.6, 0.2)) -> List[Quad]:
    """Apply gentle 3-tap temporal smoothing to eliminate minor 1-2px OCR jitter."""
    n = len(quads)
    if n < 3:
        return list(quads)
    w0, w1, w2 = weights
    out: List[Quad] = [quads[0]]
    for t in range(1, n - 1):
        out.append([
            (
                w0 * quads[t - 1][k][0] + w1 * quads[t][k][0] + w2 * quads[t + 1][k][0],
                w0 * quads[t - 1][k][1] + w1 * quads[t][k][1] + w2 * quads[t + 1][k][1],
            )
            for k in range(4)
        ])
    out.append(quads[-1])
    return out


# ---------- Zero-Leak & Keep-Visible Audit ----------

def point_in_convex_quad(px: float, py: float, q: Quad, eps: float = 1e-6) -> bool:
    """Check if (px, py) lies inside clockwise convex quad [TL, TR, BR, BL] (top-left origin)."""
    for k in range(4):
        ax, ay = q[k]
        bx, by = q[(k + 1) % 4]
        if (bx - ax) * (py - ay) - (by - ay) * (px - ax) < -eps:
            return False
    return True


def box_fully_covered(x: float, y: float, w: float, h: float, quads: Sequence[Quad]) -> bool:
    """Return True if all 4 corners of an OCR box are covered by at least one mask quad."""
    corners = [(x, y), (x + w, y), (x + w, y + h), (x, y + h)]
    return all(any(point_in_convex_quad(px, py, q) for q in quads) for px, py in corners)
