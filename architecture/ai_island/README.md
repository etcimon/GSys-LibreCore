# AI island — implementation architecture (hyp8 / `8fo4` rework)

**Status:** structural reference for the timing-reworked island · **Code prefix:** `g6lc_ai` ·
**RTL locus:** `build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/` ·
**Config:** `core/include/config_pkg.sv` (`ai_cfg_t`) + `corev_apu/include/g6lc_ai_island_cfg_pkg.sv` (`ai_island_cfg_t`)

This tree is the **development reference and spec** for the hyp8 (8-FO4) rework of the
Xg6lcai T2 island — the same contract that `../ai-matrix/` freezes at the ISA/ABI level,
that `corev_apu/ai_island/` preserves as the **frozen specs-like functional reference RTL**
(excluded from further codebase edits; implementation deltas are tracked in
[`state-and-verification.md`](state-and-verification.md) for a deferred backport), and that
[`../../ai-tensor/`](../../ai-tensor/) parameterizes at runtime. It records what the hyp code
*actually does today*, compartment by compartment, so the workload-adaptive policy plane can
be wired, gated, and verified without re-deriving the structure.

> **Relationship to the contract.** `../ai-matrix/isa-encoding.md` is normative for the
> descriptor/CSR/MMIO *contract*; `../ai-matrix/va-turbo.md` and `scaling-100tops.md` are the
> *plan of record*. This directory documents the **hyp implementation state** — which parts are
> elaborated, which are verified-but-dormant, and which consumer seams are still open. Where the
> two disagree, the contract wins and this tree is the delta to close.

## The one-sentence state

The island is a **verified-but-dormant workload-adaptive engine**: every policy compartment
(codec, topology, sub-code, VA-turbo recipe plane, residency, warm speculation) is built,
timed, and unit-tested, but the speculative inputs are tied off and every decoded output is
either PMU-routed or unconnected — so on the live `g6lc64_ai` plane the dense GEMM runs
unmodified while the entire optimization machinery observes and publishes telemetry only.

## Doc map

| Doc | Role |
|---|---|
| [`descriptor-abi.md`](descriptor-abi.md) | Desc64 layout, flags subfields, ops, status codes, completion word, operand layout (A row-major / B k-major / C row-major), the full MMIO + CAP + queue + VA-turbo register map |
| [`config-gates.md`](config-gates.md) | `ai_cfg_t` policy/VA-turbo/DMA gate chain + presets; `ai_island_cfg_t` SKU struct + the V1→V4 scaling ladder; legality asserts; which configs elaborate which compartments |
| [`policy-codec.md`](policy-codec.md) | The L1 policy codec — features, `policy_encode`, hysteresis + signature-silence, `policy_successor`, `policy_decode`/`policy_topology`, warm speculation, residual skip, commit strobe, PMU snapshot |
| [`subcode-autotuner.md`](subcode-autotuner.md) | The L2 sub-code evaluator — 9-state FSM, analytic cost model, `reuse_gain_tab`, cache; and the inferred measured-autotuner elevation (pattern cache, warm-up window, rejection, node shapes, provable gains) |
| [`va-turbo.md`](va-turbo.md) | The recipe plane — 32-recipe `{bank,subcode}` namespace, `va_turbo_request/plan/arith`, geometric ppm ladder, dual-bound admission, `compose`/`stack_request`, promotion gates, request/level/recipe/window registers |
| [`gemm-sequencer.md`](gemm-sequencer.md) | `g6lc_ai_gemm_seq` — job FSM, `reuse_a`/`reuse_b` residency (keys/epochs/slots/invalidate), flat-panel mapping, `ar_max_i`, operand banks, accumulate mode, `OutCols`, the hyp decomposition leaves, PMU outputs |
| [`cluster-dispatch.md`](cluster-dispatch.md) | N-engine column-slice replication, `slice_cols`/`SliceAlign`, `axi_mux`, done/err aggregation; `cluster_set`/`cluster_tile` for the throughput SKU |
| [`pe-datapath.md`](pe-datapath.md) | `pe_dot`/`pe_dot_pipe`/`pe_dot_float`/`pe_dot_float_pipe`/`fp_dot`/`fp_mac` — the block-floating-point reduction model, `mac_step`, lane provisioning, measured FO4 state |
| [`coherence-dma.md`](coherence-dma.md) | `desc_engine`/`desc_fetch`, `inval_queue` (DmaInvalEn→CMO), `cpl_fifo`, `dram_timing` page commands, `mem_store`, `enq_arb`, `cmd_fifo`, `addr_check`, `cap_window`, `island_apb`, `axi_cut` |
| [`workload-autotuning.md`](workload-autotuning.md) | The inferred methodology — codec-of-policy (not profiler), frozen offline-PGO, operator-walk tracer, pattern cache, warm-up moving window, sub-code elevation, rejection/reshuffle, node shapes, provable MAC/s gains, the six directed tests, the QEMU/HF ladder |
| [`performance-algorithms.md`](performance-algorithms.md) | **Performance-improving algorithms & measured >60× GPT-2 results** — governing cycle equation, dual-slot `ReuseBSlots=2` residency (`70.92×` / `60.07×` on Storamic), shift-addressed flat panels, grouped INT8 + FP16 `lm_head` + `accmode=01` chaining, watermarked trail C-store, 8-FO4 pipelining, and gated Storamic ST-025 persistence |
| [`state-and-verification.md`](state-and-verification.md) | Current state — hyp-vs-production drift census, FO4 results (r17/r31–r41), the test surface, dormant-vs-live summary, open consumer seams and the ordered completion path |

## Reading order

For the *contract* read `../ai-matrix/isa-encoding.md` §7 then `descriptor-abi.md` here.
For the *compute path & >60× speedup mechanisms* read `gemm-sequencer.md` → `pe-datapath.md`
→ `cluster-dispatch.md` → `performance-algorithms.md`.
For the *optimization plane* read `policy-codec.md` → `subcode-autotuner.md` → `va-turbo.md`
→ `workload-autotuning.md`. For *bring-up/config* read `config-gates.md` → `coherence-dma.md`.
`state-and-verification.md` is the audit trail — read it last, or first if you want the
"what is actually on vs. off" answer.

## Ground rules for edits here

- These docs describe **hyp RTL state**, not aspiration. Every claim cites a file or marks
  itself as *inferred* (the workload-autotuner elevation) or *planned* (the completion path).
- The contract (`../ai-matrix/`) is normative; a divergence found here is a defect to close,
  not a license to fork the ABI.
- Licensing follows the RTL tier (**R**, `CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial`);
  docs carry no inline header per `AGENTS-licensing.md` `DOCS_UNDER_TIER`.
