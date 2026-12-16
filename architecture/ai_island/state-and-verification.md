# State and verification — the honest audit trail

What is actually elaborated, what reaches the datapath, what the timing numbers
do and do *not* mean, and the ordered path to close the open seams. This is the
doc to read first if you want "what is on vs. off" in one place.

## 1. What "FO4" means here (read before trusting any number)

Every `// order expect:` / `// sv-timing:` / OpenSTA seed in this tree is a
**structural estimate** from the `sv-timing` analyzer — `cost_model=fo4-v1`,
`ir=ir-v6`, `measurement=delay-v45`, package 0.1.0, parser v0.13.5 — at
**5000 MHz, 20 ps/FO4, margin 0.2**. It is a *screening objective against an
8-FO4 budget, never a physical timing closure*. Specifically:

- Path maxima are taken over **all reported module-local paths, including input/
  output paths and atomic operators labelled `multi_cycle`** — that label does
  **not** establish a legal multicycle exception.
- Two modules (`pe_dot` r37, `pe_dot_float` r34) carry a **† cross-generate
  composition caveat**: the frozen analyzer does not fully compose dependencies
  across generated arithmetic levels, so their numbers rank local regions and are
  **not** complete operand-to-result arrivals.
- Nameplate TOPS/GB/s figures (2.048 / 16.4 / 49.2 / 98.3) are **derived from
  config literals, not measurements**.
- `va_turbo_applied_level()` returns **0 always** — no approximate arithmetic is
  live regardless of what any plan says.

## 2. The dormant-vs-live map (the one-sentence answer, expanded)

The island is a **verified-but-dormant workload-adaptive engine**. Compartment by
compartment:

| Compartment | Module(s) | Elaborated? | Reaches datapath on live `AiCfgIsland`? |
|---|---|---|---|
| Submission/ABI | `desc_engine`,`desc_fetch`,`enq_arb`,`addr_check`,`cmd_fifo` | yes | **yes** — live path |
| Compute | `gemm_seq` + `pe_dot*`/`fp_*` + `cluster_dispatch` | yes | **yes** — dense GEMM runs |
| Completion/coherence | `cpl_fifo`,`mem_store`,`inval_queue`,`dram_timing`,`axi_cut`,`cap_window`,`island_apb`,`tile_sram` | yes | **yes** (`DmaInvalEn=1`) |
| L1 policy codec | `policy_codec`,`policy_steer`,`policy_topology`,`policy_publish` | yes | **no** — `PolicyCodecEn=0`; speculative inputs tied off |
| L2 sub-code | `policy_subcode` | yes | **no** — `PolicySubcodeEn=0`; outputs unconnected |
| VA-turbo plane | `va_turbo_*` (in `policy_pkg`) | yes | **no** — `VaTurboEn=0`; `applied_level=0` |
| Operand residency | `gemm_seq reuse_a/b` + `gemm_span` | yes | **no** — `reuse_*=0`, `VaTurboEn=0` |
| FP datapath | `pe_dot_float*`,`fp_mac`,`gemm_fp32_add` | yes | **yes** (`IslandFpEn=1`) — but FP *recipes* gated |
| DRAM backends | `dram_backend`,`dram_channels`,`dram_join`,`litedram_wrap` | yes | sim-AXI live; DDR4/LPDDR5 are bring-up SKUs |

**Net:** on the shipped plane the island is a correct, coherent, telemetry-emitting
dense GEMM engine. Every *optimization* compartment is present, timed, and
unit-tested — but gated off and/or unconnected. `AiCfgVaTurboTest` is the only
preset that turns the whole chain on (directed reuse verification only).

## 3. Hyp-vs-production drift census & frozen spec-reference policy (`analysis/ai-tree-drift.md`, 2026-10-26)

> **Standing rule — frozen spec-reference RTL (`corev_apu/ai_island/`).**
> `corev_apu/ai_island/` is treated strictly as **specs-like functional reference RTL** and
> is **excluded from further codebase edits**. Active timing/FO4 verification targets the
> hyp8 overlay (`build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/`,
> `out_rtl/`) and the harnesses under `verif/tb/ai_island/`, while every RTL/protocol/FO4
> delta discovered during verification is recorded in §3.1 below for a **deferred backport**.

Method: `diff -U0` per file pair; `+N`=prod-only, `-N`=hyp-only. The hyp overlay is
the **timing-reworked** copy; `corev_apu/ai_island/` is the **frozen functional reference**.

- **Almost every delta is `hyp-rework`** — the sv-timing emit / manual FO4 rewrite
  (hyp files are longer). No merge needed for those.
- **`g6lc_ai_gemm_seq.sv` is `both`** — the one file with a real functional delta:
  production carries **r68 `DotPipeInt` plumbing** (parameter,
  `gen_pe_int_comb`/`gen_pe_int_pipe_only`, `DotPipeAny`/`DOT_LATENCY`,
  `dot_valid_f/i`, `dot_sum_i`, `pe_float_en`, `dot_pipe_en`, `gen_dot_pipe_float`)
  + `axi_req_o` articulation that hyp lacks → **the only functional port owed**,
  per batch-1 step (d).
- **`g6lc_ai_pe_dot_pipe.sv` is byte-identical** (sha `2362054e…`) — the batch-1 (d)
  B1/B2 item lands there first.
- **`g6lc_ai_exec.sv` (core plane)** — hyp already carries the parallel `dot4`
  (A1 form) + 5-phase registered-product `ST_MMA` + `ST_RQ/ST_RQ_S/ST_RQ_R` 3-state
  requant (A4 form); prod-only lines are the *old serial* forms — **not a missing
  feature**.
- **DRAM files identical:** `dram_backend`, `dram_channels`, `dram_join`,
  `litedram_wrap` (0-hunk diffs). `island_cfg_pkg` differs by one comment
  (`g6lc_cfg_t` vs `cva6_cfg_t` naming alias).
- **Adjacent non-AI drift** (out of scope, noted): `g6lc_cluster.sv`,
  `g6lc_axi_2to1_mux.sv`, `g6lc_axi_lrsc.sv`, `g6lc_ara_attach.sv`, `g6lc_core_hb*`;
  hyp-only `g6lc_axi2apb_reg`/`axi2mem_reg`/`hart`/`soc`; prod-only `ariane.sv`.

**Current file inventory:** `corev_apu/ai_island/` holds **34 `.sv` modules** +
`include/` (3 pkgs). `Flist.hyp8_apu` elaborates the **synthesizable subset**;
present-in-tree but *not* in the synth flist: `cluster_set`, `cluster_tile`,
`fp_dot` (the `real`/throughput sim references) and `gemm_arplan` (staged,
uninstantiated — reverted per ai-hyp-r10). `fp_mac`, `pe_dot_pipe`, and all policy/
sequencer/coherence modules **are** in the flist.

### 3.1 Deferred Backport Ledger (hyp8 vs. frozen `corev_apu/ai_island/`)

Tracked implementation deltas, defect fixes, and FO4/area opportunities between
frozen spec-reference `corev_apu/ai_island/` and hyp8 (`out_rtl/`):

| Item | Locus | Finding / Delta | Deferred Backport Action |
|---|---|---|---|
| **BKP-1 (`L2EarlyBEn` config defect)** | `g6lc64_hyp8_config_pkg.sv:~374` | `g6lc_cfg` omitted struct field `L2EarlyBEn` (broke ~19 cone elaborations). Fixed in hyp8 config pkg. | Keep `L2EarlyBEn` populated across any regenerated/backported `g6lc*_config_pkg.sv`. |
| **BKP-2 (`DotPipeInt` r68 port)** | `g6lc_ai_gemm_seq.sv` | Only `both`-class drift: spec-reference carries r68 `DotPipeInt` + `axi_req_o` articulation; hyp8 carries r33/r41 FO4 splits. | Port r68 `DotPipeInt` plumbing into hyp8 `gemm_seq` before merging timing-reworked RTL back. |
| **BKP-3 (`desc_engine` `ST_SPAN` + two-stage grant)** | `g6lc_ai_desc_engine.sv` (r7 R4 + r39/r127) | Replaces combinational span math with `ST_SPAN` (`4'd10`) driving 3 parallel `g6lc_ai_mul_seq` instances (~35–66 cyc on accept; ~2 cyc on refusal). `desc_numfmt_granted` indexes `mask[desc_compute_numfmt]` (`accmode<2`), while `ST_PARSE` separately gates `!(desc_accumulate && !AccumulateEn)`. | Backport `ST_SPAN` + `g6lc_ai_mul_seq` when adopting 8-FO4 budget on reference tree; keep two-stage grant/execution split. |
| **BKP-4 (`policy_codec` r7/R5 window-gated 3-stage)** | `g6lc_ai_policy_codec.sv` | Splits `state_d` into `f1 → f2 → state_q` under 1-in-flight `win_busy` gate (`ready_o` low for 3 transit cycles; 4-cycle window). Preserves 100% bit-exact per-record state without 3-way forwarding muxes. | If backported, update `ifdef FORMAL` 1-cycle/always-ready properties in `tb_g6lc_ai_policy.sv` (`:77,84`) to match the 4-cycle window contract. |
| **BKP-5 (`policy_steer` r17 parallel join + `published_q` reset/area)** | `g6lc_ai_policy_steer.sv` + `g6lc_ai_policy_topology.sv` | Parallelizes 3-stage `i_codec` with 6-stage `i_topology` (+ 17-step shift-add `gen_service_window`) under `busy_q` ownership; masks `work_valid_o`/strobes with `!cancel`. However, `published_q` stores 34 redundant decoded bits (`policy`, `next_policy` in both `codec_q` and `published_q` = **68 extra flops**) and resets to `'0` (`policy_o=0` when `!seen` vs `17'h03332 = POLICY_BULK` in spec-reference and disabled mode). | Drop `.policy`/`.next_policy` from `codec_q` and `published_q` (-68 flops) and drive `policy_o = policy_decode(published_q.code)`, `next_policy_o = policy_decode(published_q.next_code)` combinationally to restore exact reset parity at lower area. |
| **BKP-6 (`policy_subcode` r7/R1 + r30/r40 + L2 elevation)** | `g6lc_ai_policy_subcode.sv` | Registers `ready_q`/`busy_q` 1 cycle behind `state_q == IDLE` (`r7 R1`), expands to 9-state FSM sharing one 32×32 `g6lc_ai_mul_seq` (`COST`/`SERVICE`/`TOTAL`) with `mul_owned_q` abort drain, and keeps fixed `EvaluationCycles=32` analytic self-charge (bit-exact winners/costs). Remaining `60.34 FO4` peak is `cost_q`/`service_q`. | Update `ifdef FORMAL` fixed-32-cycle counters in `tb_g6lc_ai_policy_subcode.sv` (`:1739-1814`) on backport; retire `cost_q`/`service_q` + `i_mul` altogether when landing the inferred PMU-measured L2 autotuner (`subcode-autotuner.md` §6). |
| **BKP-7 (`fp_mac` 10-stage CSA `fpnew_fma`)** | `g6lc_ai_fp_mac.sv` / `fpnew_fma` | hyp8 `fpnew_fma` is a fixed 10-stage CSA pipeline (`FP_LAT=10`, wrapper latency `2·10+2=22` cycles) regardless of `FpPipeRegs=3` default. | Align `FpPipeRegs` parameter/documentation with `FP_LAT=10` when backporting hyp8 FP leaf. |
| **BKP-8 (Gated Storamic + LiteDRAM mutual exclusion)** | `g6lc_ai_dram_backend.sv`, `g6lc_storamic_soc_cfg_pkg.sv` | Added `G6LC_HAVE_LITEDRAM` to `DirectBackendSelected` (`STORAMIC_BACKEND_CONFLICT`) and guarded `gen_need_litedram` under `` `ifndef G6LC_STORAMIC `` so Storamic builds exclude all LiteDRAM sources (`g6lc_ai_dram_channels`, `g6lc_ai_litedram_wrap`, `litedram_core`). | Backport the `G6LC_HAVE_LITEDRAM` conflict guard and `` `ifndef G6LC_STORAMIC `` LiteDRAM exclusion into `corev_apu/` when unifying the Storamic seam. |

## 4. The FO4 rework program — measured results

Board of record: frozen `sv-timing` executable (`hyp8-src/inputs/r20-sv-timing.exe`,
delay-v45). Method: measure module-local max FO4 before/after each single-module
task; keep/revert per `implementation-log.md`; zip-before-edit. Budget = **8 FO4**.

### Headline trajectory (structural, module-local max)

| Module | r0 | latest measured | Status |
|---|---:|---:|---|
| `island_top` | 1047.9 | **34.4–43.9** | E2/R7 splits landed; `rcls` mux + response fanout open |
| `gemm_seq` | 347.6 | **38.70** (r41) | r33 seed-capture + r41 receive/store cones; 194/392 paths >8 |
| `cluster_dispatch` | 150.5 | **34.3** (r18) | H1 prologue FSM landed |
| `policy_steer` | 178.0 | **27.25** (r17) | caller-split landed; codec/subcode cones remain leading |
| `policy_codec` | 149.7 | **36.90** (r38) | r6 family split + r38 parallel encode |
| `policy_subcode` | 96.4 | **30.40** (r40) | r32 rank + r40 SHAPE/fact ownership |
| `pe_dot` | 128.4 | **11.00**† (r37) | wired products + carry-save (r28 pattern) |
| `pe_dot_pipe` | ~45 | **14.8** | DotPipeInt landed (identical to prod) |
| `pe_dot_float_pipe` | 50.8 | **37.25** (r31) | decoded-operand window; final block-exp/conversion cone remains |
| `pe_dot_float` | 47.1 | **30.27**† (r34) | carry-save reduction; decode/product prep remains |
| `desc_engine` | 111.9 | **34.40** (r39) | R1+R4 ST_SPAN + r39 span saturation |
| `inval_queue` | 52.3 | **26.30** (r35) | AW skid + deferred B ownership |
| `gemm_fp32_norm`/`_add` | 46.25 | **36.45** (r36) | factored normalization |
| `exec` (core) | 283.0 | **31.6** | dot4 + requant phase work |
| `addr_check` | 20.0 | **8.5** | G6 65-bit shared end65 — **at budget** |
| `apb`,`enq_arb`,`dram_join`,`cpl_fifo`,`cmd_fifo`,`mem_store`,`coprocessor`,`acc_bank` | ≤28.9 | ≤28.9 | mostly at/under budget |

### Program phases (from `ai-fo4-program.md`)

- **r0–r16** — baseline + first passes; `island_top` 1047.9→~44 (the big win).
- **r17** — `policy_steer` caller-split: 165.0→**27.25** (topology 27.8, publish 8.0);
  codec 85.8 / subcode 80.3 remain the leading cones.
- **r18–r23** — GEMM windows: matched-board GEMM **172.2→98.0** (r18) → **48.70** (r23);
  FP stages 94.93→37.70; store plan 39.80→28.50; span 18.30.
- **r24–r30** — worst-module passes: pe_dot 128.37→45.80, codec 85.80→59.30,
  subcode 80.26→78.92 (exact operator narrowing), desc_engine →63.35 island max.
- **r31–r39** — nine-module queue (table above); each a single-module task with
  owner paths/mechanisms/gates.
- **r40–r41** — `policy_subcode` 44.55→**30.40**, `gemm_seq` 46.95→**38.70**.
- **r127** (core plane) — accumulate/float + `BootHoldCyc` directed-suite speedup.

**Open §6 rows:** R2 (AR planner consumer integration — landed then reverted twice,
planner module written but uninstantiated), R3, R6, R8, R9, R10, the gemm_seq
per-family split, `cluster_dispatch` H1 follow-ons, and every *functional* port
(§5).

## 5. Test surface

Benches live in **production `verif/tb/ai_island/`** (~43 `tb_g6lc_ai_*.sv`) and run
against *either* tree via `G6LC_AI_RTL_DIR` — the hyp overlay reuses the production
contract benches. Key harnesses:

- **`run-ai-island-policy-walk.sh`** — multi-job policy walk through the
  DMA-enabled island top (`gen_policy_walk.py` → `walk.json`); exercises codec/
  steer/subcode/publish across a job sequence.
- **`run-ai-island-dma.sh`** — DMA/submission path.
- Leaf benches: `tb_g6lc_ai_{gemm_backend,gemm_stripe,gemm_channels,gemm_concurrent,
  gemm_wide,island,island_dma,island_wide,desc_island,desc_formats,desc_reuse,
  desc_stripe,store_align,inval_queue,dram_*,cpl_fifo,cmd_fifo,enq_arb,addr_check
  (via island),cap_occupancy,pe_dot,pe_dot_pipe,pe_dot_float_pipe,fp_mac,mul_seq,
  arplan_eq,policy,policy_steer,policy_subcode,policy_resource,scale_ladder,
  throughput,exec_dot,atomics_aw}`.
- **C++ leaf oracles** (r31–r39 evidence): integer `pe_dot`/`pe_dot_pipe` checked
  against a C++ reference (75,536/12,000/12,000 + 73,008/8,995/9,015 checks at
  1/3/8 lanes, exact valid timing, bubbles, format changes, reset with outstanding
  transactions); float pipes vs. the existing C++ reference (5,028/5,024
  transactions, finite results within one ULP).
- **Host crates** (`ai-tensor/`): `ai-tensor-abi` (Desc64/NumFmt/MMIO mirror),
  `ai-tensor-ir` (`tile_gemm`, `va_blocking_tile`/`va_panels`, the va-turbo mirror
  functions, `select_workload`, `PromotionGates`), `ai-tensor-rt/stream.rs`
  (multi-tile streaming + `ReuseLease` epoch contract).
- **`verif/tb/ai_island/policy_approx.py`** — S0 accuracy harness on pinned HF model
  tensors; `--emit-bank N` emits measured `(precision_class, groups_log2)` bank
  entries, never pads; excluded-by-measurement list (BF16, FP8, INT4, approx
  multipliers).
- **hyp8 54-bench verification suite (`verif/tb/ai_island/run-hyp-suite.sh` +
  `run-hyp-island.sh`, Verilator `5.008-g6lc`):** **`PASS=50 FAIL=0 SKIP=4 BUILD-FAIL=0`**
  (48 `PASS` + 2 `PASS-XERR` + 4 `SKIP-TB`, `suite_rc=0`):
  - **48 PASS (`sim rc=0`):** all whole-island capstones (`island`, `island_wide`,
    `island_sim`, `island_dma_cpp`, `desc_island`, `desc_reuse`, `desc_stripe`,
    `throughput`), all GEMM/DRAM/PE cones (`gemm_stripe`, `gemm_wide`, `gemm_backend`,
    `gemm_channels`, `gemm_concurrent`, `gemm_span`, `arplan_eq` + mutant negative
    control catching `151,103/39,223,296` bad cases, `cluster_dispatch`, `dram_bw`,
    `dram_channels`, `dram_join`, `dram_join_wide`, `dram_backend_stripe`, `dram_stripe`,
    `dram_timing`, `pe_dot_pipe`, `pe_dot_int_cpp`, `pe_dot_float_cpp`,
    `pe_dot_float_pipe_cpp`, `fp_mac` 22-cyc CSA, `mul_seq`, `store_align`,
    `scale_ladder`, `inval_queue`, `cpl_fifo`, `cmd_fifo`, `enq_arb`, `cap_occupancy`,
    `addr_check`, `enq_ready`, `exec_dot`, `lrsc_za64rs`), `desc_formats` (all 1,024 flag
    combos × 4 masks, `ST_SPAN` + two-stage grant/AccumulateEn), **all 5 policy benches**
    (`policy` 169,381 accepted records, `policy_publish` 17 checks, `policy_steer` 5,568
    topologies / 23 publications / 29 cancels, `policy_steer_cpp` 190,946 records,
    `policy_subcode_cpp` 13,574 cases / 120,379,709 checks + `CacheEn=1` 15,291,583
    checks), and **the gated Storamic benches** (`storamic_backend` 727 checks across 6
    formats + `accmode=01` + `reuse_a/b` + ST-025 `save->cut->restore` + `SLVERR` vs
    gate-off parity with `0` LiteDRAM files; `storamic_island_cpp` whole-island DMA +
    Storamic + ST-025).
  - **High-level `ai-tensor` → hyp8 + Storamic RTL GPT-2 benchmark (`ai-tensor/tools/run_gpt2_storamic_rtl_bench.py`, `ai_tensor.storamic_rtl`; full mechanistic derivation in [`performance-algorithms.md`](performance-algorithms.md)):**
    - *Live 512-MAC/cycle GPT-2 decode (`PeLanes=512`, `AccTile=1024×512×512`, `ReuseBSlots=2`):* `1×512×512` INT8 cold `133,478` → resident `1,882` cycles (**`70.92×`**, `r_beats` `32,832 → 64`, `LB=0`); dual-slot `2×(1×256×512)` cold `133,836` → resident `2,228` cycles (**`60.07×`**); `distilgpt2` `d_model=768` (`512+256` `va_panels`) bit-exact vs PyTorch; ST-025 `save->power_cut->restore` verified bit-exact without host reload.
    - *7-format + residency stack (`8×8×16`, `PeLanes=8`, Storamic):* `FP32` cold `1,329` → `FP32` res `778` (`1.71×`) → `FP16`/`BF16` `817` (`1.63×`) → `INT8`/`FP8` cold `561` (`2.37×`) → `INT8` res `A+B` `394` (**`3.37×`**) → `INT4` res `A+B` `330` (**`4.03×`**), bit-exact vs `gemm_native`.
    - *End-to-end PyTorch `GPT2LMHeadModel` KV-cache autoregressive decode (`9/9` projections offloaded, `0` fallbacks):* `FP32` `accmode=01` baseline `223,617` cycles (`37,072` `r_beats`) → `distilgpt2-va-select` recipe (`int8-dynamic` blocks + `FP16` `lm_head` + `FLAG_REUSE_B`) **`85,165` cycles** (**`2.63×` total / `2.72×` KV-decode step speedup**, **`3.68×` read-beat reduction**, `63` `POLICY_DECODE` hardware commits, `cosine=0.999999`, exact greedy token match).
  - **Companion integration / lint / host checks (all PASS):** 16-job DMA policy walk
    (`gen_policy_walk.py` → `Vtb_g6lc_ai_island_dma`, 16/16 OK jobs, 14,008 cycles);
    `lint_g6lc_ai_island_clusters` (`HYP_LINT_ONLY=1` for `CLUSTERS=1,2,4`); two-pass C++
    PGO/LTO (`HYP_SIM_PGO=1` on `gemm_span`); and host `ai-tensor` (`106` Rust tests +
    `346+2` Python tests + `16` subtests passed, `0` failed).
  - **2 PASS-XERR:** `dram_class2` (`DramClass=2` LPDDR5 expected `"has no PHY"` refusal)
    and `storamic_litedram_excl` (`StoramicEn=1` + `G6LC_HAVE_LITEDRAM` expected
    `"STORAMIC_BACKEND_CONFLICT"` refusal).
  - **4 SKIP-TB / known harness limits:** `atomics_aw`, `lrsc`, `litedram_wrap` (Verilator
    5.008 `ZERODLY` `#0` settle rejection), and `pe_dot` (documented `always_comb`
    packed→unpacked harness limitation in `tb_g6lc_ai_pe_dot.sv:19-51`; combinational PE
    validated via `gemm_seq` goldens).

## 6. The ordered completion path

Composition of verified compartments — no new arithmetic. Each step behind the
existing `ai_cfg_t`/`island_cfg` gates:

1. **Functional port (correctness first):** land **DotPipeInt (r68)** into hyp
   `gemm_seq` (the only `both`-class drift); copy the 4 prod-only reference files
   (`cluster_set`,`cluster_tile`,`fp_dot`,`fp_mac`) byte-exact per closure step (b);
   keep `pe_dot_pipe` identical.
2. **Wire L1 codec consumers:** `sample_i`/`next_addr_i`/`mispredict_i`/
   `exact_zero_i`/`opcode_i`/`balance_i` from sequencer/descriptor;
   `batch_first`/`batch_last` real boundaries (→ `continuous`/sticky-decode);
   `policy.prefetch_depth → ar_max_i`; `flags[26:24]` optional class hint.
3. **Wire L2 sub-code:** `subcode_o`/`topology_o → cluster_dispatch.slice_cols` +
   sequencer steering; then the inferred measured-autotuner elevation (pattern
   cache, warm-up window, rejection) per `workload-autotuning.md`.
4. **Re-land R2** (AR planner consumer) — the planner module is written and timed
   but uninstantiated after two reverts; the consumer-side receive/MAC timing is
   the known fault.
5. **VA-turbo applied plan** → operand fetch/convert path, *only* after the four
   `PromotionGates` witnesses exist on real workloads; `applied_level` stays 0
   until then.
6. **Enable compartment-by-compartment** on a config (never loosen a gate):
   `PolicyCodecEn → PolicyBenefitEn → PolicySubcodeEn → PolicySubcodeCacheEn`,
   `VaTurboEn` last and only with `IslandFpEn`.
7. **Prove:** the six codec tests + six autotuner tests on simulated LLM/imagegen
   matricials → operator-walk tracer offline-PGO → QEMU+HF MAC/s vs. nameplate.

## 7. Honest bottom line

The hyp8 island is **functionally complete for dense GEMM and architecturally
complete for workload adaptation** — every policy compartment is built, decomposed
for timing, and unit-tested. What is missing is *not* mechanism but *connection*:
the decoded outputs are telemetry, the speculative inputs are tied off, and the
config gates keep the whole optimization plane dark on the shipped build. The FO4
numbers are structural screens trending down (island_top 1047.9→~44, gemm_seq
347.6→38.7, the policy cones 178→~30), not closure — and the two † modules plus the
`multi_cycle` labels mean no physical 8-FO4 or STA claim is made anywhere. The path
forward is wiring verified compartments behind existing gates, in the order above,
with the codec-of-policy methodology (`workload-autotuning.md`) as the spec for
what the wired plane should do.
