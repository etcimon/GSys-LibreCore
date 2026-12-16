# Workload autotuning — the codec-of-policy methodology (inferred)

This is the *methodology* document: how the island's runtime optimization is
structured as a **compressed codec of policy** rather than a learned profiler, and
how the L1 codec + L2 sub-code tuner + VA-turbo recipe plane compose into a
self-tuning engine. It synthesizes `policy-codec.md`, `subcode-autotuner.md`, and
`va-turbo.md` into the target architecture. Sections marked **[inferred]** are the
design target, not yet wired; everything else cites built RTL.

## 1. The core distinction — codec, not profiler

Runtime optimization is a **codec**, in the literal encode/decode sense:

- **Offline (once):** a PGO pass over representative operator walks derives frozen
  constant tables — the successor map, the decode table, the va-turbo recipe bank.
  Frozen into the package as `case` statements/functions. **No runtime state
  learns them.**
- **Runtime (per job / per window):** pure **encode** (features → code), **hold**
  (hysteresis + signature-silence), **decode** (code → steering tuple,
  combinational), **speculate** (successor → warm hints), **commit** (strobe →
  sequencer). **Zero learning, zero wide datapaths, control-plane only.**

This is why `policy_lane_groups_log2`/`policy_dot_lanes_log2` already carry the
comment *"fitted to measured RTL cycles rather than to the cost model"* — they were
derived from `verif/regress/ai-gemm-codec-basis.py`, a remote provisioning run of
*six provisioning points × five shape classes × seven formats × every legal AR
depth, digest-stable*. **That run is the precedent for the offline-PGO →
frozen-table pipeline.** The successor map and decode table are the two tables
that have not yet had their derivation pipeline formalized — that is the gap this
methodology closes.

## 2. The two-layer codec structure

```
L1  policy codec       per-job     features → 3-bit code → steering tuple   [BUILT]
L2  sub-code tuner     per-window  pattern → candidate sub-codes → warm-up → commit/reject [scaffolded]
VA va-turbo plane      per-recipe  {bank,subcode} → arith kind + ppm bound → plan  [BUILT, gated]
```

L1 classifies each job through an O(1) combinational `policy_encode` stage inside a
3-stage window-gated pipeline (`f1→f2→state_q`, 3-cycle latency, hidden behind
multi-hundred-cycle GEMMs). L2 watches the *sequence* of L1 committed codes plus
measured outcomes, recognizes *patterns*, and refines the tuning — elevating winners to
sub-codes, rejecting losers dynamically. VA-Turbo is the orthogonal arithmetic-changing
compartment the tuner may select *from*, but only through its own accuracy-governed
admission algebra.

**The enabling fact:** the warm-up measurement **borrows the GEMM engine itself as
the instrument.** Candidate sub-codes run on *real jobs* and their actual
`PMU_CYCLES`/`PMU_GBPS` (`0x180–0x18C`) are the measurement — no separate profiler,
no extra hardware, no wide datapath. The autotuner is a bandit algorithm (explore
in warm-up, exploit in commit, reject on regret) that fits the ~9-state
`policy_subcode` FSM envelope.

## 3. Element-by-element mapping to the target

### "caches a pattern recognition to further predict optimizations"

The codec's `signature` compare is a *single-job* feature hash. The inference
extends it to a **sequence signature** — a pattern key over the recent code
stream:

```
pattern_key = { committed_code, prev_code, numfmt, m_bucket, n_bucket,
                k_bucket, batch_position, format_epoch }
```

A small CAM stores `{pattern_key → {sub_code, measured_gain, window_id}}`. A
repeated pattern (the decode→decode→attention→decode rhythm of an LLM decode step)
is a *cache hit* — the tuner skips warm-up and re-commits the known winner. First
occurrence pays warm-up; subsequent are free. Analog: codec `signature`/`shape`,
subcode `cache_valid_q`/`cache_match`/`cache_hit_o`, va-turbo `EvidenceWindow`
(tensor-identity + format + approval-profile).

### "warm-up assessment with a moving window of opportunity to refine tuning in groups"

On a **cache miss**, `batch_first`, or pattern change, the tuner enters
**WARMUP**: run the top-C candidate sub-codes over a sliding window of W jobs
each — interleaved or round-robin — measuring real PMU cycles/job. "Moving window"
= only the most recent W measurements count (sliding or EMA), so a phase change
(prefill→decode) re-warms in W jobs, not a full re-profile.

"Refine tuning in groups" = candidates evaluated **per-group** — the `(r,c)` group
shapes in `GroupShapeLog2` and the va-turbo bank groups — elevation is per-group,
not global. The existing FSM already iterates `(r,c)` pairs through
`COST→SERVICE→TOTAL→COMPARE→RANK`; the inference replaces the analytic
`cost = groups × service` with *measured* cycles.

### "elevated to sub-codes"

When a candidate's measured gain over the incumbent exceeds a recorded threshold,
it is **committed as the active sub-code for that pattern key** — `subcode_o`/
`topology_o` become the elevated tuning decision. Threshold *lowers* with
pattern-recognition confidence (more certain ⇒ shorter warm-up, lower bar).

### "rejection logic to re-shape itself dynamically"

Continuous monitoring: each committed job's measured cycles vs. the sub-code's
recorded expectation. When rolling error exceeds a bound — the gain evaporated
because operand sparsity drifted, format changed, or shape moved — the tuner
**rejects**: evicts the cache entry and re-enters warm-up with a reshuffled
candidate set. This is the *measured* analog of the codec's
`mispredict → cooldown` (`codec.sv`): the codec rejects on a *prediction* miss, the
tuner on a *performance* miss. Both bounded — rejection costs one warm-up window,
not a reset.

### "recognizing higher-level patterns → more certainty"

L1's `policy_successor` is first-order Markov. The inference adds **n-gram
sequence signatures** (length-2/3 code history) distinguishing "decode→decode→
decode" (sticky decode) from "decode→attention→decode" (decode + KV-cache
attention) — patterns *more certain* because seen before. Certainty is **earned by
recognition frequency**, not assumed: higher certainty ⇒ shorter warm-up window +
lower elevation threshold; novel patterns ⇒ longer window + higher threshold.

### "virtual-transistors carrying a number with multi-input/multi-output nodes"

- **Virtual transistor** = the PE dot-product lane carrying one number through the
  reduction (`pe_dot*` tree leaf).
- **Multi-input node** = a `policy_topology` tile reading A and B operand streams.
- **Multi-output node** = the same tile producing `2^(row_log+col_log)` C columns.

`policy_topology` (`pkg:1008`) is already the node-shape function: per-code caps
give DECODE `col_cap=4` (column-heavy for `m≤1` GEMV), WIDE `row1/col3`, TALL
`row3/col1`, BULK/ATTENTION/SPARSE balanced `2/2`. `policy_reuse_gain(row,col)`
computes the operand-reuse gain — the *provable* benefit. Pattern recognition at
node granularity = learning which `(rows,cols,reduction,slots)` node shape best
fits each workload pattern; `subcode.topology_o → cluster_dispatch.slice_cols` is
the connection point (currently unconnected).

### "provable MAC/s gains" — inferred and provable

Every elevation carries a **witness record** — the direct analog of
`GateWitness`/`PromotionGates` in `ai-tensor-ir`:

```
{ pattern_key, sub_code, measured_gain_macs_per_cycle,
  window_id, analytic_bound, held_out_result }
```

- **Inferred** = the warm-up window's measured MAC/cycle.
- **Provable** = a held-out window re-run confirms the gain persists (the
  `held_out_pair` gate analog) — a sub-code is only *believed* while its witness
  is fresh within the moving window.
- Analytic precedent already exists: `policy_reuse_gain` (geometry-derived),
  `gain_16ths` in topology, `gain_per_percent_error` in the va-turbo bank — all
  comparable, all recorded.

### "algorithmic codecs in wide-capture generic specificity … following the current layout"

The opcode field (`[2:0]`, 8 values) + feature vector already capture operation
*shape* generically. The extrapolation: the **same encode→hold→decode→speculate→
commit codec applies uniformly** to GEMM, CONV2D (im2col→GEMM), attention (two
GEMMs + softmax), sparse (gather/scatter), and movement — a *shared codebook* with
*per-opcode-class decode tables*. "Wide-capture" = captures generic operation
patterns, not per-model special cases, so it generalizes across LLM/imagegen/
diffusion without per-model tables. "Following the current layout" = the 64-byte
descriptor, MMIO map, and PMU windows stay fixed; the codec lives entirely in the
policy plane, **ABI-invisible**.

## 4. The offline-PGO derivation pipeline (the missing artifact)

The successor map and decode table are hand-authored constants today. The
pipeline to derive them:

1. **Trace corpus.** An operator-walk tracer (host-side, `ai-tensor`, MIT tier)
   records the *descriptor sequence* — `(m,n,k,dtype,opcode,format,sparse_hint,
   balance)` per job, in submission order — across representative workloads:
   LLaMA-style decode (sticky `m≤8` GEMVs), prefill (large square GEMMs),
   attention (`QKᵀ`/`PV`), MoE routed batches, `sp24` sparse, layout/prefetch
   movement. `policy_approx.py` already proves the HF-operand-capture path; the
   tracer records *sequences*, not just operands.
2. **Encode each job** through the *same* `policy_encode` features → the 8-state
   code stream.
3. **Successor map** = `argmax P(next_code | current_code)` over the corpus
   transition matrix, restricted to batch-continuous transitions. Frozen as the
   `policy_successor` case table.
4. **Decode table** = per-code `argmin cost(dataflow, tile_m/n/k, skip,
   prefetch_depth)` over the corpus's actual shapes, where `cost` is *this
   island's* cycle model (`gemm_seq` measured cycles + the `ai-gemm-codec-basis`
   provisioning data + the concurrency study). Frozen as the `policy_decode` case
   table.
5. **Validation gate.** Re-run the corpus through the RTL codec
   (`tb_g6lc_ai_policy_pipeline`) and require the committed code to match the
   trace's dominant class ≥ a threshold — "mostly accurate" made quantitative.

This is exactly how `ai-gemm-codec-basis.py` already produced the lane-grouping
fit. **No external accelerator recipe is consulted** — the PGO corpus is
workload-side (operator sequences are facts about LLM inference), the cost model
is hardware-side (this RTL's measured cycles). TPU/Groq/Cerebras microarchitectures
are never referenced; the "recipe" is this island's own cost surface.

## 5. The concrete delta vs. existing compartments

| Seam | Built today | Inferred target |
|---|---|---|
| L1 speculative inputs | `sample_i`/`next_addr_i`/`mispredict_i`/`exact_zero_i`/`opcode_i`/`balance_i` tied off | wired from sequencer/descriptor |
| `batch_first`/`batch_last` | `= gemm_start` both | real batch boundaries → `continuous`/sticky-decode reachable |
| `gemm_ar_max` | hardwired `IslandCfg.MaxAROut` | `policy.prefetch_depth → ar_max_i` |
| L2 cost basis | analytic `groups×service` | measured `PMU_CYCLES`/`GBPS` warm-up window |
| L2 cache | single-entry `{baseline,numfmt,group}` | pattern-keyed CAM of measured winners |
| L2 rejection | none | evict + reshuffle on measured regression |
| L2 outputs | PMU/unconnected | `subcode_o`/`topology_o → cluster_dispatch.slice_cols` + steering |
| VA applied plan | PMU only, `applied_level=0` | wired to operand fetch/convert behind gates |
| Descriptor codeword | `flags[26:24]` reserved | optional workload-class hint (minor ABI) |
| Config gate | all policy/VaTurbo = 0 on live | compartment-by-compartment enable |

## 6. Constraints honored

- **No recipe cloning:** decode/successor/sub-code tables derive from *this
  island's* measured PMU and *workload-side* operator traces — never an external
  accelerator's microarchitecture.
- **Lightweight SV:** codec = constant `case` tables + 3-stage FSM + popcount-tree;
  tuner = slow control loop borrowing real jobs; no multipliers/memories/learned
  logic on the datapath. Control-plane only — that's why it sits behind
  `PolicyCodecEn` without timing risk to the MAC array.
- **Compartmentalized:** gated by the existing `ai_cfg_t` chain
  `VaTurboEn → PolicySubcodeEn → PolicyBenefitEn → PolicyCodecEn → MatrixEn+Queues`
  with `check_cfg` legality asserts; `AiCfgOff` elaborates nothing.
- **Max MAC/s:** the steering tuple's sole job is keeping the PE array saturated —
  correct `dataflow`, `tile_*_log2`, `prefetch_depth`, residency (`reuse_a/b`),
  `residual_skip`. It is a *utilization* optimizer; arithmetic-changing recipes
  stay behind the separate accuracy-governed `va_turbo` plane.
- **Mostly accurate:** the k=16-scope caveat on `policy_dot_lanes_log2` (usable
  lanes = `fmt_row_bytes(k)`, not element width) is the honest-boundary precedent —
  decode tables carry their measured domain, and `va_turbo` fails closed outside it.
- **Provable, not asserted:** every MAC/s claim carries a measured witness +
  held-out confirmation — the same evidentiary discipline as `PromotionGates` and
  `policy_approx.py`'s "never invent entries to fill a short bank."

## 7. The six feedback tests (directed suite)

Extends `tb_g6lc_ai_policy_pipeline` (already: 5,568 topology comparisons, 23
publications, 29 flush/disable cases, PMU orderings, hysteresis across idle
windows, 64-bit warm address) — the six scenarios are *new directed sequences*:

| Test | Proves |
|---|---|
| **Purity holds** | committed code survives a same-signature job stream without re-vote; `evaluate` stays false |
| **Forced class walks** | scripted code sequence commits each class within `HoldWork+DwellWork`; `next_code == policy_successor(committed)` |
| **Noisy-residue false sparse** | `sample_i` near-threshold (5 vs 6 zero bytes) must not flip `sparse`; `SPARSE` requires full conjunction |
| **Routed-vs-dense bursts** | `opcode==2` interleaved with dense GEMM classifies distinctly, no hysteresis contamination |
| **Injected mispredict tax** | wrong `next_addr`/`mispredict_i` → `cooldown`, `warm_valid=0` until expiry, `predict_miss_o` pulses, bounded cycles |
| **Mixed prefill→sticky-decode** | large-BULK batch → decode batch: successor predicts at boundary, decode self-loops via `continuous` |

Plus the L2 autotuner tests: **warm-up convergence** (novel pattern commits within
W jobs, `cache_hit` on repeat), **moving window** (phase change re-warms ≤W),
**rejection/reshuffle** (injected slowdown → evict + re-warm, bounded cost),
**pattern cache** (repeated signature → skip warm-up), **node-shape selection**
(decode→cols-heavy, prefill→balanced, attention→reduction-heavy), **provable gain**
(witness per elevation, held-out confirms MAC/s).

## 8. Testing ladder

1. **Simulated raw matricials (development):** synthetic GEMM streams shaped like
   LLM ops — decode `m∈[1,8]`, prefill `m∈[512,4096]`, attention `m=n=k=seq`, MoE
   routed batches, `sp24` sparse, movement — through `tb_g6lc_ai_island_dma` /
   ai-tensor sim backend. The codec + autotuner directed tests live here.
2. **Operator-walk tracer → offline-PGO:** the host tool emits the
   descriptor-sequence corpus; `emit-bank`-style tooling freezes successor+decode
   tables; RTL bench validates committed-code accuracy against the trace.
3. **QEMU + HuggingFace (speed validation):** ai-tensor `virt-impl`/sim backend on
   a real HF model; measure MAC/s = PMU `cycles`/`gbps` vs. the nameplate sketch
   (`2·clusters·macs·clock`). `va-turbo.md` already lists `huggingface-bert-random`
   in the witness vocabulary — HF models are the established speed oracle.
   `policy_approx.py` supplies operand-level PGO; the tracer supplies
   sequence-level PGO.

## 9. FO4 / area / accuracy co-design with `ai-tensor/` runtime parameterization

Reading the `sv-timing` FO4 boards (`sv-timing/ALGORITHMS-EXPERTS.md`) alongside the
host runtime (`../../ai-tensor/`) exposes why the codec-of-policy split is optimal simultaneously
for **clock frequency (FO4), silicon area, numerical accuracy, and codec exactness**:

1. **Retiring L2's worst FO4 cones *and* multiplier area together:** in hyp8
   `g6lc_ai_policy_subcode.sv`, the ParallelScratch board (`makespan = 60.342 FO4`,
   `cycle_count = 8`) is dominated exclusively by the analytic cost model's
   `cost_q` (`60.34`), `service_q` (`59.30`), and `groups_q` (`52.28`), plus the
   32×32 `g6lc_ai_mul_seq` instance. Replacing analytic `groups × service` with
   warm-up accumulation of real `PMU_CYCLES`/`PMU_GBPS` (`0x0180–0x018C`) retires both
   the ~60-FO4 critical cones and the sequential multiplier area in one step.
2. **Zero-mux-bloat L1 exactness (`H-PT1` + `H-RL4` + `PL-P2`):** the hyp8 3-stage
   `policy_codec` (`win_busy` 1-in-flight window) and `policy_steer` (`r17` parallel
   `i_codec` ∥ `i_topology` join) preserve **100% bit-exact** per-record state
   transitions without 3-stage forwarding multiplexers, because real T2 GEMM dispatches
   are hundreds of cycles apart (`d <= min_x(u(x) - a(x))` per `ALGORITHMS-EXPERTS.md`
   A33).
3. **Runtime parameterization in `ai-tensor/` (zero silicon bloat, zero silent
   approximation):**
   - **Capability-driven geometry:** `ai-tensor-rt` / `ai-tensor-ir` read RO `CAP`
     (`0x0000–0x00FF`: `AccTileM/N/K`, `MacsPerCycle`, `NocWidth`, `DtypeMask`,
     `CommandDepth`) at runtime via `Gemm::lower_checked`, `va_panels(macs)` /
     `va_blocking_tile` (`macs×macs`, `macs×macs/2`, `2·macs×macs/4` so residency keys
     `(ptr, rows, k, ld, fmt, epoch)` never alias), and `IslandModel.from_caps`
     archetypes (`A1` decode bytes-bound, `A2` prefill MAC-bound, `A3` conv `g64`/BF16,
     `A4` K-chain).
   - **Throughput vs. quality never mixed (`ai-tensor/architecture/APPROXIMATION.md`):**
     L1/L2 steering (`Policy*`) optimizes PE utilization/residency/prefetch with **zero
     arithmetic change**. Arithmetic-changing choices live strictly in `va_turbo`
     (`REG_REUSE_EPOCH 0x0F00`, `REG_VA_TURBO_LEVEL 0x0F04`, `REG_VA_TURBO_RECIPE 0x0F0C`,
     `REG_VA_TURBO_WINDOW 0x0F14`) under the geometric `100<<(L-1)` ppm ladder
     (`error_bound_q4` round-up fail-closed), data-dependent Q8 `kappa`, block-FP
     windowed rounding (`2·windows−1` sites), parallel plan-side `va_turbo_compose`
     (never serial request-side `va_turbo_stack_request` in synthesis, which doubles
     combinational cone depth), `EvidenceWindow` invalidation on any register write, and
     `va_turbo_applied_level() == 0` until all four `PromotionGates` witnesses pass.
   - **Storage-narrowed host execution (`native-narrowed`):** conversion recipes
     (FP16/BF16/FP8/INT8/INT4) quantize once on the host and submit native narrow-storage
     GEMM descriptors when granted by `CAP_OFF_DTYPE_MASK`, collecting measured
     `1.92×–6.14×` cycle speedups at **zero added RTL datapath area**.

## 10. The net inference

The policy codec (L1) answers *"what class is this job?"* via an O(1) combinational
encoder inside a 3-stage window-gated pipeline. The
sub-code autotuner (L2) answers *"what tuning wins for this pattern?"* over a
window — by **running the candidates and reading the engine's own PMU**, the
cheapest possible instrument because it already exists. The pattern cache makes
recognition sticky, the moving window makes it adaptive, the rejection logic makes
it self-correcting, and the gain witnesses make every MAC/s claim provable.

The remaining work is the same shape throughout: **wire the verified compartments
together** — speculative inputs and `batch_*` into the codec, `prefetch_depth` into
`ar_max_i`, `subcode_o`/`topology_o` into `cluster_dispatch`, the pattern-keyed
cache and measured-window states into `policy_subcode`, the applied va-turbo plan
into the operand fetch/convert path — all behind the existing `ai_cfg_t` gates,
then prove it with the directed suite on simulated LLM/imagegen matricials before
QEMU+HF speed validation. Composition of verified compartments, not new arithmetic.
