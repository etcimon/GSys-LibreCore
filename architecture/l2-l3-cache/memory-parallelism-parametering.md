# Memory-level parallelism parametering — measured interaction logic

This document records what the hyp8 multicore performance-closure campaign
(witness family `hyp8-witness-hpdautopf-*`, SQL base `hyp8-trace.sqlite`,
worklog `build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/rfix131a/worklog.md`)
established about how the memory-hierarchy concurrency parameters **actually**
interact, as opposed to how they appear to interact when read as isolated
knobs. It is a sizing guide for anyone touching these parameters, written
because four independent "obvious" concurrency increases all measured neutral
for reasons that are structural and non-obvious.

## Testbench memory-system structure (measurement interpretation anchor)

All campaign cycle measurements run on the Verilator testharness, whose memory
end-point has two structural properties that frame every number in this document:

- **`DramLatency = 0`** (`g6lc_testharness.sv:40`, pure-wire bypass): there is no
  modeled DRAM latency at all. The round-trip latency a miss observes is entirely
  *structural* — pipeline stages through hpdcache, hub, L2, and back (~20-30cy).
  Nothing in this testbench needs latency *hiding* in the classic DRAM sense;
  what matters is the throughput of the serialized pipeline stages.
- **The memory sink is single-threaded**: `axi2mem`
  (`corev_apu/axi_mem_if/src/axi2mem.sv:170-174`) accepts one transaction at a
  time (IDLE -> serve burst -> IDLE). One 8-beat line burst plus turnaround is
  ~10cy, so the sink imposes a hard throughput floor of roughly **1 line per
  10 cycles shared across all traffic** (demand fills, prefetch fills, write
  drains). For the scan test (16,384 lines) the sink-only floor is ~165k cycles;
  the measured ~419k means the hierarchy above the sink accounts for the rest.
  No cache configuration can ever beat the sink floor in this testbench — and
  prefetch fills compete with demand fills for the same serialized sink.

Consequence for interpretation: WT stores costing the same per-access time as
loads (~15-25cy) is expected when the shared stages (hub arbitration, the sink,
the L2 FSM) dominate; it is not evidence about the R-channel serve path alone.

## The parameter stack, in series

A demand load that misses the L1 traverses these concurrency caps **in series**.
The delivered miss throughput is the **minimum** over all of them — never the
sum, and never the one you most recently raised:

| Cap | Parameter / locus | Default | What it limits |
|---|---|---|---|
| Replay-table entries | `userCfg.rtabEntries` — `core/cache_subsystem/cva6_hpdcache_subsystem.sv:247` | **4** | Concurrent demand requests waiting on misses in one hart's L1 (hpdcache RTAB). When full, the cache *refuses new demand requests at grant* — the core re-issues, producing replay churn. |
| L1 MSHR depth | `DcacheMshrDepth` (`config_pkg.sv:728`) | 8 | Total in-flight fills (demand + prefetch) per hart. Shared between demand misses and prefetch probes. |
| L1 prefetch inflight | autopf-programmed throttle `hwpf_throttle` (`ninflight` field) — `g6lc_hpdcache_wrapper.sv` auto-train | 4 | Concurrent prefetch probe requests the auto-armed stride engine holds. Inflight spans issue → fill response, i.e. the **full fill latency**. |
| L2 MSHR depth | `L2MshrDepth` | 4→16 tested | In-flight fills at the L2. |
| L2/L3 probe admission | structural — probes admit only in `S_IDLE` of the L2 demand FSM (`g6lc_l2_top.sv`) | — | Rate at which prefetch probe candidates enter the L2 pipeline. Not a config knob. |
| L3 prefetch distance | `L3PfDistance` | 8 | How far ahead of the training frontier L3 probes run. |

The stride prefetch engine itself (`hwpf_stride` in hpdcache) is a
CSR-programmed bounded engine, not an autonomous detector: the
`gen_hwpf_auto_train` block arms it on repeated same-stride demand deltas with
`base = load_line + stride`, `rearm = 1`, `nlines = 32` probes ahead per arming,
throttle `32'h0004_0000` (ninflight=4, nwait=0). Training observes the hpdcache
snoop port, so L1 hits train as well as misses, and re-arming is continuous in
a streaming loop.

## The measured interaction matrix (hyp8, NHARTS=8, scan/write-read)

Reference witness `hyp8-witness-hpdautopf-hitmaxl2es`:
scan = **418,931 cycles**, write/read = **296,337 cycles**.

| Intervention | scan | write/read | Verdict |
|---|---|---|---|
| L2MshrDepth 4→16 | neutral | neutral | `l2_mshr_full` 62,797→0 and **no gain** — the counter was a symptom |
| L3PfDistance 8→24 | 418,970 | 297,661 | neutral — distance cannot convert to coverage (see below) |
| DcacheMshrDepth 8→16 | 419,308 | 296,337 (bit-identical) | neutral — MSHRs not saturated by demand |
| autopf ninflight 4→16 | 418,909 | 296,394 | neutral — prefetch throttle not the binding cap |

**Every single-cap lift is neutral — and so is the joint lift.** Final
verdicts (hyp8, mc_l3_stride_scan):

| Intervention | scan | census proof the cap stopped binding |
|---|---|---|
| rtabEntries 4→16 | 419,308 | `rtab_full` 56,888 → **0**; `mshr_full` 65k → 23k |
| rtab16 + DcacheMshr16 + ninflight16 | 419,013 | `rtab_full` → 44; demand floods widened MSHRs (`mshr_full` back to 64k in the 8–15 bucket) |

Scan is pinned at ~419k across **six** concurrency interventions including
the joint elimination of every measurable cap — with census proof that the
caps no longer bind. Concurrency explanations are thereby **exhausted**, and
the limiter is structural: a **serializing resource in the miss/fill path**
that processes roughly one line per ~25 cycles regardless of how much
parallelism surrounds it. Suspects, in order: the hpdcache refill-install
path, the single-pumped L2 pipeline occupancy per miss transaction (the L2
services one transaction at a time through its FSM), AXI/interconnect fill
serialization, or the L3/DRAM return. None of these is a configuration
parameter — all further progress requires pipeline-occupancy instrumentation
of the fill path, and any real fix is microarchitecture work, not tuning.

## Why distance and depth cannot help scan — the consumption-frontier invariant

`mc_l3_stride_scan` is a **single-hart** test (`bnez t0, park` — harts 1–7
park in wfi immediately; all multihart-contention reasoning is misplaced for
it). Structure: 512 KiB at stride 64, three passes, where pass 0 stores
write-through (no install), pass 1 first-touches every line, and pass 2
re-loads every line. Because 512 KiB exceeds L1+L2 capacity, **every one of
the ~16,384 load iterations is an L1 miss** — confirmed exactly by census
(`dmiss=16401`).

Cycle accounting: hart-0 census spans 418,895 cycles, parked-hart census
spans 218,895 — the difference is exactly the 200,000-cycle boot-hold the
harness applies to *secondary* harts only. Scan's 419k is therefore **all
hart-0 work**: ~25 cycles per load iteration at an effective concurrency of
only ~2.7–4 lines and a miss latency of ~65–100 cycles.

The census MSHR-occupancy histogram is the decisive measurement
(`stall-census` … `mshr_occ{0,1,2-3,4-7,8-15,16+}`):

- baseline depth-8: `{239302,7948,29681,76602,65362,0}`, `mshr_full=65362`, `rtab_full=56888`, `dc_req=151911` vs `dc_gnt=40897`
- depth-16: `{218992,28026,53075,97319,21882,0}`, `mshr_full=21882`, `rtab_full=19404`, `dc_req=85611` — deeper MSHRs **are** used (occupancy reaches 8–15) and replay churn halves, yet cycle count is unchanged

The resolution of the paradox: occupancy beyond 8 is **prefetch probes**
filling spare MSHRs, not demand — demand concurrency is still capped upstream
(RTAB=4). And prefetch cannot get ahead no matter how much MSHR room it has,
because **every line is consumed by demand the moment it lands**: the demand
stream and the prefetch stream are rate-matched, so the prefetcher never
builds a lead. Distance increases are therefore pointless (the L3PfDistance
negative) — candidates are held, not dropped, and re-arming re-syncs to the
training frontier, so a longer distance never converts into coverage.

The scan rate is the **fill-completion rate as seen by a demand stream that
always catches the frontier**. The levers, in order of measured relevance:

1. **RTAB depth** — caps concurrent demand misses at 4; `rtab_full` bites in
   every configuration measured (57k cycles at depth-8 MSHR, 19k at depth-16).
   The `dc_req`/`dc_gnt` ratio (~27% grant) is the signature: the cache
   refuses most demand-request attempts because RTAB is full, and the core
   re-issues, multiplying request traffic ~9x.
2. The joint lift — because caps bind in series.
3. If both are neutral: the fill path itself (hpdcache refill → L1 install
   latency and its serialization), which is microarchitecture, not config.

## write/read is a different problem entirely

`mc_l2_write_read` (~296.3k, **bit-identical across builds**) is limited by
the loop-carried store→load→branch dependency chain — a core-depth frontier,
not a cache-config problem. Evidence: all store-path fast paths (posted
writes, write-update, bypass reads) already engaged; hold counters
(`l2_hold_r1_wu`, `hub_aw_hold_slot`, `l2_wtrk_full`) all zero; census
`notissued st` ≈ 5.1 cycles per retired store. No memory-hierarchy parameter
will move it; the lever is core speculation depth / store-drain overlap.
Bit-identical cycle counts across independent builds also make write/read
the determinism control for scan's flaky ±few-hundred-cycle noise.

## Sizing procedure (what to actually do)

1. **Read the census first.** `mshr_occ` histogram + `rtab_full` + the
   `dc_req`/`dc_gnt` ratio tell you which cap bites before you change
   anything. A full counter alone proves nothing (mshr16 lesson) — but a
   full counter *plus* a grant-ratio collapse is a causal chain.
2. **Never tune distance/depth singly for a demand-limited stream.** Check
   whether demand or prefetch owns the occupancy (the histogram shape) first.
3. **Lift series caps together** or not at all; a single-cap experiment that
   measures neutral has not refuted the cap.
4. Budget concurrency from latency: lines-in-flight needed ≈
   consumption-rate × fill-latency. Scan consumes ~1 line/4 cycles on hits;
   at ~65-cycle miss latency that is ~16 lines. Every cap in the chain must
   be ≥ that number or the chain delivers less.
5. write/read-class workloads (dependency-chain-bound): do not spend cache
   parameters on them at all.

## Caveats

- All numbers above are Verilator hyp8 simulation measurements, NHARTS=8,
  COH_FILTERED + HwPrefetchEn operating point; scan itself is single-hart.
- Scan carries a flaky boot/barrier wedge (~50% of runs, non-deterministic
  under Verilator MT) — retry before trusting any single measurement.
- `rtabEntries` is currently **hardcoded** in the subsystem integration
  rather than exposed through `CVA6Cfg`; any adoption of a non-default depth
  should lift it into the config surface with a `check_cfg` legality assert
  per the prime directive, and the same applies to the autopf throttle value.

## Design-change decisions inferred from the closure campaign (2026-10 SERIES-CAP PROOF)

With every concurrency cap verifiably eliminated and scan still pinned at 419k
(rtab16/combo verdicts), the codebase analysis localizes the residue to the
**serialized per-line response path**, not any parallelism parameter:

1. **The L2 is single-stream by design** (`g6lc_l2_top.sv` FSM comment: "the
   slave side keeps a single ordered response stream"). Misses do not park the
   FSM (decoupled fill engine, true MLP in fills), but *every* line's data
   return serializes through the one FSM/serve path.
2. **The width math**: `AXI_DATA_WIDTH=64`, `BEATS = LINE_WIDTH/64 = 8` per
   64B line. A line cannot cross the L1↔L2 interface in fewer than 8 cycles —
   the hard bandwidth floor is 1 line/8cy, i.e. scan floor ≈ 131k cycles.
   Measured 419k ≈ 25.6cy/line → a **3x gap** between the bus floor and the
   effective throughput, spent in non-overlapped FSM occupancy (tag → serve →
   turnaround serialized per transaction) and the hpdcache
   refill→install→replay completion chain.
3. **Decisions this implies**:
   - *D1 (highest value/effort)*: overlap serve with next-request tag lookup
     in the L2 FSM — pipelining the response stream toward the 8cy/line bus
     floor. Bounded, single-module microarchitecture work; the scan prize is
     up to ~3x. Must preserve the ordered-response ownership invariants
     documented in this README's P2 section.
   - *D2*: widen the L1↔L2 fill/return datapath to 128/256 bits — raises the
     bus floor itself (1 line/4cy or /2cy). Larger cross-module cost; only
     worth it after D1 closes the gap to the current floor.
   - *D3*: reduce hpdcache replay-chain occupancy per miss (the dc_req/dc_gnt
     churn is gone with rtab16 but the completion path is still serial).
   - *Rejected*: any further concurrency-depth, distance, or throttle tuning —
     proven closed with census-level evidence. Do not reopen.
   - *Write/read-class*: untouched by all of this — core dependency-chain
     frontier, not a memory-hierarchy matter.
