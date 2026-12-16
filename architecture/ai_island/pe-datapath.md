# PE dot-product datapath — `pe_dot` / `pe_dot_pipe` / `pe_dot_float` / `pe_dot_float_pipe` / `fp_*`

The leaf arithmetic every GEMM MAC funnels through. Five modules cover the integer
and floating dot product, in combinational and pipelined forms, plus a
non-synthesizable `real` reference. This is where the numeric-format story lives.

## 1. `g6lc_ai_pe_dot` — combinational integer dot (INT8 / packed INT4)

```
sum = sum_{lane} (valid[lane] ? a[lane]*b[lane] : 0)
```

Pure combinational, synthesizable. `Lanes` is the 8-bit replication unit; the tree
is sized for `2·Lanes` products because **INT4 unpacks two 4-bit signed operands
per byte** (upper half zeroed for 8-bit formats — INT8/FP8/BF16/FP16/FP32 all use
one byte). `numfmt_i[2:0]` selects the unpacking.

**The reduction is a balanced TREE, depth `ceil(log2(2·Lanes))`, not a chain.** The
first version used `partial[l+1] = partial[l] + prod[l]` — 256 carry-propagate adds
in one path at `PeLanes=256` (~25 ns ⇒ ~39 MHz vs the 1 GHz island clock). The tree
is depth 8 at `Lanes=256`, ~30× less. **Bit-identical by construction:** two's-
complement wrapping addition is *associative*, so regrouping cannot change the
result even on overflow — the GEMM goldens are the regression, not a smoke test.
(`architecture/ai-matrix/numeric-formats-datapath.md` has the bandwidth analysis.)

**Measured cost:** ~130 structural FO4 at `Lanes=256` — one 8×8 multiply + nine
carry-propagate adds behind it. That is a ~385 MHz island on a 20 ps/FO4 process
against the 2 GHz the 2.048 TOPS nameplate assumes. **This is why the integer path
needed pipelining** (the float path already had it).

## 2. `g6lc_ai_pe_dot_pipe` — the registered integer dot (live PeLanes cell)

Same function, pipelined so a register sits between every pair of adder levels and
the multiply is two stages. **`LATENCY = LEVELS + 5`** where
`NP = 2·Lanes` product slots (INT4 fills both halves per byte) and
`LEVELS = $clog2(NP) = $clog2(2·Lanes)` — so for `Lanes=256`, `LEVELS=9`,
`LATENCY=14`, equivalently `$clog2(Lanes)+6` (enforced by an `assert`, not just a
comment). The float pipe uses `LEVELS = $clog2(Lanes)`; the two are engineered to
return on the **same sampled edge** (`$clog2(Lanes)+6`, acceptance = edge 1) so the
sequencer's single metadata shift register and `dot_pending` counter serve both —
one dot per cycle once filled.

Stages:
- **M1** — per-product partial-product *rows* of the two half products
  (`pp_lo[r] = b[3:0][r] ? (a<<r) : 0`, `pp_hi[r]` likewise with the Baugh-Wooley
  sign row), registered as rows: an AND level behind operand unpack, **no carry
  chain**.
- **M2** — two 4-operand sums `p_lo`, `p_hi`, registered.
- **M3** — `p = p_lo + (p_hi<<4)` masked by lane valid: the exact 16-bit signed
  product (`a·b = a·b_lo + 16·a·b_hi`).
- **T1..Tk** — balanced signed adder tree, one level per stage, operands growing
  one bit per level (`16+level`); `k = $clog2(2·Lanes)`.
- **O1** — sign-extend to the 32-bit wrapped sum; one output register.

**Bit-identity:** `2·Lanes` products of magnitude ≤ 2¹⁴ never exceed `2^(14+k) ≤
2^24` for `Lanes ≤ 512`, so the narrow growing-width tree computes the same
mathematical sum and its sign-extension equals the 32-bit wrapped result. INT4
unpacking is identical to the combinational module — the GEMM goldens regress it.

**Timing:** longest reg→reg cone is one 8×4 signed multiply (M1) or one `(16+k)`-bit
add (Tk) — ~10 FO4 vs ~130 for the combinational cell. Area: tree registers are
`2·Lanes·(16..16+k)` bits, not `2·Lanes·32`.

## 3. `g6lc_ai_pe_dot_float` — combinational block-floating-point dot

```
FP8 E4M3/E5M2, FP16, BF16, FP32 → sum_{lane} widen(a)·widen(b)
```

**Block-floating-point reduction:**
1. decode each element → `(sign, mantissa, exponent)`;
2. multiply → `(sign, product_mantissa, product_exponent)`;
3. pick the most-negative product exponent as the **block exponent**;
4. shift each product mantissa to that block, sum in a wide integer tree;
5. convert the integer sum + block exponent to **IEEE-754 binary32, rounded
   nearest-even once** at the end.

Not identical to sequential f32 rounding for arbitrary operands — it is the natural
first *parallel* implementation. Kept behind the live INT8/INT4 mask and gated by
`island_top`'s grant/impl checks. **TODO:** at `Lanes=256` this single-cycle path
must be pipelined (decode/multiply → block-exponent → align → multi-stage tree →
normalise/round); the sequencer's one-cycle `sum_q` assumption needs a `valid`
handshake once dot latency > 1 cycle. See `numeric-formats-datapath.md`.

## 4. `g6lc_ai_pe_dot_float_pipe` — the pipelined float dot (Lanes=256 target)

Output valid on sampled edge `$clog2(P2)+6` counting acceptance as edge 1 — i.e.
`LATENCY = LEVELS+5 = $clog2(Lanes)+5` cycles after `start_i` (`P2 = next_pow2(Lanes)`);
one dot per cycle once filled. Stages:

```
S0 decode per lane + capture format/lane-valid
S1 multiply registered operands per lane
S2 reduce product exponents → block exponent + NaN/Inf detect
S3 align each product mantissa to the block exponent
S4..S(4+LEVELS-1) balanced signed adder tree, one level per cycle
final   convert (sign,mantissa,exponent) → RNE FP32
```

- **r94:** the min-exponent search is pre-reduced in groups of `EXP_GROUP_SIZE`
  lanes during S1 (inside the multiply window); S2's tree walks only group roots.
- **r127-ab:** rebalanced the exponent-min tree across the S1/S2 boundary — the
  tree is `LEVELS` deep; the r94 cap of 3 left S2 walking a `(LEVELS−3)`-level tail
  that dominated the stage (80 FO4 at `Lanes=512`/`LEVELS=9`). S1's makespan is set
  by the per-lane FP multiply, not the exponent cone.

This is the **block-floating-point model the va-turbo windowed-kappa bound is
written against**: each reduction step picks its own block exponent, aligns into a
640-bit integer, reduces *exactly*, rounds once — so intra-window cancellation is
free and a K-dot carries `ceil(K/window)` roundings, not K (see `va-turbo.md` §2).

## 5. `g6lc_ai_fp_dot` / `g6lc_ai_fp_mac` — the non-synthesizable reference + FP MAC

- **`fp_dot`** — `real`-arithmetic simulation reference (`unpack_f32`/`pack_f32`,
  decode by width: E4M3/E5M2 share 8-bit, FP16/BF16 share 16-bit, accumulate in
  binary32). **`real` is not a synthesizable MAC** — instantiated only behind
  `FP_REAL_MODEL` under `pragma translate_off`. The live island does not
  instantiate it; a mask bit naming a float format is not this module.
- **`fp_mac`** — `IslandFpEn`-gated FP MAC `{req_valid/ready, numfmt, a,b,acc →
  result_valid/ready, result, flags, error, busy}`. While the wrapper parameter
  defaults to `FpPipeRegs=3`, hyp8 `fpnew_fma` implements a **fixed 10-stage CSA
  pipeline (`FP_LAT=10`, total wrapper latency `2·10 + 2 = 22` cycles)**, verified
  bit-exact on values and IEEE flags across all 8 format encodings (141k patterns,
  40k transactions). The `gen_enabled` block elaborates only when
  `IslandFpEn && MatrixEn && Queues>0`.

## 6. `g6lc_ai_gemm_fp32_add` / `_p3` — float accumulate

The GEMM accumulate leaf (r127): `align_q` + add — aligns the FP32 accumulator and
incoming sum to a common exponent before the fold. `_p3` is the timing-decomposed
variant used by `gemm_seq`'s `ST_LC`/r22 accumulate stages; **qualification-gated**
(enable only after the accumulate edge is qualified — see the module header).

## 7. Numeric-format coverage

`numfmt_i[2:0]` = `AI_FMT_*`: `INT=0, INT4=1, SP24=2(refused), Fp8E4m3=3, Fp8E5m2=4,
Fp16=5, Bf16=6, Fp32=7`. The PE leaf handles INT/INT4 (`pe_dot*`) and the float
codes (`pe_dot_float*`); SP24 (structured 2:4) is refused on every mask
(`AiIslandFastDtypeMask` excludes it). Ungranted format → `ST_BAD_FMT`, never demoted.

## 8. Honest state

- `pe_dot_pipe` (int) and `pe_dot_float_pipe` (float) are the **live-shaped** cells —
  pipelined, bit-identical (int) / RNE-once (float), one dot/cycle.
- `pe_dot`/`pe_dot_float` combinational forms remain as the reference/oracle.
- `fp_dot`/`cluster_set`-FP/`cluster_tile`-FP are **simulation-only** (`real`,
  `translate_off`) — never in the live netlist.
- All FO4 numbers are **structural estimates** (`// order expect:` + OpenSTA seeds),
  not STA closure — see `state-and-verification.md`.
