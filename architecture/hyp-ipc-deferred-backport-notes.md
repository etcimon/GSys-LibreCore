# Deferred Backport & Broader Architectural Notes — `hyp` (`out_rtl/`) Waves 1–4 Aggregation

**Status: engineering handoff and architectural backport specification, not compiled RTL.**
Per `AGENTS.md` (`out_rtl/` $\to$ `build-platform/workspace/hyp/`), low-FO4 timing-workspace
throughput, contention, write-combining, and 128-bit instruction-supply upgrades were implemented
and verified directly inside `build-platform/workspace/hyp/hyp_redesign_core_8fo4` and
`build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4` so their interaction with staged decode,
staged rename, banked IQ arbitration, FLU writeback reservation, 8-FO4 register boundaries, and
cluster coherence could be measured in place while keeping canonical `core/` untouched.

This aggregated specification separates:
1. **Part I — Validated `hyp` workspace implementations (Waves 1–4) queued for canonical `core/` &
   `corev_apu/` backport** (including module-by-module stage-difference guidance, timing/area/DFT
   notes, and measured benchmark deltas),
2. **Part II — Promoted `verif/` leaf testbenches, remote campaign runners, and diagnostic tooling**
   organized out of `.devin-tmp/` to gate canonical backport in lockstep, and
3. **Part III — Broader multi-module canonical redesigns still deferred** beyond the current `hyp`
   8-FO4 datapath (to land on canonical `core/` / `corev_apu/` prior to the next `sv-timing` emit).

---

## Measured Progression Across Waves 1–4 (`g6lc64_hyp8` Scalar & 4-Core `g6lc64_hyp8_mc` @ `DramLatency = 80`)

All multicore numbers below are measured with active **`SOFT_LADDER_BUILD_VLT_ARGS=-GDramLatency=80`**
echoed in `[mc_cache] dram_latency=80` (`hyp8-earlyb8-lat80` baseline $\to$ `hyp8-ipc3-mc-lat80`
Wave 3 $\to$ `hyp8-ipc4e-mc-lat80` Wave 4) alongside scalar `g6lc64_hyp8` (`hyp8-ipc3-scalar-casfix3`
Wave 3 $\to$ `hyp8-ipc4d-scalar` Wave 4):

| Benchmark | Baseline (`hyp8_mc @ lat=80`) | Wave 3 (`scalar` / `mc@lat80`, `FetchWidth=64`) | **Wave 4 (`scalar` / `mc@lat80`, `FetchWidth=128` + `64B WC`)** | **Total Gain vs Baseline (`scalar` / `mc@lat80`)** |
|---|---|---|---|---|
| `mc_nopshort` (`ITER=2000`, 48 B RVI loop) | `0.5129 IPC` (`46,829` cy) | `1.9082` / `1.8495 IPC` (`12,586` / `12,986` cy) | **`2.2589 IPC`** (`10,632` cy) / **`2.2160 IPC`** (`10,838` cy) | **`4.40×` / `4.32×`** (`+18.4%` / `+19.8%` over Wave 3) |
| `mc_nopstream4` (`ITER=300`, straight RVI) | `~1.000 IPC` (`~60,600` cy) | `1.2959` / `1.2694 IPC` (`46,775` / `47,754` cy) | **`1.9042 IPC`** (`31,833` cy) / **`1.8467 IPC`** (`32,825` cy) | **`1.90×` / `1.85×`** (**`+46.9%` / `+45.5%`** over Wave 3) |
| `mc_aluunroll` (`ITER=400`, unrolled RVI) | `0.7077 IPC` (`19,244` cy) | `1.2326` / `1.1712 IPC` (`11,049` / `11,628` cy) | **`1.7259 IPC`** (`7,891` cy) / **`1.6436 IPC`** (`8,286` cy) | **`2.44×` / `2.32×`** (**`+40.0%` / `+40.3%`** over Wave 3) |
| `mc_aluflat` (`ITER=100`, straight RVI ALU) | `0.8601 IPC` (`23,508` cy) | `1.2332` / `1.1635 IPC` (`16,395` / `17,377` cy) | **`1.7611 IPC`** (`11,481` cy) / **`1.6196 IPC`** (`12,484` cy) | **`2.05×` / `1.88×`** (**`+42.8%` / `+39.2%`** over Wave 3) |
| `mc_aluind` (`ITER=1000`, 40 B RVI ALU loop) | `0.4557 IPC` (`21,986` cy) | `1.7939` / `1.6735 IPC` (`5,585` / `5,987` cy) | **`1.7991 IPC`** (`5,569` cy) / **`1.7083 IPC`** (`5,865` cy) | **`3.95×` / `3.75×`** |
| `mc_nopstream2` (`ITER=300`, straight RVC) | `1.7270 IPC` (`35,099` cy) | `2.5313` / `2.4612 IPC` (`23,947` / `24,629` cy) | **`2.6668 IPC`** (`22,730` cy) / **`2.5356 IPC`** (`23,906` cy) | **`1.54×` / `1.47×`** (`11,303` 4-wide retire cy) |
| `mc_depchain` (`ITER=400`, serial `ADD`) | `0.1356 IPC` (`9.01` cy/link) | `0.2445` / `0.2390 IPC` (`5.0` cy/link) | **`0.2443 IPC`** (`16,450` cy) / **`0.2386 IPC`** (`16,842` cy) | **`1.80×` / `1.76×`** (`5.0` cy/link) |
| `mc_loadhit` (`ITER=200`, L1 load stream) | `~0.24 IPC` | `0.2865` / `0.2731 IPC` (`37,070` / `38,892` cy) | **`0.2863 IPC`** (`37,095` cy) / **`0.2746 IPC`** (`38,679` cy) | **`+19%` / `+14%`** (`hlbuf = 1,058`) |
| `mc_branchy` (`ITER=500`, xorshift CF) | `~0.17 IPC` | `0.1871 IPC` (`104,972` cy) | **`0.1780` / `0.1773 IPC`** (`110,321` / `110,768` cy) | `+4.7%` (see §1.2 cold-TAGE note) |
| **`st_stream` (`150k` cy @ `DramLatency=80`)** | `0.0492 IPC` (`1,822` `aw_fire`, `81.0` cy/st) | `0.3319 IPC` (`12,419` `aw_fire`, `12.08` cy/st) | **`0.5676 IPC`** (`85,128` ret, **`21,278` `SD`s -> `2,662` `l2_posted`**, `7.04` cy/st) | **`11.54×` @ `lat=80`** (**`+71.0%`** over Wave 3; `mem_nready: 130,228 -> 0`) |
| `mc_l2_write_read` (`64 KiB` @ `DramLatency=80`) | `0.0645 IPC` (`174,924` cy) | `0.1091 IPC` (`103,458` cy, `exit=0`) | **`0.1091 IPC`** (`103,499` cy, `exit=0`) | **`1.69×` @ `lat=80`** (`-71.4k` cy) |

- **Correctness & Lint Gates:**
  - `check_cfg` across `scalar`, `smt2`, and `mc`: **PASS** (`FETCH_WIDTH=128`, `INSTR_PER_FETCH=8`, `WriteCombineEn=1`).
  - Promoted leaf suites: `run-axi-write-combiner.sh` (Tests 1–7 + `+oracle_negative`), `run-dram-latency.sh` (`Latency=0/32` & `80/64`), `run_icache_atrans_leaf.sh` (`span=13`, `+oracle_negative`, late-atrans mutant), `run_loop_buffer_leaf.sh` (`DATA_W=64` & `DATA_W=128` unaligned-header `BASE_PC=0x8000_1004` `II=1.0` replay): **ALL PASS**.
  - Core Verilator lint (`scalar`, `smt2`, `mc`) and full-testharness Verilator lint (`scalar`, `smt2`): **0 fatal diagnostics**.
  - Architectural smokes: **`14/14` (`100%`)** scalar smokes (`exit=0`, including `hyp8_amocas`, `hyp8_zicclsm`, `hyp8_sv39_load`, `hyp8_zkn_kat`, `hyp8_ghost_commit`, `hyp8_csr_flush_skip`) and **`6/6` (`100%`)** multicore smokes + `zacas_amocas_d` + `mc_l2_write_read` (`exit=0`).

---

## Part I — Validated `hyp` (`out_rtl/`) Implementations Queued for Canonical `core/` & `corev_apu/` Backport

### 1.1 Configuration & Legality Surface (`core/include/`)
- **`config_pkg.sv` & `build_config_pkg.sv`:**
  - **`FetchWidth` (`FETCH_WIDTH`):** Explicit configurable fetch parcel width (`0` auto-derives legacy
    `32`/`64` bits; explicit `{32, 64, 128}` selects `FETCH_WIDTH` and derives `INSTR_PER_FETCH =
    FETCH_WIDTH / 16` under RVC or `FETCH_WIDTH / 32` without RVC). Legality assertions enforce
    `FETCH_WIDTH <= ICACHE_LINE_WIDTH` and `IcacheLineBufEn -> (ICACHE_LINE_WIDTH == 128 && FETCH_WIDTH == 64)`.
  - **`IcacheLineBufEn`:** Same-line upper-64b I\$ line buffer (`READ_LB`) for 64-bit fetch profiles
    backed by 128-bit I\$ lines (`0` when `FETCH_WIDTH == 128`, which consumes the full 128-bit line
    directly in a single beat).
  - **`MultiAluWbEn`:** Adds `3` dedicated writeback ports (`NrWbPorts = BaseWb + 3 = 7`) when
    `SuperscalarEn && NrALUs >= 4`, exposing all four ALUs simultaneously without `FLU_WB` port sharing.
  - **`WriteCombineEn`:** Enables the synthesis-clean post-hub 64-byte AXI write-combining merger
    (`g6lc_axi_write_combiner`) on `g6lc_cluster`.
  - **`L2WriteTrackDepth` & `L2ReadTrackDepth`:** Legality set widened from `{2, 4, 8}` to
    `{2, 4, 8, 16, 32}` so high-latency multi-level (`L2` + `L3`) posted-write configurations sustain
    $\ge \lceil \text{DramLatency} / \text{II}_{\text{burst}} \rceil$ concurrent tracked writes.
- **`g6lc_hyp_pkg.sv`:**
  - `FeNextlineTagged` (24-bit PC tag + 2-bit saturating confidence hysteresis on `g6lc_fe_nextline`,
    plus `II=1.0` `g6lc_loop_buffer` replay & unaligned-header/post-`ov2` re-arm).
  - `IqEarlyWake` (deterministic `T+1` / `T+2` / `T_ld` early wakeup + `II=1` cut-through dispatch reload).
- **Target packages (`g6lc64_hyp8_config_pkg.sv`, `g6lc64_hyp8_mc_config_pkg.sv`):**
  - `FetchWidth = 128` (`INSTR_PER_FETCH = 8`), `WriteCombineEn = 1`, `MultiAluWbEn = 1`,
    `NrCommitPorts = 4`, `G6LCConfigNrScoreboardEntries = 64`, `G6LCConfigDcacheIdWidth = 3`,
    `L2EarlyBEn = 1`, `L2WriteTrackDepth = 32`, `BPGhistLen = 32`, `BPTageTables = 4`,
    `BPTageTableEntries = 128`, `BPTageTagBits = 9`, `BPIndirectEntries = 64`, and `rtabEntries = 8`
    under `OoOEn`.
  - *Canonical backport rule:* All default `cv32a6_*`, `cv64a6_*`, and minimal `g6lc64_*` packages keep
    `FetchWidth = 0` (legacy `32`/`64`), `IcacheLineBufEn = 0`, `MultiAluWbEn = 0`, and
    `WriteCombineEn = 0`, preserving zero-delta elaboration and netlist identity on non-server targets.

### 1.2 128-Bit Frontend Supply, Sub-Line PMP & Branch Prediction (`core/cache_subsystem/`, `core/pmp/`, `core/frontend/`, `core/fetch_B/`)
- **Full-line 128-bit I\$ fetch + 2-beat non-cacheable sub-line assembly + sub-line PMP (`g6lc_icache.sv`,
  `pmp_data_if.sv`):**
  - Parameterized `RDATA_WIDTH = G6LCCfg.FETCH_WIDTH` (`FETCH_OFF_HI = $clog2(FETCH_WIDTH/8) - 1`).
    Under `FETCH_WIDTH = 128` (`ICACHE_LINE_WIDTH = 128`), a cacheable hit delivers all `16` bytes (`4`
    RVI or `8` RVC parcels) in one response window (`mc_nopstream4`: `46.8k -> 31.8k` cy, **`+46.9%`**;
    `mc_aluflat`: `16.4k -> 11.5k` cy, **`+42.8%`**; `mc_aluunroll`: `11.0k -> 7.9k` cy, **`+40.0%`**).
  - **Sub-line PMP (`pmp_data_if.sv`):** Evaluates execute permission across both 8-byte halves of a
    16-byte fetch (`fetch_hi_allow_o` checks `(paddr & ~64'hF) | 64'h8`). When `vaddr[3] == 0` has
    lower-half allow and upper-half deny (`!icache_areq_i.fetch_hi_allow`), `g6lc_icache` substitutes
    `NOP` (`32'h0000_0013`) in `[127:64]` without faulting the legal lower half; when `vaddr[3] == 1`
    starts directly in the denied upper half (`eff_fetch_ex`), an exact instruction access fault fires
    immediately.
  - **4 KiB page-straddling & non-cacheable 64-bit AXI fetches (`g6lc_icache.sv`):** If an unaligned
    `vaddr` sits on the last 8-byte word of a 4 KiB page (`vaddr[11:3] == 9'h1FF`), `g6lc_icache` marks
    only the upper half invalid (`NOP`-padded) rather than crossing an untranslated page boundary; on
    non-cacheable regions (`AxiDataWidth = 64 < FETCH_WIDTH = 128`, e.g. bootrom `0x10000`), a 1-bit
    `nc_hi_q` / `nc_lo_data_q` state machine gathers both 64-bit beats into a complete 128-bit window.
  - *Backport note:* Canonical `core/cache_subsystem/cva6_icache.sv` returns hits in `READ` rather than
    `hyp8`'s registered `READ_V` stage; carry over the `FETCH_OFF_HI` muxing, `nc_hi_q` 2-beat NC
    gatherer, and `pmp_data_if` `fetch_hi_allow_o` sub-line check directly.
- **Unaligned-header & post-`ov2` 1-cycle loop buffer (`g6lc_loop_buffer.sv`, `frontend.sv`):**
  - Scaled capacity to `DEPTH = 8` windows (`8 × 16 B = 128 B` at `FETCH_WIDTH = 128`, `LOW_W = 7`),
    keeping literal `[6:0]` / `[5:0]` slice widths so Verilator and synthesis never form zero-width
    slices.
  - **Non-block-aligned loop header fix:** `frontend.sv` fetches cursor `0` at `base_q` (e.g.
    `0x8000_0024`), while subsequent sequential FTQ windows `cursor >= 1` are block-aligned at
    `{base_q[VLEN-1:ALIGN], {ALIGN{1'b0}}} + (cursor << ALIGN)` (`0x8000_0030`, `0x8000_0040`, ...).
    Updating `pc_low_sum`, `fill_low_sum`, and `pc_cur_d` for `cursor != 0` unlocked `hlbuf = 8,003` on
    `mc_nopshort` (`16,605 -> 10,632` cy = **`2.2589 IPC`, `4.40×` over baseline**) and `hlbuf = 1,058`
    on `mc_loadhit`!
  - Retains Wave-2 post-`ov2` epoch re-arm (`arm_epoch_q != epoch_i`), `~want_pf_q` demand-fill
    decoupling, 1-cycle `consume_o` wrap preload, FDIP pause under `lbuf_active | lbuf_hold`, and
    draining-I\$ collision wait.
- **Tagged 2-bit confidence-hysteretic next-line predictor & scaled TAGE/loop predictors
  (`g6lc_fe_nextline.sv`, `g6lc_fe_btb_check.sv`, `g6lc_fe_override.sv`, `g6lc_bp_top.sv`, `frontend.sv`):**
  - 24-bit PC tag + 2-bit saturating confidence (`lconf_q`), Stage-S `!ov2_valid_o` 1-cycle shadow
    suppression, and `next_pc - 2` straddled-RVI `resolve_train` guard.
  - Scaled `g6lc_bp_loop` (`NR_ENTRIES = 64` when `BPTageTableEntries >= 128`) and `g6lc_bp_statcor`
    (`4 × BPTageTableEntries`) in `g6lc_bp_top.sv`, with `4 × 128` TAGE (`BPGhistLen = 32`,
    `BPTageTagBits = 9`).
  - *Trade-off / backport note on `mc_branchy` (`104,972 -> 110,321` cy):* Widening `INSTR_PER_FETCH`
    from `4` to `8` increases `ROW_W = $clog2(INSTR_PER_FETCH)` from `2` to `3` in TAGE/statcor slot
    hashing and halves `N_BANKS` per row (`128 / 8 = 16` rows vs `64 / 4 = 16` rows); on short 500-iter
    cold microbenchmarks, cold allocation across 4 tables costs `~5%` extra warm-up cycles while
    preventing multi-branch aliasing in larger server footprints. Convert `g6lc_bp_tage_table` from
    flip-flops to `tc_sram` before scaling `BPTageTableEntries >= 512` in canonical `core/frontend/`.

### 1.3 Dispatch Cut-Through, Deterministic Early Wakeup, 4-ALU WB, 4-Wide Commit & Zacas `AMOCAS.W/D/Q` (`core/ooo/`, `core/`)
- **Cut-through `II = 1` dispatch reload (`g6lc_ooo_dispatch.sv`):**
  - `head_avail = head_empty || grp_consume` with flop-derived `cf_load_idx` and
    `rvfi_issue_pointer_i + grp_lane_cnt_q` (`cfifo = 0` across all 12 benchmarks).
- **Multi-tier deterministic early wakeup (`g6lc_ooo_dispatch.sv`, `load_store_unit.sv`, `ex_stage.sv`,
  `issue_stage.sv`):**
  - `iqi_take[0..2]` (`T+1`) wakeup for dedicated-pipe `LAT_ALU_LOW` ops (`5.0` cy/link), `iss_pop`
    (`T+2`) wakeup for `LAT_ALU_FULL` / `CTRL_FLOW` / 1-stage `AES` (`6.0` cy/link), and pre-pipe
    `load_early_valid_o` (`T_ld`) wakeup for integer loads (`-1` cy load-use).
- **False-contention removals (`issue_read_operands.sv`):**
  - Gate `ss_raw` by `oa_en` (`!ooo_renamed`), gate `mult_wb_block` by `!HypCfg.WbReserve`, restrict
    `lsu_hold` on ports `i > 0` to memory ops, and sample `orig_instr_aes_bits` from the active
    `aes_valid_n` lane.
- **Dedicated 4-ALU writeback (`NrWbPorts = 7`) & symmetric 4-port non-store commit (`ex_stage.sv`,
  `g6lc_flu_reserve.sv`, `g6lc_iq_arb.sv`, `commit_stage.sv`, `g6lc_rob.sv`, `g6lc_rvfi.sv`):**
  - Exposes `ALU2..ALU4` on `xalu_wb[0..2]` (`cap2` + `ack_full` up to `11,303` 4-wide retire cycles on
    `mc_nopstream2` and `5,986` 4-wide retire cycles on `mc_nopshort`).
- **Complete Zacas `AMOCAS.W/D/Q` fixes (`wt_dcache_missunit.sv`, `issue_read_operands.sv`,
  `commit_stage.sv`, `g6lc_ooo_dispatch.sv`, `verif/tests/custom/hyp8_amocas.S`):**
  - 2-beat `AMOCAS.Q` RMW + mismatch write-suppression in `wt_dcache_missunit.sv`; 3-phase registered-RF
    pair gather + `rs2 == x0` / `rd == x0` norm guards in `issue_read_operands.sv`; latch-free `dual_we`
    port-1 commit write in `commit_stage.sv`; and `arch_odd_prd_q` (`amap[hart][rd|1]`) `PRF_MIRROR`
    port-1 routing in `g6lc_ooo_dispatch.sv` (`hyp8_amocas` & `zacas_amocas_d` **PASS `exit=0`**).

### 1.4 Post-Hub 64-Byte Full-Line Write Combining & Memory-Hierarchy Contention (`corev_apu/`, `core/cache_subsystem/`)
- **Coherence-exact post-hub 64-byte AXI write combiner (`g6lc_axi_write_combiner.sv`, `g6lc_cluster.sv`):**
  - **Architectural placement (`IPC-J3`):** On `g6lc64_hyp8_mc`, L1 coherence lines are `LINE_B = 16` B
    (`DCACHE_LINE_WIDTH = 128`) while L2/L3 lines are `64` B (`L2LineWidth = 512`). Instantiating a
    single shared `g6lc_axi_write_combiner #(.LINE_BYTES(64))` (`i_hub_write_combiner`) at the
    post-hub coherence serialization trunk (`hub_mem_req -> hub_wc_req -> g6lc_l2_top`) preserves
    **100% exact 16-byte L1 snoop invalidations** in `g6lc_coherence_hub`, avoids `4×` per-core buffer
    area replication, and orders globally against all cores' `AR`, `ATOP`, `SC`, and `CMO` requests.
  - **Microarchitecture & deadlock freedom:** 2-slot ping-pong 64-byte line buffer (`8 × 8 B` beats)
    with contiguous span tracking `[slot_first_q .. slot_last_q]` so partial/unaligned flushes emit a
    single legal `BURST_INCR` without zero-strobe interior holes; 4-deep early-`B` response FIFO;
    unified single-point `slot_sealed_d` / `wr_slot_d` transition; and unconditional `W` completion
    when `aw_pend_v_q == 1` even if `up_req_i.ar_valid == 1` simultaneously (caught by `hyp8_zicclsm`
    under `g6lc_coherence_hub`'s 1-cycle `AW -> wq` pipeline and locked down by Test 7 in
    `verif/tb/uncore/tb_g6lc_axi_write_combiner.sv`).
  - **Measured impact on `st_stream` @ `DramLatency = 80`:** `21,278` `SD`s coalesced into **`2,662`
    `l2_posted` bursts (`7.993` stores/burst = `99.92%` full-line efficiency)**; `mem_nready` fell from
    `130,228` $\to$ **`0`**, `wbuf_full` from `112,725` $\to$ **`0`**, `rtab_full` from `93,780` $\to$
    **`0`**, lifting `st_stream` IPC from `0.0492` (base) / `0.3319` (Wave 3) to **`0.5676 IPC`
    (`11.54×` over baseline, `7.04` cy/store — completely hiding 80-cycle DRAM latency down to the
    core-side 1-store/7-cy LSU floor!)**.
- **L2 0-turnaround hit Beat-0 fast path (`g6lc_l2_top.sv`), `L2WriteTrackDepth = 32`, `rtabEntries = 8`
  (`g6lc_hpdcache_subsystem.sv`), and `g6lc_tb_dram_latency.sv` 64-deep `wr_fifo`:**
  - `g6lc_l2_top.sv` serves Beat `0` directly in `S_HIT_WAIT` on `data_rvalid_any` (`hit_beat_q` jumps
    straight to `1` in `S_HIT_RESP`), saving `1` cycle on every L2 hit when `rd_r_valid` is idle.
  - *Canonical backport target:* Copy `g6lc_axi_write_combiner.sv` to `corev_apu/src/`, wire
    `i_hub_write_combiner` into `corev_apu/src/g6lc_cluster.sv` + `corev_apu/Flist.cluster`, port the
    Beat-0 `S_HIT_WAIT` fast path to `corev_apu/l2_cache/g6lc_l2_top.sv`, and expose `DcacheRtabEntries`
    in `config_pkg.sv` / `core/cache_subsystem/cva6_hpdcache_subsystem.sv`.

---

## Part II — Promoted Verification, Benchmarking & Diagnostic Assets (`verif/`)

All reusable leaf benches, negative-mutation runners, remote campaign scripts, and diagnostic tools
created during the `hyp` Waves 1–4 campaign have been promoted out of `.devin-tmp/` into structured
`verif/` directories (with `MIT` SPDX headers and zero destructive cleanup commands):

| Path | Role |
|---|---|
| `verif/tb/uncore/tb_g6lc_axi_write_combiner.sv` & `run-axi-write-combiner.sh` | Standalone Verilator leaf bench (Tests 1–7: `8×8B -> 1×64B` merge, partial/reverse/byte-lane merges, `AR` read-after-write drain, MMIO ordering, and coherence-hub `aw_pend + W + AR` coincidence) + `+oracle_negative` gate |
| `verif/tb/uncore/run-dram-latency.sh` | Standalone runner for `tb_g6lc_tb_dram_latency.sv` across `Latency=0/32` and `Latency=80/64` (`wr_fifo` non-blocking B-channel absorption) |
| `verif/tb/core/tb_g6lc_cfg_check.sv` | Minimal `check_cfg` legality bench across `scalar`, `smt2`, and `mc` `hyp8` packages |
| `verif/tb/core/tb_g6lc_loop_buffer_rearm_hyp8.sv` & `verif/regress/remote/hyp8/run_loop_buffer_leaf.sh` | Directed `DATA_W=64` & `DATA_W=128` leaf verifying unaligned-header (`BASE_PC = 0x8000_1004`) arming, post-`ov2` epoch re-arm, and `II = 1.0` continuous replay |
| `verif/regress/remote/hyp8/run_icache_atrans_leaf.sh` | 3-way `g6lc_icache` translation/PMP/kill leaf (`span=13`, `+oracle_negative`, and `-DHYP8_MUT_LATE_ATRANS` regression detector) |
| `verif/regress/remote/hyp8/lint_hyp8_core_local.sh` & `lint_hyp8_testharness_local.sh` | 3-target (`scalar`, `smt2`, `mc`) core & full-testharness Verilator lint gates |
| `verif/regress/remote/hyp8/run_hyp8_ipc_suite.py` & `launch_hyp8_ipc_campaign.sh` | End-to-end local-gate + closure-stage + parallel remote `g6lc64_hyp8` & `g6lc64_hyp8_mc @ DramLatency=80` build and 14-smoke / 12-benchmark IPC campaign harness |
| `verif/devtools/analysis/{ab_compare_mc_results.py,harvest_ipc_census.py}` | Matched A/B multicore cycle comparator and `[stall-census]` / `[fe-supply]` / `[disp-supply]` / `[mc_cache]` / `[mc_hub]` harvester |
| `verif/devtools/core-debug/{probe_amocas_flow.py,reconstruct_socw_writes.py,ab_st_stream_compare.py}` | Zacas `AMOCAS.Q` `+smt_flow_trace` filter, `[socw]` AXI write-beat memory reconstructor, and parallel 150k-cycle `st_stream` A/B runner |
| `verif/devtools/harness/{aggregate_ckpt_shards.py,launch_ckpt_shards.py,ckpt_verify_orchestrator.py,remote_procs_status.py}` | Multi-shard Storamic checkpoint orchestrator/aggregator and remote harness process/load inspector |

---

## Part III — Broader Multi-Module Architectural Redesigns Still Deferred to Canonical `core/` & `corev_apu/`

With 128-bit fetch (`1.62–2.26` RVI IPC, `2.54–2.67` RVC IPC) and post-hub 64-byte write combining
(`0.5676 IPC` = `7.04` cy/store at `DramLatency = 80`) now live and verified in `hyp`, the post-Wave-4
census isolates three remaining multi-module bottlenecks that require canonical `core/` / `corev_apu/`
redesign **prior to the next `sv-timing` emit pass**:

1. **Split Load AGU + Store AGU Dual-Port LSU Issue & Dual-Store Commit (`core/issue_read_operands.sv`,
   `core/ex_stage.sv`, `core/load_store_unit.sv`, `core/commit_stage.sv`, `core/store_buffer.sv`):**
   - *Measured post-Wave-4 signature:* On `st_stream @ DramLatency=80`, `mem_nready = 0` and
     `wbuf_full = 0` — the memory hierarchy is now **0% stalled** and `100%` bounded by the core's
     `7.04` cy/store single-LSU/port-0-store-commit ceiling (`held st_sb = 31,062`, `notissued st =
     34,573`). On `mc_loadhit`, `notissued ld = 9,717` and `iq = 33,390` bind on 1-per-cycle LSU issue.
   - *Canonical redesign:* Split `lsu_fu_data` into independent **Load AGU** (`D$ ports[1]`) and **Store
     AGU** (`D$ ports[2]`) pipelines with dual-port DTLB (or M-mode direct PA fast path) and 2-wide
     same-line store coalescing into `store_buffer` + ports `0..1` store retirement in `commit_stage.sv`.
     Expected gain: `st_stream` `0.57 -> 1.3–2.0+ IPC` (`< 3.0` cy/store) and `2×` load+store kernel
     issue bandwidth.

2. **Sub-4-Cycle Grant-Time Speculative ALU Wakeup + `4 × 4` Cross-ALU `A2`/`A3` Forwarding Network
   (`core/ooo/g6lc_iq_arb.sv`, `core/ooo/g6lc_iq_bank.sv`, `core/alu_wrapper.sv`, `core/alu.sv`):**
   - *Measured post-Wave-4 signature:* `mc_depchain` is `100%` bounded by the `5.0`-cycle serial ALU
     wakeup loop (`0.2443` scalar / `0.2386` MC IPC, `iq = 14,884 / 16,842 = 88.4%`), and on `hyp8_mc`
     2-stage `g6lc_rename` (`RenameStages = 3`) caps `cap2` on unrolled single-thread bursts unless
     rename group cut-through is widened.
   - *Canonical redesign:* Add an 8-FO4-budgeted `4 × 4` `result_d / result_q` forwarding crossbar across
     `xalu[0..3]` (`alu.sv` already has `fwd_a_i / fwd_b_i` muxes!) paired with `take_grant` (`T+0`)
     speculative wakeup and transitive consumer replay/cancel in `g6lc_iq_bank` if an `iss_q` holder
     stalls (`5.0 -> 3.0–4.0` cy/link = `+25%–+67%` serial dependency IPC).

3. **Pipelined Multi-Bank `g6lc_l2_top` Tag/Fill Service + `tc_sram`-Backed Server TAGE Tables
   (`corev_apu/l2_cache/g6lc_l2_top.sv`, `core/frontend/g6lc_bp_tage_table.sv`):**
   - *Measured post-Wave-4 signature:* On `mc_l2_write_read`, `mshr_full = 82,985` and `l3_pf_noport =
     63,911` reflect single-transaction `S_IDLE -> S_TAG / S_BYPASS_*` serialization in `g6lc_l2_top`
     once `rtabEntries = 8` and `L2WriteTrackDepth = 32` lift upstream caps. Meanwhile, scaling
     `BPTageTableEntries >= 512` requires replacing flop-based `mem_q` in `g6lc_bp_tage_table.sv` with
     banked `tc_sram` macros (per `AGENTS.md` §0.1/§0.4) to avoid flat-register area/elaboration blow-up
     while supporting geometric histories $L \in [4, 128]$ and pre-`WbCaptureStages` branch-redirect
     fast-pathing.
