#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
#
# gen_rt_golden.py — emit the BVH2 node/triangle memory image and the
# expected per-ray intersection results for tb_g6lc_apu_rt_unit as a
# SystemVerilog include (rt_golden.svh).
#
# The bench's runtime golden cannot instantiate a second FP32 pipe, and a
# clocked golden would explode Verilator --timing (see gen_mathelper_
# golden.py).  Everything is therefore precomputed here:
#   * fp32 add/sub/mul/div are evaluated with exact Fraction arithmetic and
#     rounded once via spirv_model.frac_to_f32_bits — true IEEE-754 RNE,
#     the same correctly-rounded semantics the RTL must reproduce.
#   * The Woop-Benthin-Wald watertight triangle test, the AABB slab test,
#     the ray setup (kz/kx/ky permutation, Sz/Sx/Sy, inv_d) and the BVH2
#     stack traversal are all modelled operation-for-operation so the RTL
#     bit-matches.
#
# Memory image layout (32-bit words, matching g6lc_apu_rt_unit):
#   node  = 8 words: w0..2 aabb_min xyz, w3..5 aabb_max xyz,
#                   w6 = left/first-tri word addr,
#                   w7 = {right_addr[31:16], tri_count[15:0]}
#           tri_count==0 -> internal; left=w6, right=w7[31:16] (or w6+8
#           when w7[31:16]==0).  tri_count>0 -> leaf; tri_count tris of
#           12 words each starting at w6.
#   tri   = 12 words: w0..2 v0, w3..5 v1, w6..8 v2, w9 prim_id,
#                   w10 geom_id, w11 {24'h0, tri_mask[7:0]}

import os
import sys
import math
import struct
from fractions import Fraction

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.abspath(os.path.join(_HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(_ROOT, "corev_apu", "apu", "tools", "shader"))
import spirv_model as sm  # noqa: E402  (b2f/f2b/frac_to_f32_bits)

QNAN = 0x7FC00000
INF  = 0x7F800000


# ------------------------------------------------------------------ fp32 --
def f2i(w):
    return w & 0xFFFFFFFF


def i2f(w):
    return w & 0xFFFFFFFF


def b2f_(w):
    return sm.b2f(w & 0xFFFFFFFF)


def f2b_(x):
    return sm.f2b(x)


def _frac(w):
    """exact rational of a finite f32 bit pattern."""
    v = b2f_(w)
    return Fraction(v)


def _r(fr, neg_zero=False):
    return sm.frac_to_f32_bits(fr, neg_zero=neg_zero) & 0xFFFFFFFF


def _isnan(w):
    return (w & 0x7F800000) == 0x7F800000 and (w & 0x007FFFFF) != 0


def _isinf(w):
    return (w & 0x7FFFFFFF) == 0x7F800000


def _iszero(w):
    return (w & 0x7FFFFFFF) == 0


def _sgn(w):
    return (w >> 31) & 1


def fneg(w):
    return (w ^ 0x80000000) & 0xFFFFFFFF


def fadd(a, b):
    a &= 0xFFFFFFFF; b &= 0xFFFFFFFF
    if _isnan(a) or _isnan(b):
        return QNAN
    if _isinf(a) or _isinf(b):
        if _isinf(a) and _isinf(b) and _sgn(a) != _sgn(b):
            return QNAN
        return a if _isinf(a) else b
    if _iszero(a) and _iszero(b):
        # +0 + +0 = +0 ; -0 + -0 = -0 ; mixed = +0
        return 0x80000000 if (_sgn(a) and _sgn(b)) else 0
    return _r(_frac(a) + _frac(b))


def fsub(a, b):
    return fadd(a, fneg(b))


def fmul(a, b):
    a &= 0xFFFFFFFF; b &= 0xFFFFFFFF
    if _isnan(a) or _isnan(b):
        return QNAN
    if _isinf(a) or _isinf(b):
        if _iszero(a) or _iszero(b):
            return QNAN
        return (a if _isinf(a) else b)
    if _iszero(a) or _iszero(b):
        return ((_sgn(a) ^ _sgn(b)) << 31) & 0xFFFFFFFF
    return _r(_frac(a) * _frac(b))


def fdiv(a, b):
    a &= 0xFFFFFFFF; b &= 0xFFFFFFFF
    if _isnan(a) or _isnan(b):
        return QNAN
    if _iszero(b):
        if _iszero(a):
            return QNAN
        s = _sgn(a) ^ _sgn(b)
        return ((s << 31) | INF) & 0xFFFFFFFF
    if _isinf(b):
        if _isinf(a):
            return QNAN
        s = _sgn(a) ^ _sgn(b)
        return (s << 31) & 0xFFFFFFFF      # finite / inf = +-0
    if _isinf(a):
        s = _sgn(a) ^ _sgn(b)
        return ((s << 31) | INF) & 0xFFFFFFFF
    if _iszero(a):
        s = _sgn(a) ^ _sgn(b)
        return (s << 31) & 0xFFFFFFFF      # 0 / finite = +-0
    return _r(_frac(a) / _frac(b))


def fmin(a, b):
    # numeric min for finite values (NaN -> propagate a, mirroring cmp)
    if _isnan(a) or _isnan(b):
        return a if _isnan(a) else b
    fa, fb = b2f_(a), b2f_(b)
    if fa < fb:
        return a
    if fb < fa:
        return b
    # equal or +/-0: IEEE minNum returns either; pick the smaller bits
    return a if a <= b else b


def fmax(a, b):
    if _isnan(a) or _isnan(b):
        return a if _isnan(a) else b
    fa, fb = b2f_(a), b2f_(b)
    if fa > fb:
        return a
    if fb > fa:
        return b
    return a if a >= b else b


def fcmp_lt(a, b):
    """a < b numeric (finite assumed; NaN -> False like RTL cmp)."""
    if _isnan(a) or _isnan(b):
        return False
    return b2f_(a) < b2f_(b)


def fcmp_gt(a, b):
    if _isnan(a) or _isnan(b):
        return False
    return b2f_(a) > b2f_(b)


def fcmp_eq0(a):
    return (a & 0x7FFFFFFF) == 0


def f32(v):
    """python float -> f32 bits"""
    return f2b_(v) & 0xFFFFFFFF


# ------------------------------------------------------------- ray setup --
class Ray:
    __slots__ = ("org", "d", "tmin", "tmax", "flags", "cull",
                 "kz", "kx", "ky", "Sz", "Sx", "Sy", "inv_d")

    def __init__(self, org, d, tmin, tmax, flags=0, cull=0):
        self.org = list(org)      # 3 x u32
        self.d = list(d)          # 3 x u32
        self.tmin = tmin & 0xFFFFFFFF
        self.tmax = tmax & 0xFFFFFFFF
        self.flags = flags
        self.cull = cull
        self._setup()

    def _setup(self):
        ad = [abs(b2f_(x)) for x in self.d]
        kz = 0 if ad[0] >= ad[1] and ad[0] >= ad[2] else \
             (1 if ad[1] >= ad[2] else 2)
        # argmax with lowest-index tie-break
        m = max(ad)
        kz = ad.index(m)
        kx = (kz + 1) % 3
        ky = (kx + 1) % 3
        if b2f_(self.d[kz]) < 0.0:
            kx, ky = ky, kx
        self.kz, self.kx, self.ky = kz, kx, ky
        one = f32(1.0)
        self.Sz = fdiv(one, self.d[kz])
        self.Sx = fmul(fneg(self.d[kx]), self.Sz)
        self.Sy = fmul(fneg(self.d[ky]), self.Sz)
        self.inv_d = [fdiv(one, self.d[i]) for i in range(3)]


# ------------------------------------------------------------- aabb slab --
def aabb_slab(ray, mn, mx, t_best):
    """mn/mx: lists of 3 u32.  Returns (hit_bool, t_enter)."""
    t_lo = ray.tmin
    t_hi = t_best
    for a in range(3):
        da = ray.d[a]
        if fcmp_eq0(da):
            oa = ray.org[a]
            if fcmp_lt(oa, mn[a]) or fcmp_gt(oa, mx[a]):
                return (False, 0)
            # parallel & inside -> no constraint this axis
            continue
        t0 = fmul(fsub(mn[a], ray.org[a]), ray.inv_d[a])
        t1 = fmul(fsub(mx[a], ray.org[a]), ray.inv_d[a])
        tmin_a = fmin(t0, t1)
        tmax_a = fmax(t0, t1)
        t_lo = fmax(t_lo, tmin_a)
        t_hi = fmin(t_hi, tmax_a)
    return (not fcmp_gt(t_lo, t_hi), t_lo)


# ------------------------------------------------------- woop triangle ---
def tri_hit(ray, v0, v1, v2, t_min, t_best):
    """Woop-Benthin-Wald.  Returns dict or None.
    v0/v1/v2: lists of 3 u32.  t_min/t_best: u32."""
    kz, kx, ky = ray.kz, ray.kx, ray.ky
    # A = v - org per vertex
    A = [fsub(v0[i], ray.org[i]) for i in range(3)]
    B = [fsub(v1[i], ray.org[i]) for i in range(3)]
    C = [fsub(v2[i], ray.org[i]) for i in range(3)]

    def proj(P):
        px = fadd(P[kx], fmul(ray.Sx, P[kz]))
        py = fadd(P[ky], fmul(ray.Sy, P[kz]))
        return px, py

    Ax, Ay = proj(A)
    Bx, By = proj(B)
    Cx, Cy = proj(C)

    U = fsub(fmul(Cx, By), fmul(Cy, Bx))
    V = fsub(fmul(Ax, Cy), fmul(Ay, Cx))
    W = fsub(fmul(Bx, Ay), fmul(By, Ax))

    neg = lambda x: fcmp_lt(x, f32(0.0))
    pos = lambda x: fcmp_gt(x, f32(0.0))
    if ((neg(U) or neg(V) or neg(W)) and (pos(U) or pos(V) or pos(W))):
        return None
    det = fadd(fadd(U, V), W)
    if fcmp_eq0(det):
        return None
    front = fcmp_gt(det, f32(0.0))
    fl = ray.flags
    if ((fl & 0x10) and not front) or ((fl & 0x20) and front):
        return None
    Az = fmul(ray.Sz, A[kz])
    Bz = fmul(ray.Sz, B[kz])
    Cz = fmul(ray.Sz, C[kz])
    T = fadd(fadd(fmul(U, Az), fmul(V, Bz)), fmul(W, Cz))
    dtmin = fmul(det, t_min)
    dtbest = fmul(det, t_best)
    if front:
        ok = not (fcmp_lt(T, dtmin) or fcmp_gt(T, dtbest))
    else:
        ok = not (fcmp_gt(T, dtmin) or fcmp_lt(T, dtbest))
    if not ok:
        return None
    one = f32(1.0)
    rcp = fdiv(one, det)
    t_hit = fmul(T, rcp)
    u = fmul(V, rcp)
    v = fmul(W, rcp)
    return {"t": t_hit, "u": u, "v": v, "det": det, "front": front}


# ------------------------------------------------------------- BVH2 mem --
class BVH:
    """Builds the 32-bit-word memory image for a set of nodes/tris."""

    def __init__(self):
        self.mem = []          # list of u32 words
        self.nodes = {}        # name -> word index of node
        self.tris = {}         # name -> word index of first tri

    def _alloc(self, n):
        idx = len(self.mem)
        self.mem.extend([0] * n)
        return idx

    def add_node(self, name, mn, mx, left_name=None, right_name=None,
                 tri_names=None):
        """mn/mx: 3 u32 each.  Exactly one of (left,right) or tri_names."""
        idx = self._alloc(8)
        self.nodes[name] = idx
        self.mem[idx + 0] = mn[0]
        self.mem[idx + 1] = mn[1]
        self.mem[idx + 2] = mn[2]
        self.mem[idx + 3] = mx[0]
        self.mem[idx + 4] = mx[1]
        self.mem[idx + 5] = mx[2]
        if tri_names is not None:
            # leaf: tris allocated separately, w6 patched below
            self.mem[idx + 6] = 0          # patch later
            self.mem[idx + 7] = len(tri_names) & 0xFFFF
            self._leaf_patch = getattr(self, "_leaf_patch", [])
            self._leaf_patch.append((idx, tri_names))
        else:
            # internal: children may not be allocated yet -> patch later
            self.mem[idx + 6] = 0
            self.mem[idx + 7] = 0
            self._node_patch = getattr(self, "_node_patch", [])
            self._node_patch.append((idx, left_name, right_name))
        return idx

    def add_tri(self, name, v0, v1, v2, prim_id, geom_id, mask):
        idx = self._alloc(12)
        self.tris[name] = idx
        for i in range(3):
            self.mem[idx + i] = v0[i]
            self.mem[idx + 3 + i] = v1[i]
            self.mem[idx + 6 + i] = v2[i]
        self.mem[idx + 9] = prim_id & 0xFFFFFFFF
        self.mem[idx + 10] = geom_id & 0xFFFFFFFF
        self.mem[idx + 11] = mask & 0xFF
        return idx

    def finalize(self):
        for idx, tnames in getattr(self, "_leaf_patch", []):
            base = self.tris[tnames[0]]
            for i, tn in enumerate(tnames):
                assert self.tris[tn] == base + 12 * i, \
                    f"leaf tris {tnames} not contiguous"
            self.mem[idx + 6] = base
        for idx, lname, rname in getattr(self, "_node_patch", []):
            l = self.nodes[lname]
            r = self.nodes[rname]
            # sibling-adjacent children use the compact right=w6+8 form;
            # otherwise the absolute right child rides in w7[31:16].
            if r == l + 8:
                self.mem[idx + 6] = l
                self.mem[idx + 7] = 0            # right = w6+8
            else:
                self.mem[idx + 6] = l
                self.mem[idx + 7] = (r << 16) & 0xFFFF0000
        return self.mem


# --------------------------------------------------------- traversal -----
def read_node(mem, addr):
    return {
        "mn": [mem[addr], mem[addr + 1], mem[addr + 2]],
        "mx": [mem[addr + 3], mem[addr + 4], mem[addr + 5]],
        "w6": mem[addr + 6],
        "w7": mem[addr + 7],
        "tri_count": mem[addr + 7] & 0xFFFF,
        "right_hi": (mem[addr + 7] >> 16) & 0xFFFF,
    }


def child_addrs(nd):
    left = nd["w6"]
    if nd["right_hi"] != 0:
        right = nd["right_hi"]
    else:
        right = nd["w6"] + 8
    return left, right


def traverse(mem, root, ray):
    """BVH2 closest-hit traversal.  Returns (hit dict or None, nodes,
    tris).  Mirrors the RTL stack discipline: descend near child first,
    push far child; prune by slab vs current t_best."""
    t_best = ray.tmax
    best = None
    nodes = 0
    tris = 0
    stack = [root]
    while stack:
        addr = stack.pop()
        nodes += 1
        nd = read_node(mem, addr)
        if nd["tri_count"] > 0:
            # leaf: test each tri at w6 (SkipTriangles bypasses all tests)
            skip_tris = (ray.flags & 0x100) != 0
            for i in range(nd["tri_count"]):
                ta = nd["w6"] + 12 * i
                if skip_tris:
                    continue
                tris += 1
                v0 = [mem[ta], mem[ta + 1], mem[ta + 2]]
                v1 = [mem[ta + 3], mem[ta + 4], mem[ta + 5]]
                v2 = [mem[ta + 6], mem[ta + 7], mem[ta + 8]]
                prim = mem[ta + 9]
                geom = mem[ta + 10]
                mask = mem[ta + 11] & 0xFF
                if (mask & ray.cull) != 0:
                    continue
                r = tri_hit(ray, v0, v1, v2, ray.tmin, t_best)
                if r is not None:
                    th = b2f_(r["t"])
                    if fcmp_lt(r["t"], t_best):
                        t_best = r["t"]
                        best = {
                            "t": r["t"], "u": r["u"], "v": r["v"],
                            "prim": prim, "geom": geom,
                            "front": 1 if r["front"] else 0,
                        }
                        if (ray.flags & 0x4):   # TerminateOnFirstHit
                            return best, nodes, tris
            continue
        # internal: slab-test both children, order near first
        left, right = child_addrs(nd)
        lnd = read_node(mem, left)
        rnd = read_node(mem, right)
        lhit, lt = aabb_slab(ray, lnd["mn"], lnd["mx"], t_best)
        rhit, rt = aabb_slab(ray, rnd["mn"], rnd["mx"], t_best)
        if lhit and rhit:
            if fcmp_lt(rt, lt):
                stack.append(left); stack.append(right)
            else:
                stack.append(right); stack.append(left)
        elif lhit:
            stack.append(left)
        elif rhit:
            stack.append(right)
        # neither -> prune both
    return best, nodes, tris


# ------------------------------------------------------------- emit ------
def emit_svh(path, mem, rays, results):
    """mem: list of u32.  rays: list of dicts.  results: list of dicts."""
    out = []
    out.append("// Auto-generated by gen_rt_golden.py — do not edit.")
    n = len(mem)
    out.append(f"localparam int MEM_WORDS = {n};")
    out.append("localparam logic [31:0] MEM_INIT [0:%d] = '{" % (n - 1))
    # pack 4 per line for readability
    for i in range(0, n, 4):
        chunk = mem[i:i + 4]
        out.append("  " + ", ".join(f"32'h{w:08X}" for w in chunk) + ",")
    out.append("};")
    # rays
    nr = len(rays)
    out.append(f"localparam int N_RAYS = {nr};")
    fields = ["org0", "org1", "org2", "d0", "d1", "d2",
              "tmin", "tmax", "flags", "cull", "root"]
    for f in fields:
        out.append(f"localparam logic [31:0] RAY_{f.upper()} [0:{nr-1}] = '{{")
        for i, r in enumerate(rays):
            out.append(f"  32'h{r[f]:08X},")
        out.append("};")
    # expected results
    out.append(f"localparam logic [31:0] EXP_HITV  [0:{nr-1}] = '{{")
    for r in results:
        out.append(f"  32'h{r['hit_valid']:08X},")
    out.append("};")
    for f in ["t", "u", "v", "prim", "geom"]:
        out.append(f"localparam logic [31:0] EXP_{f.upper()}  [0:{nr-1}] = '{{")
        for r in results:
            out.append(f"  32'h{r[f]:08X},")
        out.append("};")
    out.append(f"localparam logic [15:0] EXP_FRONT [0:{nr-1}] = '{{")
    for r in results:
        out.append(f"  16'h{r['front']:04X},")
    out.append("};")
    out.append(f"localparam logic [31:0] EXP_NODES [0:{nr-1}] = '{{")
    for r in results:
        out.append(f"  32'h{r['nodes']:08X},")
    out.append("};")
    out.append(f"localparam logic [31:0] EXP_TRIS  [0:{nr-1}] = '{{")
    for r in results:
        out.append(f"  32'h{r['tris']:08X},")
    out.append("};")
    # Verilator rejects a trailing comma before '}' in an assignment pattern:
    # drop the comma on the element line immediately preceding each '};'.
    fixed = []
    for i, ln in enumerate(out):
        if ln.rstrip().endswith(",") and i + 1 < len(out) \
                and out[i + 1].strip() == "};":
            ln = ln.rstrip()[:-1]
        fixed.append(ln)
    with open(path, "w", newline="\n") as fh:
        fh.write("\n".join(fixed) + "\n")
    print(f"wrote {path}: {n} mem words, {nr} rays")


# ============================================================ scenes ======
def _tri_z(bvh, name, z, x0, y0, x1, y1, x2, y2, prim, geom, mask):
    """triangle helper: verts (x,y,z) floats -> f32 words."""
    v0 = [f32(x0), f32(y0), f32(z)]
    v1 = [f32(x1), f32(y1), f32(z)]
    v2 = [f32(x2), f32(y2), f32(z)]
    return bvh.add_tri(name, v0, v1, v2, prim, geom, mask)


def _aabb_of(verts):
    xs = [v[0] for v in verts]; ys = [v[1] for v in verts]
    zs = [v[2] for v in verts]
    mn = [f32(min(xs)), f32(min(ys)), f32(min(zs))]
    mx = [f32(max(xs)), f32(max(ys)), f32(max(zs))]
    return (mn, mx)


def _aabb_tri_z(z, x0, y0, x1, y1, x2, y2):
    return _aabb_of([[x0, y0, z], [x1, y1, z], [x2, y2, z]])


def build():
    """Build the shared memory image + the ray list; return
    (bvh, rays, results).  Each ray dict carries org/d/tmin/tmax/flags/
    cull/root plus the scene key for the TB's per-case grouping."""
    bvh = BVH()
    rays = []

    # ---- S1: single-triangle leaf -------------------------------------
    # z=2 plane right triangle covering (0.25,0.25); CCW from +z so a +z
    # ray sees its BACK face (front=0) and a -z ray sees FRONT (front=1).
    _tri_z(bvh, "s1_t0", 2.0, 0, 0, 1, 0, 0, 1, prim=11, geom=5, mask=0xFF)
    mn, mx = _aabb_tri_z(2.0, 0, 0, 1, 0, 0, 1)
    bvh.add_node("s1_root", mn, mx, tri_names=["s1_t0"])
    S1 = bvh.nodes["s1_root"]

    # ---- S2: watertight unit square (two tris, shared diagonal) --------
    _tri_z(bvh, "s2_t0", 0.0, 0, 0, 1, 0, 1, 1, prim=101, geom=7, mask=0xFF)
    _tri_z(bvh, "s2_t1", 0.0, 0, 0, 1, 1, 0, 1, prim=102, geom=7, mask=0xFF)
    mn, mx = _aabb_of([[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0]])
    bvh.add_node("s2_root", mn, mx, tri_names=["s2_t0", "s2_t1"])
    S2 = bvh.nodes["s2_root"]

    # ---- S3: 3-level BVH, on-axis tris z={5,2,3.5} + off-axis culled ----
    # root -> {nA,nB}; nA -> {leafZ5, leafZ2}; nB -> {leafZ35, leafOff}
    # leafOff sits at x~50 (its AABB is missed -> whole nB branch culled
    # once t_best=2 is found, proving AABB culling).
    _tri_z(bvh, "s3_t5", 5.0, 0, 0, 2, 0, 0, 2, prim=205, geom=9, mask=0xFF)
    _tri_z(bvh, "s3_t2", 2.0, 0, 0, 2, 0, 0, 2, prim=202, geom=9, mask=0xFF)
    _tri_z(bvh, "s3_t35", 3.5, 0, 0, 2, 0, 0, 2, prim=203, geom=9, mask=0xFF)
    _tri_z(bvh, "s3_toff", 8.0, 50, 50, 52, 50, 50, 52,
           prim=208, geom=9, mask=0xFF)
    # node addrs: internal first then leaves is fine (finalize picks the
    # absolute-right encoding when children aren't adjacent).
    n5 = bvh.add_node("s3_l5", *_aabb_tri_z(5.0, 0, 0, 2, 0, 0, 2),
                      tri_names=["s3_t5"])
    n2 = bvh.add_node("s3_l2", *_aabb_tri_z(2.0, 0, 0, 2, 0, 0, 2),
                      tri_names=["s3_t2"])
    n35 = bvh.add_node("s3_l35", *_aabb_tri_z(3.5, 0, 0, 2, 0, 0, 2),
                       tri_names=["s3_t35"])
    noff = bvh.add_node("s3_loff", *_aabb_tri_z(8.0, 50, 50, 52, 50, 50, 52),
                        tri_names=["s3_toff"])
    # level-1 internal nodes
    mnA = [f32(0.0), f32(0.0), f32(2.0)]
    mxA = [f32(2.0), f32(2.0), f32(5.0)]
    nA = bvh.add_node("s3_nA", mnA, mxA, left_name="s3_l5", right_name="s3_l2")
    mnB = [f32(0.0), f32(0.0), f32(3.5)]
    mxB = [f32(52.0), f32(52.0), f32(8.0)]
    nB = bvh.add_node("s3_nB", mnB, mxB, left_name="s3_l35", right_name="s3_loff")
    # root
    mnR = [f32(0.0), f32(0.0), f32(2.0)]
    mxR = [f32(52.0), f32(52.0), f32(8.0)]
    nR = bvh.add_node("s3_root", mnR, mxR, left_name="s3_nA", right_name="s3_nB")
    S3 = nR

    # ---- S4: TerminateOnFirstHit scene — 1 leaf, far tri then near tri --
    # tri0 at z=5 (far, tested first), tri1 at z=2 (near).  Both cover the
    # ray xy.  TOFH returns tri0's t=5; closest-hit returns tri1's t=2.
    _tri_z(bvh, "s4_tfar", 5.0, 0, 0, 2, 0, 0, 2, prim=401, geom=4, mask=0xFF)
    _tri_z(bvh, "s4_tnear", 2.0, 0, 0, 2, 0, 0, 2, prim=402, geom=4, mask=0xFF)
    mn, mx = _aabb_of([[0, 0, 2], [2, 0, 2], [0, 2, 5]])
    bvh.add_node("s4_root", mn, mx, tri_names=["s4_tfar", "s4_tnear"])
    S4 = bvh.nodes["s4_root"]

    mem = bvh.finalize()

    def R(org, d, tmin=0.0, tmax=100.0, flags=0, cull=0, root=S1, case=0):
        rays.append({
            "org": [f32(v) for v in org],
            "d": [f32(v) for v in d],
            "tmin": f32(tmin), "tmax": f32(tmax),
            "flags": flags, "cull": cull, "root": root, "case": case,
        })

    # ============================ CASE 1 rays ============================
    # center hit: t=2, u=v=0.25
    R([0.25, 0.25, 0.0], [0, 0, 1], root=S1, case=1)
    # outside miss (xy far outside triangle)
    R([5.0, 5.0, 0.0], [0, 0, 1], root=S1, case=1)
    # t_min clip: hit at t=2 but tmin=3 -> miss
    R([0.25, 0.25, 0.0], [0, 0, 1], tmin=3.0, root=S1, case=1)
    # t_max clip: hit at t=2 but tmax=1.5 -> miss
    R([0.25, 0.25, 0.0], [0, 0, 1], tmax=1.5, root=S1, case=1)
    # oblique hit still lands inside
    R([0.5, 0.1, -1.0], [0.0, 0.0, 1.0], root=S1, case=1)

    # ============================ CASE 2 rays ============================
    # 16 watertight rays along the shared diagonal x==y of the unit square.
    # Axis-aligned rays (dir=(0,0,+-1)) land EXACTLY on x==y (dir_xy=0 ->
    # x_hit==org_x==org_y bit-exact): the strongest edge/vertex probes.
    # Oblique rays keep org_x==org_y and dir_x==dir_y so the ray stays in
    # the plane x==y for all t (x_hit==y_hit bit-exact); slopes/magnitudes
    # are chosen so the z=0 crossing stays inside [0,1].
    axis_s = [0.0, 0.1, 0.25, 1.0/3.0, 0.5, 0.7, 0.9, 1.0]
    for i, s in enumerate(axis_s):
        if i % 2 == 0:      # from below, +z
            R([s, s, -1.0], [0, 0, 1], root=S2, case=2)
        else:               # from above, -z
            R([s, s, 1.0], [0, 0, -1], root=S2, case=2)
    # oblique: dir=(a,a,dz); z0=+-0.5 -> t_cross=0.5 -> x_hit = s + a*0.5.
    # pick a=0.04 -> delta 0.02; s spread so s+0.02 stays <= ~0.97.
    obl = [(0.05, -0.5, 1.0), (0.2, 0.5, -1.0), (0.45, -0.5, 1.0),
           (0.6, 0.5, -1.0), (0.8, -0.5, 1.0), (0.9, 0.5, -1.0),
           (0.95, -0.5, 1.0), (0.02, 0.5, -1.0)]
    for (s, z0, dz) in obl:
        R([s, s, z0], [0.04, 0.04, dz], root=S2, case=2)

    # ============================ CASE 3 rays ============================
    # closest-hit: z=2 triangle -> t=2.0 (prim 202); off-axis branch culled.
    R([0.5, 0.5, 0.0], [0, 0, 1], root=S3, case=3)
    # a ray that misses the whole BVH (above the geometry)
    R([0.5, 0.5, 20.0], [0, 0, 1], root=S3, case=3)

    # ============================ CASE 4 rays ============================
    # CullBackFacing (0x10) on s1: +z ray is a BACK face (front=0) -> culled
    R([0.25, 0.25, 0.0], [0, 0, 1], flags=0x10, root=S1, case=4)
    # CullBackFacing but ray sees FRONT (-z) -> still hits
    R([0.25, 0.25, 4.0], [0, 0, -1], flags=0x10, root=S1, case=4)
    # CullFrontFacing (0x20): +z ray is BACK -> not culled -> hits
    R([0.25, 0.25, 0.0], [0, 0, 1], flags=0x20, root=S1, case=4)
    # CullFrontFacing but ray sees FRONT (-z) -> culled -> miss
    R([0.25, 0.25, 4.0], [0, 0, -1], flags=0x20, root=S1, case=4)
    # SkipTriangles (0x100): bypasses all tri tests -> miss
    R([0.25, 0.25, 0.0], [0, 0, 1], flags=0x100, root=S1, case=4)
    # CullMask: s1 tri mask=0xFF; cull=0x01 -> (0xFF&1)!=0 -> skip -> miss
    R([0.25, 0.25, 0.0], [0, 0, 1], cull=0x01, root=S1, case=4)
    # CullMask=0 -> tri tested -> hit
    R([0.25, 0.25, 0.0], [0, 0, 1], cull=0x00, root=S1, case=4)
    # TerminateOnFirstHit (0x4) on s4: returns FIRST tri (far z=5), not
    # the closest (near z=2).
    R([0.5, 0.5, 0.0], [0, 0, 1], flags=0x4, root=S4, case=4)
    # same ray without the flag -> closest hit t=2 (near tri)
    R([0.5, 0.5, 0.0], [0, 0, 1], flags=0x0, root=S4, case=4)

    # ---- run traversal, collect results -------------------------------
    results = []
    for r in rays:
        ray = Ray(r["org"], r["d"], r["tmin"], r["tmax"],
                  r["flags"], r["cull"])
        best, nodes, tris = traverse(mem, r["root"], ray)
        if best is None:
            results.append({
                "hit_valid": 0, "t": 0, "u": 0, "v": 0,
                "prim": 0, "geom": 0, "front": 0,
                "nodes": nodes, "tris": tris,
            })
        else:
            results.append({
                "hit_valid": 1, "t": best["t"], "u": best["u"],
                "v": best["v"], "prim": best["prim"],
                "geom": best["geom"], "front": best["front"],
                "nodes": nodes, "tris": tris,
            })
        r["nodes"], r["tris"] = nodes, tris
        r["hit"] = best is not None
    return mem, rays, results


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "rt_golden.svh"
    mem, rays, results = build()
    # flatten ray fields into emit format
    erays = []
    for i, r in enumerate(rays):
        erays.append({
            "org0": r["org"][0], "org1": r["org"][1], "org2": r["org"][2],
            "d0": r["d"][0], "d1": r["d"][1], "d2": r["d"][2],
            "tmin": r["tmin"], "tmax": r["tmax"],
            "flags": r["flags"], "cull": r["cull"], "root": r["root"],
        })
    # tag each result with its case for the TB (encoded in hit_valid high
    # bits is messy; instead emit a parallel CASE array)
    emit_svh(out, mem, erays, results)
    # emit a CASE index array + per-ray node/tri already in EXP_NODES/TRIS
    # (case boundaries are fixed in the TB by N-rays-per-case).
    # Print a readable summary for review.
    for i, (r, res) in enumerate(zip(rays, results)):
        hv = res["hit_valid"]
        line = (f"ray{i:02d} case{r['case']} root={r['root']:3d} "
                f"hit={hv} nodes={res['nodes']} tris={res['tris']}")
        if hv:
            line += (f" t={sm.b2f(res['t']):.4f} u={sm.b2f(res['u']):.4f} "
                     f"v={sm.b2f(res['v']):.4f} prim={res['prim']} "
                     f"geom={res['geom']} front={res['front']}")
        print(line)


if __name__ == "__main__":
    main()
