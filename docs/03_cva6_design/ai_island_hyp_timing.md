# Experimental AI-island timing and transaction ownership

The GSys LibreCore r31–r39 timing pass applies to the experimental APU overlay
under `build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/`. Production
`corev_apu/` remains the architectural reference. The source, caller and gate
record is `analysis/nine-module-r31-r39.md` in that overlay; its JSON companion
links the reported paths to their operators and direct caller connections.

## Hyp8 fixed-format widening and PMU rates

The standalone FP32 MAC now widens E4M3, E5M2 and binary16 in parallel.
Each possible leading bit of a subnormal selects a constant exponent and
fixed fraction wiring. This trades replicated logic and activity for a
shorter path without moving the multiply/add handshake or adding state.
BF16 and FP32 still pass through without quieting NaNs. The independent
package function remains the reference, not the implementation under test.

`yosys -Q -s verif/tb/ai_island/hyp8_fp_widen.ys` from the repo root checks
value, signaling-NaN and valid for unconstrained raw and format inputs.
The remote `hyp8-w16-part7v-widen` proof passed (46,266 variables and
126,126 clauses). The separate `ai_fp_dot_align_160b_comb` proof passed
in `hyp8-w16-part7t-ai-formal` (37,528 variables and 103,453 clauses).
Neither proof covers the entire MAC pipeline or the PMU divider.

The PMU scales by bits of the 32-bit clock frequency and 1000. The scale
phase visits at most 32 bits; a six-bit iteration counter cannot represent
the former bound of 64. Use its low five bits as the table index only
when scaling. `hyp8-w16-part7r-pmu-gemm-70202516` checked the wide case
and 272 descriptor rate examples through the end of division. The earlier
eight-step PMU miter does not reach that point.

These changes preserve the existing enable, clock, reset, scan, SRAM and
software interfaces. No new ISA, CSR, config field or device-tree entry
is involved. The MAC is a separate leaf, not an MC8 execution witness.
Physical timing, fanout, power and area still need backend measurements.

## MC8 structural screen

Run `verif/regress/remote/hyp8/screen_mc8_fo4.py mc-param-map.json NEW_DIR
--tool PATH_TO_SV_TIMING` with the checkpoint configuration described in
[the qualification record](../../verif/regress/remote/hyp8/AI_MC8.md).
The part7v screen covered 653 flist sources and 22 independent leaves.
All 2,065 single-cycle AI module-local estimates are below 20 FO4, peaking
at 19.804355 in `g6lc_ai_inval_queue`. The MAC fell from 31.55 to about
17.22; the aligner and PMU rate logic measure 6.4 and 9.0 respectively.

The full screen **fails**: 611/22,178 module-local paths (peak 97.85)
and 526/1,004 cross-module estimates (peak 119.3) reach 20 FO4. The
MAC/FMA estimate alone is 27.75. The HPDcache CMO priority rewrite keeps
refill ahead of invalidate without adding state, but the adjacent min/max
bundle now screens at 25.5; the AMO ALU remains at 32.89. These are not
STA results. Board SHA-256:
`e9d8cd5e71c22d190c7a8288161693f66e6b00429e304b0bbbef4bf945341d04`.

## Pipeline contracts

- Floating dot decode occupies a new registered stage. The integer result and
  GEMM tag pipelines gain the matching cycle; issue throughput stays one per cycle.
- C-bank seed responses are captured before bank selection. Store-fetch cadence
  and the two-set FP32 accumulator recurrence retain their existing contracts.
- Policy ranking has a separate decision stage. Descriptor byte-tail arithmetic
  uses the existing sequential-multiply window. Published policy cost estimates
  remain distinct from the evaluator's actual elapsed cycles.
- Integer and floating reductions use explicit arithmetic trees. Normalization
  factors common result fields without changing the align/normalize interface.
- A two-entry AW admission buffer retains ownership until its descriptors enter
  the invalidation queue. Deferred B credits cover responses arriving before that
  transfer. Idle includes the admission slots and deferred credits.

## Shared AXI response ownership

The island request mux prioritizes completion stores, GEMM and descriptor fetch.
The response presented to each client is qualified by the same selection. An
inactive client's input skid can otherwise capture a valid response even though
its READY is absent from the selected master request. That captured descriptor
response can later be consumed as a GEMM operand.

The r39 counterexample contains two descriptor-ID responses consumed by GEMM
before its first GEMM-ID response. The repaired routing prevents those captures.
This is the island's serialized-client contract; a general interconnect with
concurrent owners needs transaction/ID-based response routing.

With DMA invalidation enabled, completion publication also waits for the write
responses and corresponding invalidations to drain. The island DMA bench tracks
B completion by cache line and checks that the final invalidation covers each
line's last completed write before a completion becomes visible.

## Evidence and limits

`verif/regress/remote/run_ai_hyp_gemm_review.py` packages a hash-checked source
closure and runs selected cases on the qualified private Verilator runtime.
The island fixture supports its normal geometry and a small 8×8×8 geometry,
with DMA invalidation independently enabled. Separate dot-product, policy,
protocol and FP32 reference checks cover their respective interfaces.

The frozen delay-v45 reports are structural screening measurements. In
particular, generated reduction levels are not fully composed into complete
operand-to-result arrivals. Module maxima, path counts and independent-LHS
bundles do not establish physical timing closure. Synthesis, area/power, DFT,
full-core/Linux and physical timing qualification require separate evidence.

These transforms add no ISA encoding, CSR, DTS requirement, clock domain or
memory-macro interface. Added state uses the existing asynchronous active-low
reset and existing testmode/clock conventions. Decode/seed registers, queue
credits and parallel arithmetic are area/power trade-offs for backend review.

## r40/r41 subcode and GEMM reductions

The r40 policy-subcode pass moves the index-to-shape geometry into a
SHAPE preparation state and computes the winning threshold at RANK in
parallel (`subcode-gemm-r40-r41-results.json`): **44.55 → 30.40** FO4,
43/67 → 31/81 over-budget paths. The shared multiplier's completion is
now qualified by pending/owned state, so a cancelled evaluation cannot
consume the previous job's product; an abort may wait for outstanding
multiplier work to drain. The fixed 32-cycle cost-model charge remains
a separate accounting term — SHAPE adds one cycle per candidate, and
the actual evaluator latency is longer than the model credit.

The r41 GEMM pass bounds the receive count arithmetic
(`receive_room_n`/`receive_limit`/`receive_fits`) and replaces the
C-bank read-mux priority loops with an indexed wiring table;
**46.95 → 38.70**, 196/378 → 194/392. Cache-hit publication, the
store-fetch cadence and the invalidation barrier are unchanged.

The current island leaves the subcode result ports unconnected; the
completed-result oracle that verifies them is bench-only. These
transforms add no ISA encoding, CSR, DTS requirement, config knob,
clock domain or SRAM-macro interface. All values remain structural
screening estimates, and the aggregate verification gate is open
(rc=1: missing hyp config package, default core smokes, synth
command).
