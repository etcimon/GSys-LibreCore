# Hyp8 APU cycle experiments

Use the Hyp8 `verif/run-hyp8-apu.sh` runner. The historical Cut A reference
at `78e066377` is 458,863 wall cycles for 97 raster cases, QSTAT
1350/576/41627/49582. The associated 730,956 interpolation and 12,502
scan cycles are **summed engine occupancy**, not wall time. The width-64
draw references are 4,272 opaque, 13,005 depth, 10,811 blend and 131,054
batch/fault cycles. Compare only identical knobs, workload and QSTAT.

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
