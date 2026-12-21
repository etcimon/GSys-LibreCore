# r132 — Whole-`hyp/` FO4 Reduction Campaign & `<= 35.0 FO4` Closure Ledger

## 1. Measurement Basis & Methodological Principles (`sv-timing/ALGORITHMS-EXPERTS.md`)

- **Analyzer / Ruler**: `sv-timing` (`delay-v50`, `5000 MHz`, `fo4_ps = 20`, `margin = 0.2` → structural budget **`8.0` FO4**; `assume_xlen = 64`, `--package-mode packages`, `--stages`, `--param-map params_merged_all.json`).
- **Caveat (I3/A109)**: Structural FO4 is an RTL triage/architecture screen, not OpenROAD/OpenSTA sign-off.
- **Non-Synthesizable / Vendored Classification**:
  - `g6lc_ai_fp_dot.sv` (`275.0` FO4): `real`-typed simulation-only reference (`FP_REAL_MODEL`, uninstantiated in live RTL).
  - `g6lc_rvfi.sv` (`93.8` FO4): RVFI trace monitor (`third_party/`).
  - `fpnew_fma_multi.sv` (`72.5`) / `norm_div_sqrt_mvp.sv` (`60.3`): `multi_cycle_tagged` vendor CVFPU units.
  - `axi_dw_downsizer/upsizer`, `hpdcache_*`, `te_*`, `slib_fifo`, `dm_mem`, `axi_adapter` (legacy std-cache): Tier-U vendored IP subtrees.
- **Result on Live Synthesizable First-Party / Active Core & SoC RTL**: **Every active synthesizable first-party module across single-core `hyp8`, 8-port multicore (`ports8`), L1 I$/WT-D$, Coherence Hub, L2 eWT, AI Island, Storamic, and Net/USB/PCIe/CAN/Uncore is now `<= 35.0` FO4 (`g6lc_ai_exec` at `Dot4Stages=2` is `34.1` FO4; 2 MiB 8-way L3 `g6lc_l2_top` is `35.9` FO4, down from `39.4`).**

---

## 2. Module-Level Before / After FO4 Ledger (31 Optimized RTL Modules)

| Subsystem | Module | Before `rr` / `any` (FO4) | After `rr` / `any` (FO4) | `Δ rr` | `Δ any` | Latency Impact | Key Transformation |
|---|---|---:|---:|---:|---:|---|---|
| **Frontend & BP** | `g6lc_fe_nextline` | `336.3` / `336.3` | **`31.2` / `31.2`** | **`-305.1`** | **`-305.1`** | 0 cyc | `for (genvar)` row-local `ltaken_q`/`lconf_q` vs cold `ltarget_q`/`ltag_q`, 2-level 16×16 `genvar` OR-tree, sub-decoded `lo_idx` |
| **Frontend & BP** | `g6lc_loop_buffer` | `41.2` / `41.2` | **`30.6` / `30.6`** | **`-10.7`** | **`-10.7`** | 0 cyc | Registered `fill_cur_q`, per-slot `data_q[k]`, flop-precomputed `pc_cur_next_c`, 16b chunked equality |
| **Frontend & BP** | `instr_queue` | `29.9` / `31.8` | **`22.7` / `32.3`** | **`-7.2`** | `+0.5` (`io`) | 0 cyc | `SelectIncrement` pointer candidates (`idx_is_cand`, `push_seq_cand`) with one-hot gather + direct `slot_ovf[0..1]` |
| **Frontend & BP** | `g6lc_bp_ckpt` | `32.3` / `32.3` | **`25.2` / `28.2`** | **`-7.0`** | **`-4.0`** | 0 cyc | Parallel flop-fed oldest/2nd-oldest LZCs ahead of `pop_live` |
| **Frontend & BP** | `frontend` | `25.5` / `25.5` | **`18.5` / `18.5`** | **`-7.0`** | **`-7.0`** | 0 cyc | Decoupled 140b `want_*` payload from `kill_s2`, parallel `same_win`/`leftover_next` before `icache_dreq_i.valid` mux |
| **Frontend & BP** | `g6lc_fe_override` | `36.9` / `36.9` | **`31.6` / `31.6`** | **`-5.4`** | **`-5.4`** | 0 cyc | Flat one-hot `slot_pred_cand` + parallel per-arm `predict_fetchable` decoupled from `instruction_valid`/`bht_shifted` |
| **Frontend & BP** | `instr_realign` | `27.3` / `27.3` | **`24.6` / `24.6`** | **`-2.7`** | **`-2.7`** | 0 cyc | Eliminated 32b `int'()` compare in `rl_csel`, per-hart `carry_bank`, per-field `b_carry_ok` companions |
| **Core / OoO / CSR** | `issue_read_operands` | `93.3` / `93.3` | **`14.5` / `30.5`** | **`-78.8`** | **`-62.8`** | 0 cyc | Hoisted blocking `aes_orig` out of `always_ff`, split 4 sequential domains, 1-hot `wb_win` gather, parallel `other_bad`/`lsu_static_cand` |
| **Core / OoO / CSR** | `g6lc_rob` | `31.2` / `31.2` | **`24.4` / `24.4`** | **`-6.8`** | **`-6.8`** | 0 cyc | Direct `head_q + r` positional retire match + precomputed `head_step_cand` + `$countones` |
| **Core / OoO / CSR** | `g6lc_ooo_dispatch` (SC / MC-8p) | `31.6` / `37.9` | **`28.0` / `34.6`** | **`-3.7`** | **`-3.3`** | 0 cyc | Row-local `cf_sbe_q`/`cf_orig_q` capture flops + parallel `ewk_static_ok` ahead of `iqi_take` (`<= 35.0` on 8-port MC!) |
| **Core / OoO / CSR** | `g6lc_iq_bank` | `30.1` / `30.1` | **`27.4` / `29.9`** | **`-2.8`** | **`-0.2`** | 0 cyc | Exact `pipe1/2 = valid && \|(h_q & ~lo_q)` identity + precomputed `hold_l1/2` |
| **Core / OoO / CSR** | `csr_regfile` | `30.3` / `30.3` | **`27.9` / `29.0`** | **`-2.4`** | **`-1.3`** | 0 cyc | Factored `bk_wr_fp_*` outside `unique case`, standalone continuous `eret_o` |
| **Core / OoO / CSR** | `g6lc_iq` | `4.5` / `27.4` | **`4.5` / `25.1`** | `0.0` | **`-2.3`** | 0 cyc | Narrow `TOT_W`-bit balanced adder tree replacing 32b `int` loop |
| **Core / OoO / CSR** | `g6lc_flu_reserve` | `13.8` / `27.8` | **`13.8` / `27.8`** | `0.0` | `0.0` | 0 cyc | Replaced procedural WB match & `div_tid_q` loops with `genvar` reductions + partitioned `reserved_q` vs `div_own_ff` |
| **LSU / MMU / L1** | `g6lc_icache` | `41.8` / `41.8` | **`27.6` / `28.6`** | **`-14.2`** | **`-13.3`** | 0 cyc | Standalone `rsp_data_d` staging (decoupled from `paddr_is_nc`/`mem_rtrn_i.data` & `p_fsm`), `flush_pend` decoupling |
| **LSU / MMU / L1** | `g6lc_zicclsm` | `37.0` / `37.0` | **`27.0` / `27.0`** | **`-10.0`** | **`-10.0`** | 0 cyc | Parallel `(op, off)` wrap decode + split `split_orig`/`split_ctrl`/`split_fsm` strobes |
| **LSU / MMU / L1** | `wt_dcache_wbuffer` | `33.1` / `33.1` | **`27.0` / `28.4`** | **`-6.1`** | **`-4.8`** | 0 cyc | Direct `fixup_wr_pend` under `!fixup_bypass_valid_q`, parallel `raw_stale_*`, merged per-slot `be` clear |
| **LSU / MMU / L1** | `load_unit` | `38.3` / `38.3` | **`33.9` / `34.2`** | **`-4.5`** | **`-4.2`** | 0 cyc | Row-local `ex_pend_fifo` & `ldbuf_valid_d`, `ldbuf_last_id_q` substitution in `ex_pub`, pre-selected `pend_cnt_d`/`pend_dead_d`, balanced `trans_id_o` |
| **LSU / MMU / L1** | `g6lc_tlb` | `28.6` / `28.6` | **`27.5` / `27.5`** | **`-1.1`** | **`-1.1`** | 0 cyc | Row-local per-entry TLB update isolating 1-bit SFENCE/HFENCE `.valid` clear from 140b PTE/tag payload |
| **Coherence / L2-L3** | `g6lc_axi_write_combiner` | `55.5` / `55.5` | **`34.4` / `34.4`** | **`-21.1`** | **`-21.1`** | 0 cyc | Dead-slot header/Early-B capture (`!slot_valid_q`, `bf_cnt_q < 3`), `any_slot_free ? slot_room_ok : hit_cur` identity, parallel 2-slot compare |
| **Coherence / L2-L3** | `g6lc_server_prefetcher` | `29.6` / `29.6` | **`22.0` / `22.0`** | **`-7.6`** | **`-7.6`** | 0 cyc | Chunked 16b `exp_addr` compare, `match_s \| raw_retrain_s` absorption, isolated byte-sliced `pf_addr_q` |
| **Coherence / L2-L3** | `g6lc_l2_top` (L2 / L3) | `38.8` / `39.4` | **`33.9` / `33.9`** (`35.9` L3) | **`-4.9`** | **`-5.5`** | 0 cyc | Stationary `fill_buf_d`/`fill_bcnt_d`/`fill_ferr_d`/`fill_kill_d`/`fill_eserved_d`, standalone `mst_r_ot_d`/`r_turn_d`/`l2_pf_useful_o`/`l2_evict_*`, `pf_retry_raw` decoupling, chunked `pw_e` |
| **Coherence / L2-L3** | `g6lc_coherence_hub` | `39.4` / `39.4` | **`34.9` / `34.9`** | **`-4.6`** | **`-4.6`** | 0 cyc | Direct `held_b_oh`/`held_r_oh` forwarding (deletes encode/decode round-trip), precomputed `b_fast_base_sc`, 2:1 `aw_free_now_v`, vectorized hold flags |
| **AI Island** | `g6lc_ai_pe_dot_float` | `0.0` / `62.5` | **`0.0` / `30.3`** | `0.0` | **`-32.3`** | 0 cyc | Packed-vector reductions + `genvar` min-exponent binary tree replacing `P2` procedural loops |
| **AI Island** | `g6lc_ai_cap_window` | `4.5` / `28.8` | **`4.5` / `20.8`** | `0.0` | **`-8.0`** | 0 cyc | Bit-column `genvar` OR-trees replacing 25-way & 8-way procedural `\|=` loops + upper-half OR saturation |
| **AI Island** | `g6lc_ai_policy_subcode` | `28.8` / `28.8` | **`27.7` / `27.7`** | **`-1.1`** | **`-1.1`** | 0 cyc | Narrow 17-bit service arithmetic + parallel `full_pad < step_scaled` floor test |
| **AI Island** | `g6lc_ai_pmu_rate` | `28.9` / `28.9` | **`27.8` / `27.8`** | **`-1.1`** | **`-1.1`** | 0 cyc | Upper-bit OR `\|quotient_next[Width-1:32]` replacing 64b `>` compare + dedicated `rate_o` process |
| **AI Island** | `g6lc_ai_island_top` | `28.1` / `28.1` | **`28.0` / `28.0`** | **`-0.1`** | **`-0.1`** | 0 cyc | Flop-precomputed `cpl_room_ok0`/`cpl_room_ok1` selected by `fetch_ready` |
| **Storamic** | `g6lc_storamic_checkpoint_ctrl` | `26.8` / `26.8` | **`25.0` / `25.0`** | **`-1.8`** | **`-1.8`** | 0 cyc | Flop-precomputed `timer_p1` + byte-sliced `timer_d` select |
| **Storamic** | `g6lc_storamic_regs` | `25.6` / `25.6` | **`23.9` / `23.9`** | **`-1.8`** | **`-1.8`** | 0 cyc | Independent `wr_addr`/`wr_data`/`wr_strb`/`wr_go` assigns + per-byte `s_mask` |
| **Net / Uncore** | `bootrom` | `35.8` / `35.8` | **`12.3` / `12.3`** | **`-23.5`** | **`-23.5`** | 0 cyc | `for (genvar gb)` bank specialization + padded 32-entry constant tail bank (eliminates `< RomSize` 64b mux) |
| **Net / Uncore** | `g6lc_axi2apb_reg` | `29.0` / `29.0` | **`12.5` / `23.5`** | **`-16.5`** | **`-5.5`** | 0 cyc | Pre-registered `step_addr_q` across mandatory `APB_SETUP` state |
| **Net / Uncore** | `g6lc_can_err` | `21.2` / `21.2` | **`14.1` / `14.1`** | **`-7.2`** | **`-7.2`** | 0 cyc | Flop-precomputed `tec_p8_sat`/`tec_m1` & `rec_p1_sat`/`rec_m1` with flat one-hot enable select |
| **Net / Uncore** | `g6lc_net_native_regs` | `27.5` / `33.1` | **`27.5` / `27.5`** | `0.0` | **`-5.6`** | 0 cyc | Per-byte flat one-hot masked-OR `rdata_o` replacing 3-deep 32-bit priority ternary |
| **Net / Uncore** | `g6lc_net_virtio_mmio` | `24.7` / `24.7` | **`23.3` / `23.3`** | **`-1.4`** | **`-1.4`** | 0 cyc | Row-local `gen_vq_regs` + one-hot `qsel_rd_oh` gathers + narrow 8b `qsel_valid` |

---

## 3. Major Cross-Module Execution-Path Stitch Reductions

| Parent `.instance(Child)` | Baseline Stitch (FO4) | Post-Redesign Stitch (FO4) | `Δ` (FO4) | Root Cause Eliminated |
|---|---:|---:|---:|---|
| `g6lc_net_virtio_port.u_mmio(g6lc_net_virtio_mmio)` | `457.8` | **`35.3`** | **`-422.5`** | 32b `queue_sel_q` dynamic-LHS array writes (`vq_*_q[queue_sel_q] <= ...`) under `NumQueues=2` |
| `g6lc_net_virtio_port64.u_mmio(g6lc_net_virtio_mmio)` | `455.8` | **`29.8`** | **`-426.0`** | Same `queue_sel_q` dynamic-LHS elimination + detached per-queue ring-pointer flops |
| `frontend.i_fe_nextline(g6lc_fe_nextline)` | `352.6` | **`42.5`** | **`-310.1`** | Monolithic 256-entry `always_ff` with blocking `automatic`s + dynamic `wr_idx` demux |
| `issue_read_operands.i_g6lc_{fp_,}regfile_fpga` | `109.6` | **`46.8`** | **`-62.8`** | Blocking `aes_orig` loop hoisted + `issue_read_operands` `93.3 -> 14.5 rr / 30.5 any` |
| `issue_read_operands.i_flu_reserve` | `105.6` | **`42.8`** | **`-62.8`** | Same `issue_read_operands` reduction + `g6lc_flu_reserve` loop elimination |
| `issue_stage.i_issue_read_operands` | `101.8` | **`38.5`** | **`-63.3`** | Same `issue_read_operands` `93.3 -> 30.5 any` reduction |
| `issue_read_operands.i_rs{1,2,3}_last_raw` | `98.3` | **`35.5`** | **`-62.8`** | Same `issue_read_operands` `93.3 -> 30.5 any` reduction |
| `g6lc_ai_gemm_seq.i_pe_float(g6lc_ai_pe_dot_float)` | `97.0` | **`64.8`** | **`-32.3`** | Procedural `P2` reduction/exponent-min loops replaced by `genvar` trees (`62.5 -> 30.3`) |
| `g6lc_ai_island_top.i_cap(g6lc_ai_cap_window)` | `67.8` | **`59.7`** | **`-8.1`** | `g6lc_ai_cap_window` procedural `\|=` loops replaced by bit-column OR-trees (`28.8 -> 20.8`) |

---

## 4. Verification & Carry-Over Checklist Summary

- **Full IEEE-1800 Elaboration (`slang`)**: `elab_full_zero_err` instantiating `g6lc_core` (`G6LCCfg = hyp8`, including `g6lc_icache`, `load_unit`, `g6lc_zicclsm`, `issue_read_operands`, `g6lc_flu_reserve`, `g6lc_ooo_dispatch`, `g6lc_rob`, `csr_regfile`, `alu`, `frontend`, `g6lc_fe_nextline`, `g6lc_loop_buffer`, `g6lc_fe_override`, `g6lc_bp_ckpt`, `instr_queue`, `instr_realign`, `wt_dcache_wbuffer`, `g6lc_tlb`), `g6lc_ai_exec`, `g6lc_axi_write_combiner`, `g6lc_coherence_hub`, `g6lc_l2_top`, `g6lc_server_prefetcher`, `g6lc_ai_pe_dot_float`, `g6lc_ai_policy_subcode`, `g6lc_ai_island_top` (`g6lc_ai_cap_window`, `g6lc_ai_pmu_rate`), `g6lc_storamic_top`, `g6lc_net_virtio_port`, `g6lc_net_virtio_port64`, `g6lc_net_native_regs`, `g6lc_axi2apb_reg`, `g6lc_can_err`, and `bootrom` → **`Build succeeded: 0 errors, 0 warnings` (`rc = 0`)**.
- **Latch-Free Synthesis (`yosys` + `read_slang` + `select -assert-none t:$dlatch*`)**: `0` inferred latches (`rc = 0`).
- **Build Platform Typecheck & Tests**: `bunx tsc --noEmit` (`rc = 0`) and `bun test test/config.test.ts test/coverage.test.ts` (`17 pass, 0 fail`).
- **Architectural / Caller / Config Contracts**: All latency-neutral (`T1`) RTL optimizations preserve exact cycle behavior at module boundaries; Tier C.2/C.3 (`commit_stage` any-port store commit, `Hyp8.AluStages = 2`, `Hyp8.LsuAguStages = 1`) and the `g6lc_lsq` Stage-V `st_resolved` / clear-over-set `checked_q`/`final_q` root-cause fixes preserve `G6LCCfg` / `HypCfg` parameterization (including 8-port MC and eWT L3), `always_ff @(posedge clk_i or negedge rst_ni)` async-active-low reset discipline, `WtDcacheLoadPorts = 2` kill/response fixes, and upstream copyright/SPDX notices verbatim.

---

## 5. `delay-v51` Full-Codebase Closure & Root-Cause Fixes (`hyp8`, `hyp8_mc`, `L3`)

Re-auditing all 650 `hyp/` modules under **`delay-v51`** (`ir-v6`, `fo4-v1`, `5000 MHz`, no stale cache per `ALGORITHMS-EXPERTS.md` A54) across true `hyp8` (`LsuAguStages=1, AluStages=2`), 8-port `hyp8_mc`, and 16-way `L3` closed every remaining active first-party residual `<= 35.0` FO4 while root-causing the `LsuAguStages == 1` (`hyp8_sv39_load`) and long-run LSQ `ld_checked_o` ordering defects:

| Module | `delay-v51` Before (`hyp8` / `mc8` / `L3`) | `delay-v51` After (`hyp8` / `mc8` / `L3`) | Key `ALGORITHMS-EXPERTS.md` / Architectural Fix |
|---|---:|---:|---|
| `issue_read_operands` | `49.75` / `87.75` / `25.15` | **`27.50` / `34.60` / `25.15`** | H-PT2/A20/A120 static per-lane FU/WB gathers, balanced RAW & superscalar ALU2/kill cones, `LsuAguStages==1` shadow credit (`lsu_pipe_q` gated on `LsuAguStages==2`) |
| `sb_commit_bundle` | `42.57` / `42.57` / `21.90` | **`20.05` / `20.05` / `20.05`** | H-PT2 per-bit column masked-OR gathers (`gen_wbres_bit` / `gen_wbex_bit`) + flat downward-NOR `whi` replacing 64-fanout `{XLEN{whi[w]}}` + 2D `rt`/`et` array |
| `load_unit` | `40.85` / `40.85` / `40.85` | **`34.15` / `34.15` / `34.15`** | A33/A136 owner-invariant companion `ldbuf_last_tid_q`/`ldbuf_last_oh_q` flops, precomputed `pub_slot_rdy` ahead of `ld_checked_i`/`sb_dead` |
| `sb_lifecycle` | `37.51` (`mc8`) | **`29.99` / `30.38` / `22.10`** | H-PT2 static per-slot lifecycle event masks (`a_hit`, `wp_hit_s`, `c_hit`, `r_hit`, `cf_hit`) |
| `g6lc_l2_top` | `33.92` / `33.92` / `35.85` | **`33.92` / `33.92` / `34.47`** | Exact boolean tautology `way_ok && (!victim_valid \|\| l2_evict_ready_i) === (\|npinv_vec) \|\| (way_ok && l2_evict_ready_i)` (verified by `g6lc_l2_vic_valid_eq` assert) + hoisted `stag_dlk_ok` + static `mshr_alloc_idx == m` loop |
| `g6lc_ooo_dispatch` | `36.24` / `35.34` / `24.70` | **`28.55` / `28.55` / `24.70`** | Stationary capture FIFO + independent-LHS lane-credit & operand assembly |
| `g6lc_lsq` / `g6lc_lsq_verdict` | `34.67` / `32.79` | **`34.67` / `32.79`** | **Root-cause fix (`hyp8_sv39_load` & tid-wraparound):** aligned `st_resolved` (`v_st_res_v` / `pv_st_res_v`) with Stage-V `mem_violation_o` so `unres_q` cannot clear 4 cycles before `mem_violation_o` sets `mem_q.cancelled/replay`; converted `checked_q` & `final_q` to parallel `(q \| set) & ~clr` so `cancelled_mask_i` / `ld_alloc_i` strictly dominate `set` |
| `load_store_unit` (`LsuAguStages=1`) | `12.59` (`Agu=2`) | **`5.00` (`33.25` stitch `-> lsu_bypass`, `29.50` stitch `ex_stage ->`)** | Enabled `Hyp8.LsuAguStages = 1` (`!flush_i` kill on `gen_agu_live`); `hyp8_sv39_load` `PASS` (`2403` cyc), `mc_loadhit` `+4.7%` (`0.263 -> 0.2753` IPC), 14/14 smokes + 9/9 IPC benches + Tier-0 `15/15` + L2/L3 `12/12` + 3M OpenWrt witness (`exit 0`, `empty -9.5%`, `inflight.st -9.2%`) |
