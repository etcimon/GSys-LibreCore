#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""gen_dmprog.py — emit the g6lc_apu_shwave Determinant/MatrixInverse
micro-program (include/g6lc_apu_dmprog.svh).

The shwave DM engine is a tiny stored-program sequencer stepped from
W_DMS.  Each 30-bit instruction is

    {op[4:0], dst[6:0], sa[5:0], sb[5:0], sc[5:0]}

Source id space:

    0..15   dtm flat (staged matrix element m[c][r] = id c*4+r,
            plus scratch temps not covered by the operand set)
    16..27  t0..t2 scalar temps (16 + t*4; comp 0 only)
    28..43  dres result words (inverse cofactors)
    60      fp32 1.0    61  fp32 0.0

Destination id space:

    0..15   dtm flat
    16..27  t0..t2 scalar temps
    28..43  dres result words
    44..47  wb[0..3]  (the determinant writes 44 = wb comp 0)

ops: 0 HALT, 1 MUL(a*b), 2 MULN((-a)*b), 3 ADD(b+c), 4 SUB(b-c),
     5 FMA(a*b+c), 6 FMAN((-a)*b+c), 7 DIV(a/b), 8 MOV(a) —
all scalar per lane (the engine runs with ncomp=1).

The generator mirrors spirv_model.py's detn()/matinv() op ordering
*exactly* — plain fmul/fadd/fsub/fdiv, no fused ops, column-major:

    det2 = fsub(fmul(m00,m11), fmul(m01,m10))
    detN = fmul(m[0][0], minor(0,0));
           acc = fsub(acc, fmul(m[j][0], minor(0,j)))  for odd j
           acc = fadd(acc, fmul(m[j][0], minor(0,j)))  for even j
    inv  = fdiv(1, detn(m));
           inv[r][i] = fmul(sgn * minor(i, r), invdet)

usage: gen_dmprog.py > ../include/g6lc_apu_dmprog.svh
       gen_dmprog.py --check   # freshness gate: exit 1 on drift
                               # (wired as the run-apu-regress.sh unit
                               # suite `shwave-dmprog`)
"""

OPS = dict(HALT=0, MUL=1, MULN=2, ADD=3, SUB=4, FMA=5, FMAN=6,
           DIV=7, MOV=8)

T0 = 16                          # flat ids of the scalar temps t0..t2
DRES = 28                        # dres flat base
WB0 = 44                         # wb comp0 destination
ONE, ZERO = 60, 61               # source-space constants


def emit(prog, op, dst, sa=0, sb=0, sc=0):
    prog.append((OPS[op] << 25) | (dst << 18) | (sa << 12) |
                (sb << 6) | sc)


class Gen:
    def __init__(self, prog, elems):
        self.prog = prog
        # temp pool: t0..t2 flat ids then any dtm id outside the live
        # matrix-element set (elements stay read-only for the whole op)
        self.pool = [i for i in range(16, 28)]
        self.pool += [i for i in range(16) if i not in elems]

    def alloc(self):
        if not self.pool:
            raise AssertionError('temp overflow')
        return self.pool.pop(0)

    def release(self, t):
        if t >= 16 or t not in self.pool:
            self.pool.insert(0, t)

    def det2_pair(self, a00, a01, a10, a11):
        """Exact det2 = fsub(fmul(a00, a11), fmul(a01, a10))."""
        t0 = self.alloc()
        t1 = self.alloc()
        emit(self.prog, 'MUL', t0, a00, a11)
        emit(self.prog, 'MUL', t1, a01, a10)
        emit(self.prog, 'SUB', t0, 0, t0, t1)
        self.release(t1)
        return t0

    def det3_from_2x2(self, top_row, pair_cache, cols3):
        """Exact det3 expanding along top_row using precomputed 2x2 sub-dets
        pair_cache[(ca, cb)] for the bottom two rows (100% bit-exact to det_prog!)."""
        c0, c1, c2 = cols3
        pairs = ((c1, c2), (c0, c2), (c0, c1))
        acc = None
        for j, (pa, pb) in enumerate(pairs):
            t = self.alloc()
            emit(self.prog, 'MUL', t, top_row[j], pair_cache[(pa, pb)])
            if acc is None:
                acc = t
            else:
                emit(self.prog, 'SUB' if j & 1 else 'ADD', acc, 0, acc, t)
                self.release(t)
        return acc

    def det_prog(self, elems, n):
        """elems[c][r] = flat source id of m[c][r]; returns the temp id
        holding det (comp0 scalar)."""
        if n == 1:
            return elems[0][0]
        if n == 2:
            return self.det2_pair(elems[0][0], elems[0][1], elems[1][0], elems[1][1])
        if n == 4:
            # Bit-exact 2x2 sub-determinant CSE for rows {2,3}: computes 6 2x2 dets ONCE instead of 12!
            p23 = {(a, b): self.det2_pair(elems[a][2], elems[a][3], elems[b][2], elems[b][3])
                   for a in range(4) for b in range(a + 1, 4)}
            acc = None
            for j in range(4):
                cols3 = [c for c in range(4) if c != j]
                mj = self.det3_from_2x2([elems[c][1] for c in cols3], p23, cols3)
                t = self.alloc()
                emit(self.prog, 'MUL', t, elems[j][0], mj)
                self.release(mj)
                if acc is None:
                    acc = t
                else:
                    emit(self.prog, 'SUB' if j & 1 else 'ADD', acc, 0, acc, t)
                    self.release(t)
            for v in p23.values():
                self.release(v)
            return acc
        acc = None
        for j in range(n):
            sub = [[elems[c][r] for c in range(n) if c != j]
                   for r in range(n) if r != 0]
            sg = [[sub[r][c] for r in range(n - 1)]
                  for c in range(n - 1)]               # [col][row]
            mj = self.det_prog(sg, n - 1)
            t = self.alloc()
            emit(self.prog, 'MUL', t, elems[j][0], mj)
            self.release(mj)
            if acc is None:
                acc = t
            else:
                emit(self.prog, 'SUB' if j & 1 else 'ADD',
                     acc, 0, acc, t)                   # acc = acc -/+ t
                self.release(t)
        return acc

    def det(self, n):
        elems = [[c * 4 + r for r in range(n)] for c in range(n)]
        d = self.det_prog(elems, n)
        emit(self.prog, 'MOV', WB0, d)
        emit(self.prog, 'HALT', 0)

    def inv(self, n):
        elems = [[c * 4 + r for r in range(n)] for c in range(n)]
        if n == 4:
            # Bit-exact 2x2 sub-determinant + row-0 cofactor CSE:
            # 1) Cache all 6 2x2 sub-dets of rows {2,3} ONCE (reused by det4, i=0 AND i=1!)
            # 2) Save minor(0,0..3) directly into DRES[0..3] during det4 (0 recomputation for i=0!)
            p23 = {(a, b): self.det2_pair(elems[a][2], elems[a][3], elems[b][2], elems[b][3])
                   for a in range(4) for b in range(a + 1, 4)}
            acc = None
            for r in range(4):
                cols3 = [c for c in range(4) if c != r]
                mj = self.det3_from_2x2([elems[c][1] for c in cols3], p23, cols3)
                emit(self.prog, 'MOV', DRES + r, mj)   # park minor(0, r) in DRES[r]
                t = self.alloc()
                emit(self.prog, 'MUL', t, elems[r][0], mj)
                self.release(mj)
                if acc is None:
                    acc = t
                else:
                    emit(self.prog, 'SUB' if r & 1 else 'ADD', acc, 0, acc, t)
                    self.release(t)
            iv = self.alloc()
            emit(self.prog, 'DIV', iv, ONE, acc)       # iv = 1/det
            self.release(acc)
            # i = 0: scale parked minor(0, r) in-place (4 ops instead of 56!)
            for r in range(4):
                emit(self.prog, 'MULN' if r & 1 else 'MUL', DRES + r, DRES + r, iv)
            # i = 1: rows {0,2,3} reuses the STILL-LIVE p23 cache!
            for r in range(4):
                cols3 = [c for c in range(4) if c != r]
                cof = self.det3_from_2x2([elems[c][0] for c in cols3], p23, cols3)
                emit(self.prog, 'MULN' if (1 + r) & 1 else 'MUL', DRES + 4 + r, cof, iv)
                self.release(cof)
            for v in p23.values():
                self.release(v)
            # i = 2 (rows {0,1,3}) and i = 3 (rows {0,1,2}): cache each 6-pair 2x2 table ONCE!
            for i, (r_top, r_a, r_b) in ((2, (0, 1, 3)), (3, (0, 1, 2))):
                pab = {(a, b): self.det2_pair(elems[a][r_a], elems[a][r_b], elems[b][r_a], elems[b][r_b])
                       for a in range(4) for b in range(a + 1, 4)}
                for r in range(4):
                    cols3 = [c for c in range(4) if c != r]
                    cof = self.det3_from_2x2([elems[c][r_top] for c in cols3], pab, cols3)
                    emit(self.prog, 'MULN' if (i + r) & 1 else 'MUL', DRES + i * 4 + r, cof, iv)
                    self.release(cof)
                for v in pab.values():
                    self.release(v)
            self.release(iv)
            emit(self.prog, 'HALT', 0)
            return
        if n == 3:
            # Bit-exact row-0 cofactor reuse: park minor(0, r) in DRES[r] while computing det3!
            acc = None
            for r in range(3):
                cols2 = [c for c in range(3) if c != r]
                mj = self.det2_pair(elems[cols2[0]][1], elems[cols2[0]][2],
                                    elems[cols2[1]][1], elems[cols2[1]][2])
                emit(self.prog, 'MOV', DRES + r, mj)
                t = self.alloc()
                emit(self.prog, 'MUL', t, elems[r][0], mj)
                self.release(mj)
                if acc is None:
                    acc = t
                else:
                    emit(self.prog, 'SUB' if r & 1 else 'ADD', acc, 0, acc, t)
                    self.release(t)
            iv = self.alloc()
            emit(self.prog, 'DIV', iv, ONE, acc)
            self.release(acc)
            for r in range(3):
                emit(self.prog, 'MULN' if r & 1 else 'MUL', DRES + r, DRES + r, iv)
            for i in (1, 2):
                rows2 = [rr for rr in range(3) if rr != i]
                for r in range(3):
                    cols2 = [c for c in range(3) if c != r]
                    cof = self.det2_pair(elems[cols2[0]][rows2[0]], elems[cols2[0]][rows2[1]],
                                         elems[cols2[1]][rows2[0]], elems[cols2[1]][rows2[1]])
                    emit(self.prog, 'MULN' if (i + r) & 1 else 'MUL', DRES + i * 4 + r, cof, iv)
                    self.release(cof)
            self.release(iv)
            emit(self.prog, 'HALT', 0)
            return
        d = self.det_prog(elems, n)                # det in temp d
        iv = self.alloc()
        emit(self.prog, 'DIV', iv, ONE, d)         # iv = 1/det
        self.release(d)
        for i in range(n):                         # inverse column i
            for r in range(n):                     # inverse row r
                cof = elems[1 - r][1 - i]
                op = 'MULN' if (i + r) & 1 else 'MUL'
                emit(self.prog, op, DRES + i * 4 + r, cof, iv)
        emit(self.prog, 'HALT', 0)


def build():
    prog = []
    bases = {}
    for n in (2, 3, 4):
        bases[f'DET{n}'] = len(prog)
        g = Gen(prog, {c * 4 + r for c in range(n) for r in range(n)})
        g.det(n)
        prog = g.prog
    for n in (2, 3, 4):
        bases[f'INV{n}'] = len(prog)
        g = Gen(prog, {c * 4 + r for c in range(n) for r in range(n)})
        g.inv(n)
        prog = g.prog
    out = []
    out.append('// GENERATED by tools/shader/gen_dmprog.py — do not'
               ' edit')
    out.append('// Determinant/MatrixInverse micro-program for the'
               ' shwave DM engine; mirrors spirv_model.py'
               ' detn()/matinv().')
    for k in sorted(bases, key=lambda k: bases[k]):
        out.append(f'localparam int DM_{k} = {bases[k]};')
    out.append(f'localparam int DMN = {len(prog)};')
    out.append("localparam logic [29:0] DM_PROG [DMN] = '{")
    for i, w in enumerate(prog):
        c = ',' if i + 1 < len(prog) else ''
        out.append(f"    30'h{w:08X}{c}   // [{i}]")
    out.append('};')
    return '\n'.join(out) + '\n'


def main():
    import pathlib
    import sys
    text = build()
    if '--check' in sys.argv[1:]:
        svh = (pathlib.Path(__file__).resolve().parent.parent.parent /
               'include' / 'g6lc_apu_dmprog.svh')
        if not svh.exists() or svh.read_text() != text:
            print(f'FAIL {svh}: stale g6lc_apu_dmprog.svh — regen with'
                  f' tools/shader/gen_dmprog.py')
            return 1
        print(f'PASS {svh.name}: fresh ({text.count(chr(10))} lines)')
        return 0
    sys.stdout.write(text)
    return 0


if __name__ == '__main__':
    import sys
    sys.exit(main())
