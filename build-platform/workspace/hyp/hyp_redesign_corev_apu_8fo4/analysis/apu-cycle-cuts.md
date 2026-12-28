# Hyp8 APU cycle experiments

Use the Hyp8 `verif/run-hyp8-apu.sh` runner. The historical Cut A reference
at `78e066377` is 458,863 wall cycles for 97 raster cases, QSTAT
1350/576/41627/49582. The associated 730,956 interpolation and 12,502
scan cycles are **summed engine occupancy**, not wall time. The width-64
draw references are 4,272 opaque, 13,005 depth, 10,811 blend and 131,054
batch/fault cycles. Compare only identical knobs, workload and QSTAT.

See [Intrinsic scaling after cuts Q/R/S](apu-intrinsic-scaling.md) for the
fixed-port and fixed-pipe controls, AXI counterexamples and next experiments.

## Producer, consumers and memory

* `InterpPipeEn` schedules viewport coordinates on the existing FMA and
  conversion datapaths, overlapping the independent next reciprocal W.
  Division completion remains a dependency before the next vertex.
  Point and line exits retain their primitive-specific setup.
* Four-lane interpolation can use varying writeback to launch independent
  work. Lookahead must not change fragment ordering, per-vertex varyings,
  last-lane quad ownership or batch boundaries. The serial path is the
  compatibility control.
* For `GeomFeEn` and `1 < MpPorts < RastPipes`, pixel engine `p` uses
  `p % MpPorts` on both aperture families; geometry shares ordinary port
  zero for the supported power-of-two counts. Previously only port zero
  was active. Independent round-robin grants hold on a stalled header and
  lock through the final response, including errors. Each stripe adds a
  one-hot owner, priority mask and pending bit, not a response memory.
  Single-port and fully dedicated generate arms are unchanged. Check
  grant-to-payload mux timing separately from cycle throughput.

## Reading results

`fps P M` builds once, runs the correctness corpus and then fresh width-64
processes. `scale` varies P and M together over 1/2/4/8 and widths
32/64/128. Compare `fps 8 1`, `fps 8 4`, `fps 8 8` to isolate port
contention at constant pixel parallelism. `MpPorts` is not the number of
external DMA channels. `SCALE.draw_cycles` includes fill, drain and, for
faults, recovery. `BATCHES.draw_cycles` isolates the initial good draw.

`DRAW_PIPE` gives setup, scan, interpolation, depth, shader wait and merge
state counts. `fs_pending` counts launched waves awaiting completion,
`drain` counts background ROP busy cycles and `mp_stall` counts blocked
ordinary port offers during the draw. They can overlap and must not be
added. Inspect the slowest pixel owner and the separate producer (id P
when P > 1) rather than treating total busy cycles as a frame.
The shader responder is a bench model; the analytical `model` command
is not measured scene FPS. These changes do not alter device discovery,
guest ABI, DTS, clocks or memory permissions. No post-layout claim follows.

## Cuts C and D: measured together

`bash verif/run-hyp8-apu.sh fps 8 8`, Verilator 5.020 with assertions,
97 cases, 70,817 checks, unchanged QSTAT. The comparison uses the
historical Cut A run, not a new isolated per-cut ablation.

| Cycles | Cut A | Hyp8 C+D | Reduction |
| --- | ---: | ---: | ---: |
| Corpus wall | 458863 | 435033 | 5.19% |
| Interpolation, engine sum | 730956 | 686121 | 6.13% |
| Setup, engine sum | 236216 | 167676 | 29.02% |
| Scan, engine sum | 12502 | 12502 | 0% |
| Opaque w64 | 4272 | 4095 | 4.14% |
| Blend w64 | 10811 | 10480 | 3.06% |
| Depth w64 | 13005 | 12646 | 2.76% |
| Batch/fault w64 | 131054 | 123956 | 5.42% |

The initial good batch took 48,809 cycles with both barrier counts zero;
fault recovery passed. Pipe 0 spent 3,311 of 4,095 opaque draw cycles in
interpolation. For blend, 8,481 drain cycles overlap 8,341 interpolation
cycles; the serial merge counter alone (zero) misses that pressure.
The dedicated 8:8 run does not exercise the new grouped arbiter.

`fps 4 2` exercised the grouped path: 97 cases, 70,817 checks, identical
QSTAT and 544,484 cycles. The opaque draw used both ordinary ports
(1,063 / 1,030 accepted beats) and both ROP ports (4,839 / 4,839).
Opaque, blend, depth and batch/fault took 9,958 / 21,321 / 26,546 /
139,596 cycles. Both barriers were zero and fault recovery passed.
Grouped backpressure exposed a false hold assertion on non-owned clear
tiles. Check queue space on every actual enqueue and require an owned
clear to hold when blocked; unowned strips can still skip to completion.

The first Hyp-only compile used the CPU's fixed-latency FPnew datapath.
It elaborated but failed the result-state assertion. The measured builds
use the APU's latency-compatible FMA and converter, not the CPU variants.
Do not reuse the historical whole-board FO4 result as timing evidence.

## Cut E: overlap FragCoord and bypass an exact unit reciprocal

With four pipelined lanes, both the inline and queued FragCoord XY pushes
start the first smooth varying's multiply. The Z/W push consumes that
result only when accepted. Held operands preserve it across queue stalls;
an assertion checks all four result valids. Barycentric and PerVertexKHR
records keep their existing dispatch. Normalization still waits for the
reciprocal. Only a **rounded** WSUM of `0x3f800000` bypasses a required
reciprocal, returning exactly +1.0. Equal vertex W alone is insufficient.

Local Verilator diagnostic, `bash verif/run-hyp8-apu.sh fps 8 8` with
assertions, compared with `effa77713`. Both changes measured together:
97 cases, 70,817 checks, unchanged QSTAT, zero batch barriers and successful
fault recovery.

| Cycles | C+D | E | Reduction |
| --- | ---: | ---: | ---: |
| Corpus wall | 435033 | 394080 | 9.41% |
| Interpolation, engine sum | 686121 | 541650 | 21.06% |
| Opaque w64 | 4095 | 4082 | 0.32% |
| Blend w64 | 10480 | 9079 | 13.37% |
| Depth w64 | 12646 | 11616 | 8.14% |
| Batch/fault w64 | 123956 | 112199 | 9.48% |

On opaque pipe 0, interpolation fell by only 17 cycles while drain busy
rose from 1,322 to 1,835. Inspect queue backpressure and drain arbitration
before predicting further gains. No additional FP units or storage; the
WSUM equality decode and first-varying issue enable need timing review.
These are bench cycles, not measured scene FPS.

## Cut F: reuse the ROP drain bank on write completion

The enabled write combiner can promote a collected burst on the edge
retiring the previous write response. A simultaneous miss seeds the
vacated collect bank; a flush still prevents a competing seed. Busy
and idle reflect registered occupancy, not speculative availability.
The next request is registered and cannot precede the previous response.
No new storage, clocks, software-visible configuration or ABI changes.
Review the new response-valid to pixel-ready and bank-enable paths in
timing analysis, especially behind grouped port arbitration.

Local diagnostics: `bash verif/run-hyp8-apu.sh rop-wc` passed 62 checks
including the response-edge acceptance and following-cycle issue.
`bash verif/run-hyp8-apu.sh fps 8 8` passed 97 cases and 70,817 checks
with unchanged QSTAT, both batch barriers zero and fault recovery passing.

| Cycles | Cut E (`e5f31feeb`) | F | Reduction |
| --- | ---: | ---: | ---: |
| Corpus wall | 394080 | 376615 | 4.43% |
| Interpolation, engine sum | 541650 | 496047 | 8.42% |
| Opaque w64 | 4082 | 3542 | 13.23% |
| Blend w64 | 9079 | 8976 | 1.13% |
| Depth w64 | 11616 | 10877 | 6.36% |
| Batch/fault w64 | 112199 | 100223 | 10.67% |

Opaque pipe 0 drain occupancy fell from 1,835 to 1,547 cycles. Blend
pipe 0 instead rose from 7,346 to 7,893, despite lower wall time.
Check per-pipe destination-read stalls before changing blend arbitration.

## Cut G: consume a destination hit on the final source beat

The blend attachment and pixel address are stable during the source read.
On a coherent destination hit, capture the cached beat alongside the final
source beat and enter Blend0 directly. Pending snoops still suppress hits;
misses retain DstWait arbitration and write-hazard checks. An assertion
checks that the next blend stage sees the consumed beat. No new storage,
clock, configuration or software interface. The cache-hit and final-beat
signals now jointly enable destination capture; timing remains unmeasured.

Local `bash verif/run-hyp8-apu.sh fps 8 8` diagnostic versus `1319003a1`:
blend w64 fell from 8,976 to 8,058 draw cycles (-10.23%), with pipe 0
drain occupancy down from 7,893 to 6,588. Corpus wall time fell from
376,615 to 375,987 cycles (-0.17%). Opaque, depth and batch/fault stayed
at 3,542 / 10,877 / 100,223. All 97 cases and 70,817 checks passed with
unchanged QSTAT, zero batch barriers and successful fault recovery.

## Cut H: separate early-Z routing, beat delivery and write admission

The fragment scheduler now uses one depth route (`t_route_depth`) for
serial and pipelined interpolation. `t_depth_beat` delivers cache hits,
parked prefetch results and depth-pipe demand returns to the same decode
boundary. D32 without stencil goes straight to the registered comparison;
D16 and D24S8 retain conversion. A late prefetch keeps the demand path
parked until its result can be checked. `t_try_frag_xy` owns the bank and
queue guards, including when a pipelined comparison needs no depth write.
Depth writes and HiZ commits remain coupled to acceptance in `S_DZ_WR`.

An eligible cache miss during interpolation can request an early combiner
flush, but cannot issue a prefetch until the write queue and combiner are
empty. The combiner publishes occupancy directly from registered state,
independent of flush and ready. This removes a procedural dependency
through snoop qualification without a lint waiver or new flops.

Local assertion-enabled `bash verif/run-hyp8-apu.sh fps 8 8`:

| Cycles | G (`c8575e2d3`) | Shared routing | Plus early flush |
| --- | ---: | ---: | ---: |
| Corpus wall | 375987 | 375387 | 374856 |
| Depth, engine sum | 73693 | 71868 | 69378 |
| MP wait, engine sum | 172526 | 172230 | 169728 |
| Depth draw w64 | 10877 | 10340 | 10025 |
| Depth draw, pipe 0 depth occupancy | 4659 | 4252 | 3937 |

Both variants passed 97 cases and 70,817 checks, with identical QSTAT,
zero batch barriers and successful fault recovery. Opaque, blend and
batch/fault stayed at 3,542 / 8,058 / 100,223 cycles. Depth prefetch and
cache hits stayed at 64 / 1,848; the 7.83% depth draw reduction came
without more hits. No interface, clock, software or discovery changes.
Check cache-hit to flush and depth-compare to XY issue timing before
signoff. Legacy and grouped topologies were not rerun for this cut.

## Cut I: separate write conflicts from cache index collisions

Local `bash verif/run-hyp8-apu.sh fps 8 8` diagnostics against `011dddbf1`:

| Cycles | H | Four-entry queue (rejected) | Beat matching (kept) |
| --- | ---: | ---: | ---: |
| Corpus wall | 374856 | 375905 | 374761 |
| Interpolation, engine sum | 495923 | 487896 | 495925 |
| Opaque w64 | 3542 | 3533 | 3542 |
| Blend w64 | 8058 | 8725 | 6911 |
| Depth w64 | 10025 | 10109 | 10025 |
| Batch/fault w64 | 100223 | 100191 | 100223 |

Buffering a complete XY/ZW/vec4 record reduced interpolation occupancy
but increased wall time and cost 274 extra state bits per pixel pipe.
Keep two entries and assert the valid prefix, head stability under stalls
and ordered promotion on a pop, including simultaneous enqueue.

Instead, both cache readers now suppress hits for pending writes to the
same 8-byte beat, not unrelated writes at the same index. Only matching
snoops override fill bytes. Dual matching writes still invalidate rather
than assuming an order. Blend pipe 0 drain cycles fell from 6,588 to
4,829. The larger tag comparisons need timing review; no new state or
software interface. Both runs passed 97 cases and 70,817 checks with
unchanged QSTAT and successful recovery. These are not scene FPS.

`bash verif/run-hyp8-apu.sh rcache` is also in standard CI. It exercises
both ports at 8 and 16 entries, including addresses differing only in bit
31, pending and accepted partial writes, conflicting snoops and flush.

## Cut J: skip identity normalization for smooth varyings

Cut E avoids computing `1/1`; this cut avoids multiplying the rounded
vec4 accumulator by the resulting +1.0. Test the actual FP32 reciprocal
bits, not a tolerance or a vertex attribute. The four-lane pipelined path
can retire op2 directly when no divide is pending and the first write can
issue. Otherwise op3 and the divider wait path are unchanged. An assertion
checks the upper two components survive into the second write state.

Local assertion-enabled `bash verif/run-hyp8-apu.sh fps 8 8`:

| Cycles | I (`73d54f58b`) | J | Reduction |
| --- | ---: | ---: | ---: |
| Corpus wall | 374761 | 365894 | 2.37% |
| Interpolation, engine sum | 495925 | 463848 | 6.47% |
| Opaque w64 | 3542 | 3396 | 4.12% |
| Blend w64 | 6911 | 6797 | 1.65% |
| Depth w64 | 10025 | 9802 | 2.22% |
| Batch/fault w64 | 100223 | 96598 | 3.62% |

97 cases and 70,817 checks passed, with unchanged QSTAT, zero batch
barriers and successful fault recovery. No additional storage, arithmetic
units or ABI changes. Check the reciprocal equality and queue-ready path
to writeback and prelaunch enables before timing signoff.

## Cuts K and L: schedule interpolation by dependency, not state count

### Method and results

Apply the segment card and streaming analysis from
`specs/architecture/cycle-centric-fps-analysis.md` sections 7-8 and 25-29
to Hyp8, not to the historical single-buffer implementation. Compare
`bash verif/run-hyp8-apu.sh fps 8 8` at the same topology and workload.
These are local assertion-enabled diagnostics, not scene FPS or SoC runs.
Accept on checked **wall cycles**; classify lost overlap separately.

| Metric | J (`f531ec303`) | K only | K + L |
| --- | ---: | ---: | ---: |
| 97-case wall cycles | 365894 | 361312 | 355674 |
| Interpolation engine-cycles | 463848 | 442093 | 422655 |
| `S_F_LE0` cycles | not instrumented | 161342 | 161620 |
| `S_F_V0` cycles | not instrumented | 118915 | 88345 |
| Deferred divide waits inside `S_F_V0` | not instrumented | 1568 | 1568 |
| FP issue events (`fpn`) | 1378714 | 1380732 | 1430930 |
| Opaque w64 draw | 3396 | 3396 | 3311 |
| Blend w64 draw | 6797 | 6797 | 6720 |
| Depth w64 draw | 9802 | 9802 | 9802 |
| Batch/fault w64 draw | 96598 | 96598 | 94203 |

Both variants passed 97 cases, 70,817 checks, QSTAT
1350/576/41627/49582, four 4,096-check scale runs, zero batch barriers
and fault recovery. The front end is engine 8, not a ninth pixel pipe.
`INTERP_PIPE` reports counters since reset, not per-draw deltas. `edges`
includes reciprocal work; `div_wait` is a subset of `vary`, not total
divider latency. `near_hits` excludes exact unity. Of 422,655 interpolation
cycles, 172,690 are outside these two states, including record writes,
barycentric payloads and dispatch. They are **not** all queue stalls.
`gen_cls` attributes `S_MPW`, `S_FPS` and `S_FPW` to the preceding class;
never add `mpw` to the class sum. Drain and shader-pending intervals can
overlap the class counters and each other.

### K: exact reciprocal of the rounded weight sum

`S_F_LE0` step 5 tests the computed sum, not the vertex W values. In
`0x3f7fff00..0x3f8000ff`, write x = 1 + d. Then
`1/x = 1 - d + d*d/x`. The residual is smaller than 2^-29, below
half an ulp on either side. Above unity, `d = n*2^-23`, so the result
is 2n encodings below unity. Below unity, `d = -n*2^-24`, so the
positive residual rounds odd half steps upward: ceil(n/2) encodings
above unity. This is not a tolerance or a clamp. The testbench checks
both excluded neighbors and all 512 results against exact Q24 midpoint
inequalities, independently of the decode. The original sum still goes
to FragCoord.w; other inputs retain divider or residual-FMA processing.
1,521 non-unit hits in the corpus, none on the four scale workloads.

### L: split the first smooth product across idle lanes

| Step | A/B | C/D |
| --- | --- | --- |
| `S_F_LE0` 3 | z01 and partial weight sum | first varying product, components 0/1 |
| `S_F_LE0` 4 | z and final weight sum | park 0/1 in `conv_q[2:3]`, issue 2/3 |
| Inline XY accepted at step 5 | second vertex FMA from parked pair | second vertex FMA from live pair |
| ZW accepted at `S_F_W1` | third vertex FMA | third vertex FMA |

`InterpPipeEn` and at least four lanes are required. Skip speculation
for barycentric payloads, first per-vertex attributes, bounds checks and
fragments requiring early depth. If the immediate exit cannot be used,
discard both pairs and restart normally. `ik_q` records the next operation
through backpressure. The arithmetic order per component is unchanged.
Assertions check both pair returns and the accepted XY handoff.

This saves 25.71% of `S_F_V0` occupancy vs K but increases `fpn` by
3.79% vs J. Speculation can waste work; issue events are not a power
measurement. No new storage, FMA, SRAM, clock, reset, DMA or software
interface. Review the FMA-B to reciprocal decode, C/D operand selection
and accumulator forwarding paths before signoff. The current tests do
not qualify physical timing, grouped ports, legacy builds or synthesis.

### Updated six-stage ownership map

The `max(...)` model is a steady-state lower bound for independent
resources, not a prediction from the largest summed counter. At a shared
resource, budget the combined service demand. Include geometry queue
starvation, pipe imbalance, startup and drain in wall time.

| Term | Current Hyp8 owner and measured example (w64, pipe 0) | Remaining serialization |
| --- | --- | --- |
| Scan | `slot_q` and `active_q` overlap quad walking; opaque scan 5 vs interp 2519. `g6lc_apu_rast_cluster` also has per-consumer primitive FIFOs (default depth 4). | One quad lookahead still refers to live primitive steps. A primitive FIFO is not a second scan context. |
| Interp | `S_F_LE0`, `S_F_V0`, XY/ZW and varying stores share the four lanes and two-entry queue. L explicitly schedules otherwise unused C/D slots. | Still one fragment sequencer, not an independent one-pixel/clock producer. Depth and fallback blend reuse resources. |
| Depth | `g6lc_apu_depth_pipe` prefetches one beat; tile cache and HiZ can bypass reads. Depth draw: 4430 interp, 4055 depth. | `S_DZ_*` still decides helper status and commits depth inline. MSAA, stencil and bias have distinct side effects. |
| FS | `FSB=64`, banked FSI and **two FSO windows** (`OFF_FSO1`, `fso_drain_w`) for eligible drains. `BatPipeEn` separately decouples VSO batch headers. | One pending batch and one drain; bank reuse, shader completion and fault retirement gate progress. `fswait` is not shader execution time. |
| Merge | `i_drain`, `u_rop_blend`, attachment-aware XY tracking and the combiner cover eligible MRT and UNORM8 blend. Blend: 4822 drain cycles despite `merge=0`. | Ordered/late FS, MSAA, logic ops and unsupported blend modes still take the serial path. Destination and FSO reads compete. |
| Memory | Separate ROP writes and grouped `g6lc_apu_rast_ports` arbitration. `g6lc_apu_sys_mc` supports direct or merged DMA channels. | Each primary aperture still arbitrates drain, prefetch and demand reads. `g6lc_apu_soc` instantiates `g6lc_apu_sys` with one external port; 8/8 bench ports are not eight external masters. |

### Next experiments, in order

1. **Measure and retain useful partial products.** Split the remaining
   172,690 cycles into XY/ZW, varying writes, queue-full, bank-held and
   dispatch subsets. Count split launches vs consumption. Test a tagged
   retained pair on W0 replay before increasing queue capacity (Cut I).
   Reject if wall time worsens or unconsumed issues rise without benefit.
2. **Decouple simple D32 comparisons.** Start with one tagged quad carrying
   coordinates, coverage/helper mask, depth, primitive and bank identity.
   Resolve in order, forward or block on same-beat stores, and release
   surviving quads to batch assembly only after depth acceptance. Preserve
   helper lanes for derivatives. Drain or invalidate tags on fault, primitive
   change and bank reuse. Keep late tests, bias, stencil and MSAA serial.
   Compare depth w64 and overdraw with 8/8 and grouped 4/2 before scaling.
3. **Evaluate a different attribute representation separately.** AMD's
   [RDNA3 ISA section 12.2](https://docs.amd.com/api/khub/documents/UkT_UPQL21KfKAMUBFnZTw/content)
   separates parameter readiness from pixel-wave execution and uses
   quad-shared `P0, P1-P0, P2-P0`. A two-FMA affine evaluation can change
   rounding and cannot replace the present perspective chain by algebra
   alone. Compare against the [Vulkan interpolation rules](https://docs.vulkan.org/spec/latest/chapters/primsrast.html)
   and the bit-exact oracle, including non-unit W, clipping and helpers.
   First prototype readiness/ownership independently of arithmetic changes.

## Cuts M and N: retain split products and drain between fragment records

M keeps the high pair of the first smooth product in the idle C/D addend
registers when XY cannot issue. The low pair stays in `conv_q[2:3]`.
`split_hold_q` authorizes reuse only at the accepted W0 retry. Assertions
check ownership, stability and all four addends after acceptance. Direct
and retried low varying writes now share `t_prelaunch_vw1`; neither starts
the next operation until the low write is accepted.

M alone saved just 171 wall cycles despite 12,303 accepted reuses. N
addresses the stall itself: the next record normally starts a different
burst (176-byte stride). During `S_F_LE0`, request a flush if the last
accepted combiner input came from the queue rather than the colour drain.
This is a source bit, not an address classifier. Both inputs must be idle
and the combiner still decides when the drain bank is available.

Local assertion-enabled `bash verif/run-hyp8-apu.sh fps 8 8`:

| Metric | L (`10c5dec55`) | M | M + N |
| --- | ---: | ---: | ---: |
| Corpus wall cycles | 355674 | 355503 | 349300 |
| Interpolation engine-cycles | 422655 | 420186 | 402210 |
| FP issue events | 1430930 | 1389674 | 1377624 |
| Opaque w64 | 3311 | 3311 | 3257 |
| Blend w64 | 6720 | 6675 | 6518 |
| Depth w64 | 9802 | 9802 | 9230 |
| Batch/fault w64 | 94203 | 94139 | 92507 |

`INTERP_WRITE` counts state occupancy since reset, not transaction counts.
The final corpus spent 14,391 cycles in W0, 72,931 in W1 and 78,247 in
VW0/VW1 across the engines. Of those, 40,313 cycles lacked queue credit
(M: 43,871). `bank` counts only W0 holds with credit, and `reused` counts
accepted held products (3,342). Inline writes belong to their issuing
states. No bank-only waits occurred in the corpus; the separate fault
workload exercised 94 on pipe 0. Next split the blocked cycles by W1 vs
VW and by drain priority vs combiner backpressure before changing arbitration.

Both variants passed all 97 cases, 70,817 checks, reciprocal window checks,
unchanged QSTAT, four scale workloads and fault recovery with zero batch
barriers. Two control bits per enabled pixel pipe, no new payload storage,
FMA, clock or ABI. Review held-addend enables and flush fanout for timing.
FP issue counts are not power measurements. Grouped-port, legacy and
full SoC qualification remain separate from these local diagnostics.

## Cut O: bounded fragment-input priority

When the last combiner input came from the queue, a tagged private FS
input write may pass a waiting non-blended colour drain. Allow at most
three accepted beats, not three clocks. A blocked combiner does not
consume credit. The grant selects both the combiner payload and the
cache snoop; only an accepted colour write retires the drain scoreboard.
The queue tag moves with the payload on simultaneous pop and push.
This does not allow depth or attachment writes to bypass the drain.

Local `bash verif/run-hyp8-apu.sh fps 8 8`, assertions enabled:

| Metric | N (`180159893`) | Including blend (rejected) | Excluding blend |
| --- | ---: | ---: | ---: |
| Corpus wall cycles | 349300 | 346080 | 345708 |
| Interpolation engine-cycles | 402210 | 391265 | 391862 |
| FS wait engine-cycles | 77809 | 83712 | 82734 |
| FP issue events | 1377624 | 1324375 | 1325841 |
| Opaque w64 | 3257 | 3231 | 3231 |
| Blend w64 | 6518 | 6763 | 6518 |
| Depth w64 | 9230 | 8750 | 8750 |
| Batch/fault w64 | 92507 | 92115 | 92115 |

The first policy reduced interpolation occupancy more, but blend pipe 0
spent 762 cycles waiting for bank reuse instead of zero. Preserving blend
priority restored that draw and improved overall wall time. Both runs
passed 97 cases, 70,817 checks, identical QSTAT, four scale checks and
fault recovery with zero batch barriers.

`INTERP_ARB` partitions full-queue cycles when combining is enabled.
Summed across the final corpus, 27,231 such cycles remained (down 32.45%
from 40,313): 2,718 accepted a drain pixel and 24,513 saw the combiner
not ready for the selected input. By state the same total is 15,900 XY,
2,571 ZW and 8,760 varying-write cycles. `passed` counts accepted private
beats during contention, not stalls or cycles saved. Inspect drain-bank
issue vs response waits next, rather than extending the priority limit.

Two FIFO tag bits and a two-bit defer count per enabled pipe; no payload
storage or software changes. Review the blend qualification to combiner
select and ready paths for timing. Grouped-port and SoC timing/throughput
are not established by the 8/8 diagnostic.

## Cut P: separate drain storage lifetime from port ownership

After the final accepted write beat, the port still owes a B response
but no longer needs the payload. On streaming four-lane pipes without a
depth attachment, `D_WAIT_B` can now accept a completed collect run.
`D_PARK_B` keeps the successor stable and suppresses issue through B.
This frees the collect bank without adding payload storage, another
outstanding request, a clock or a software-visible interface. The burst
counter counts handoffs, which may now precede issue by multiple cycles.

Local `bash verif/run-hyp8-apu.sh fps 8 8`, assertions enabled:

| Metric | O (`69952a45b`) | Last-beat bypass | Registered, all draws | Registered, depth excluded |
| --- | ---: | ---: | ---: | ---: |
| Corpus wall cycles | 345708 | 338654 | 340022 | 340174 |
| Interpolation engine-cycles | 391862 | 379368 | 379357 | 379759 |
| Opaque w64 | 3231 | 2978 | 2843 | 2843 |
| Blend w64 | 6518 | 6445 | 6433 | 6433 |
| Depth w64 | 8750 | 8760 | 9084 | 8750 |
| Batch/fault w64 | 92115 | 86206 | 84542 | 84542 |

The fastest corpus variant fed NR1 ready directly into pixel acceptance.
Keep the registered boundary instead: it avoids that dependency and
improves opaque and batch results. Unconditional registered reuse reduced
depth cache hits from 2112 to 1728. Keeping the original response-edge
policy on depth-attached draws restored both the hits and wall time.

Final `INTERP_WC` counters partition only the 16,730 interpolation stalls
with a full queue and unavailable combiner, not all port activity:
12,690 coincided with an accepted beat, zero with valid but not ready,
and 4,040 with no issue while waiting for B. Another 5,020 full cycles
granted a drain pixel. Do not extrapolate zero port contention to shared
topologies. Next measure burst lengths and boundary splits before adding
response credits: most remaining waits now overlap useful beat transfer.

Directed `rop-wc` passed 7 cases / 64 checks including delayed B,
no final-beat bypass, parked payload and ordered restart. Raster passed
97 cases / 70,817 checks, QSTAT 1350/576/41627/49582, four scale checks,
zero batch barriers and fault recovery. Assertions cover stalled requests,
parked stability and release. These are focused diagnostics only.

Timing: `sv-timing analyze --files-from boards/venus-dp/venus-dp-83.f
--all-modules` (delay-v51) parsed 83 files in the working tree. Final
module-local maxima: combiner 31.27 FO4, raster 38.00, board 41.50
(`g6lc_apu_objpay`, independently modified). The grouped port-bridge
estimate for `u_rop_wc` is 96.72 FO4 vs 95.72 for the bypass experiment.
Removing the ready bypass did not improve that aggregate estimate.
It combines multiple outputs, not a demonstrated single critical path.
Trace actual connected endpoints in STA before claiming timing closure.
Grouped ports, full SoC regression, synthesis and physical signoff remain open.
