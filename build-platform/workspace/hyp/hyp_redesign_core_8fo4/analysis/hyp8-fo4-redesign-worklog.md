# hyp8 FO4 Redesign & Multi-Port SoC Verification Worklog

Scope: strictly `build-platform/workspace/hyp/` (`hyp_redesign_core_8fo4/`, `hyp_redesign_corev_apu_8fo4/`, `hyp_redesign_storamic_8fo4/`). Top-level `core/` and `corev_apu/` are excluded from redesign targets.

Reasoning & measurement lenses:
- `sv-timing` (`sv-timing-core 0.1.0`, `ir-v6`, `measurement=delay-v50`, `correction=correction-v5`), budget `8.0` structural FO4 (`--target-mhz 5000 --fo4-ps 20 --budget-margin 0.2`)
- `sv-timing/ALGORITHMS-EXPERTS.md` (Part VII, Part XII Decision Trees / Tree 5 / Pipelined Arithmetic, A115–A148)
- `architecture/RTL-PIPELINE-PLANS.md`, `architecture/g6lc-network-throughput.md`
- `AGENTS-coding-philosophy.md` (§0, §2.9), `AGENTS-rt-learning-philosophy-AGI.md` (RT-P1..P6), `architecture/multi-threading/AGENTS-SMT2-opensbi-reasoning-pattern-workflow.md` (P1–P7), `architecture/AGENTS-g6lc-opensbi-dev-heuristics.md` (H1–H7)

---

## 1. Whole-Hyp8 `sv-timing` Priority Board (`delay-v50`, Budget = 8.0 FO4)

| Priority | Hyp8 Subsystem | Worst Any (FO4) | Worst R2R (FO4) | Top Live Bottlenecks (`delay-v50`) | Minimal Regression Gate (`verif/tb/`) |
|---|---|---:|---:|---|---|
| **P1** | AI Island / AI Matrix (`hyp_redesign_corev_apu_8fo4`) | **31.7** *(live; `fp_dot` 271.5 sim-only; `cluster_set` **5.5 CLOSED**, `cluster_tile` **13.0**)* | **31.7** | `g6lc_ai_gemm_seq` (31.7 rr), `g6lc_ai_policy_subcode` (30.4 rr), `g6lc_ai_gemm_arplan` (**30.0 rr**, down from 59.0), `g6lc_ai_cluster_tile` (**13.0 rr**, down 2.45x from 31.9), `g6lc_ai_cluster_set` (**5.5 rr CLOSED ≤8!** `0/2` fail, down 13x from 71.5) | `verif/tb/ai_island/` (`run-ai-island-dma.sh`, `tb_arplan_eq`, `tb_ctile_quick`) |
| **P2** | Storamic (`hyp_redesign_storamic_8fo4`) | **35.5** *(down 2.26x from 80.3)* | **35.5** | `g6lc_storamic_regs` (**35.5 rr**, down from 40.9), `g6lc_storamic_axi_memory` (34.8 rr), `g6lc_storamic_checkpoint_ctrl` (**32.3 rr**, down from 80.3), `g6lc_storamic_virtio_blk` (31.6 rr), `g6lc_storamic_checkpoint_media` (**28.3 rr**, down from 54.4) | `verif/tb/storamic/run_ci.py --coverage standard` + `tb_g6lc_storamic_{regs,checkpoint_ctrl,checkpoint_media}` |
| **P3** | Coherence Hub / Snoop / CMO (`hyp_redesign_corev_apu_8fo4`, **MC-critical**) | **42.6** *(down from 75.4)* | **42.6** | `g6lc_coherence_hub` (**42.6 rr**, fail `121/346 -> 79/315`), `g6lc_cmo_engine` (29.5 io / 15.5 rr), `g6lc_inval_bus` (**19.1 ro / 9.5 rr**, down from 33.9/29.9), `g6lc_lr_sc_tracker` (11.6 rr), `g6lc_ooo_snoop_filter` (8.8 rr), `g6lc_snoop_filter` (**6.5 rr CLOSED ≤8!** `0/11` fail, down from 27.2) | `verif/tb/l2/run-{coherence-hub,hub-pick-rr-eq}.sh`, `tb_g6lc_inval_bus.sv` |
| **P4** | Networking 64b (`hyp_redesign_corev_apu_8fo4/corev_apu/net/`) | **34.2** *(down 13.6x from 464.8)* | **31.5** *(down 12.9x from 407.3)* | `g6lc_net_native_regs` (**34.2 io / 27.5 rr**, fail `4/11`), `g6lc_net_txq` (32.6 ro / 31.5 rr), `g6lc_net_port_mem_arb` (32.0), `g6lc_net_mem_arb` (30.5), `g6lc_net_dma_axi` (**30.4 ro / 19.3 rr**, fail `8/49`), `g6lc_net_pcs64_tx` (29.0 / 4.5 rr), `g6lc_net_legacy` (**24.9 / 14.1 rr**, ↓33x), `g6lc_net_virtio_mmio` (**24.7 rr**, ↓2.14x from 52.8), `g6lc_net_xgmii_tx` (**22.4 rr**, ↓10.14x), `g6lc_net_csum16x8` (**5.5 CLOSED ≤8!**) | `verif/tb/net/run-net-ci.sh` (53 benches) + Verilator `tb_g6lc_net_dma_axi` |
| **P5** | L2 / L3 Cache & Prefetch (`hyp_redesign_corev_apu_8fo4`, **MC-critical**) | **38.9** *(down from 55.5)* | **38.9** | `g6lc_l2_top` (**38.9 rr**, fail `266/557 -> 251/539`), `g6lc_l2_pf` (**28.9 rr**), `g6lc_l2_tag` (**27.6 / 25.6 rr**, down from 36.0/41.6), `g6lc_l2_data` (27.0 ir / 4.5 rr), `g6lc_l2_wtrk` (**11.0 / 10.5 rr**, down from 27.9), `g6lc_l2_rdtrk` (**10.5 rr**, down from 18.6), `g6lc_l2_mshr` (**6.5 rr CLOSED ≤8!** / 11.8 any, down from 39.8) | `verif/tb/l2/run-{l2-leaf,l2l3-stack}.sh`, `tb_g6lc_coherence_l2` (8/8 MC PASS) |
| **P6** | OoO Core + WT L1 (`hyp_redesign_core_8fo4/core/`) | **44.5** | **37.0** *(r127-final6)* | `g6lc_decode_s3` (44.5 io), `instr_queue` (43.2 ro), `load_unit` (43.2 ir / 37.0 rr), `g6lc_rename_read` (40.2 io), `wt_dcache_wbuffer` (37.7 ro / 31.4 rr), `g6lc_iq` (37.1 io), `g6lc_ptw` (36.0 rr), `csr_regfile` (35.3 rr), `instr_realign` (34.5 rr), `alu` (32.9 rr), `g6lc_iq_arb` (32.2 rr), `g6lc_iq_bank` (30.1 rr), `g6lc_lsq` (29.6 ir) | `verif/tb/core/run-{iq-store-age,lsq-bypass,stq-*,zicclsm-hyp8,rvfi-n1n2-hyp8}.sh`, `multiplier_sbs`, `instr_realign_sbs` |

---

## 2. Completed Wave A — Networking 64b (`hyp_redesign_corev_apu_8fo4/corev_apu/net/`)

Worst non-legacy 64-bit FO4 reduced **6.55x** (`407.3 -> 62.2 FO4`). All 53 benches in `verif/tb/net/run-net-ci.sh` PASS, Verilator `--lint-only` rc=0 on every touched module, Verilator `tb_g6lc_net_dma_axi` PASS.

| Module | Base FO4 | New FO4 | New R2R | Commit | Mechanism & Carry-Over Contract |
|---|---:|---:|---:|---|---|
| `g6lc_net_csum16x8` | 76.9 | **5.5 (CLOSED)** | 5.5 | `e47006dce` | 4-stage carry-save pipeline (4:2 CSA -> `{cs_sum_q, cs_cry_q}` -> 8b speculative split adds -> 0-adder end-around carry-select fold); 8 B/cyc sustained; `rx_csum16x8` eval_pipe synced |
| `g6lc_net_rx_csum16x8` | 407.3 | **12.8** | 12.8 | `e47006dce` | 31.8x drop: 4 separated `always_ff` domains, 8B aligned `hdr_q`, 8:1 constant mux 2B UDP csum capture, pipelined CSA pseudo-header + 8b carry-select eval |
| `g6lc_net_xgmii_tx` | 227.1 | **60.0** | 60.0 | `5d42e1df7` | 3.8x drop: 2-stage Plan->Emit split with IEEE 802.3 2-column control over 8-bit `eof_win` + registered `xgmii_txd_q/txc_q` (16B pack headroom) |
| `g6lc_net_pcs64_tx` | 40.3 | **29.0** | 4.5 | `e63a4ddb0` | Parallel `genvar` per-lane 7-bit control encoders + flat `unique case(xgmii_txc_i)` preserving 1-cycle registered output |
| `g6lc_net_port_mem_arb` | 82.8 | **32.0** | 30.4 | `e47006dce` | Burst-sticky (`BurstHold=4`) + direction-aware + A134 precomputed `+8` + A136 split-mask priority select + optional `OutPipeEn=1` 1-slot skid (1,962 cyc / 71% contig, 0 throughput loss) |
| `g6lc_net_mem_arb` | 43.8 | **30.5** | 27.5 | `0a28462b4` | 4x16b parallel addr compare + optional `OutPipeEn=1` 1-slot output skid |
| `g6lc_net_virtio_mmio` | 52.8 | **32.9** | 32.9 | `772e23696` | 9-bit `pow2_qnum` LUT, A134 cached `features_ok_q`/`vq_num_ok_q`, eliminated A120 `BlockingCompound` |
| `g6lc_net_dma_axi` | 43.0 | **37.0** | 34.1 | `cfb330644` | Tree-5 intra-64B-line CMO offset (`-116` flops, 0 64b add/cmp in `WInv`), split read-FIFO/write-FIFO/write-FSM `always_ff` |
| `g6lc_net_txq` | 36.5 | **32.6** | 31.5 | `0a28462b4` | `wr_outstanding_q` early-IRQ ordering fix (`fb64d7f94`) + A134 `csum_ins_pos_q`/`csum_ins_pos1_q` + constant 8:1 barrel shift |
| `g6lc_net_rxq` | 27.5 | **27.5** | 27.5 | `fb64d7f94` | `wr_outstanding_q` early-IRQ ordering fix + 1-cycle aligned steady-state RX write streaming |
| `g6lc_net_native_regs` | 68.4 | **62.2** | 27.5 | `e27f63de5` | Un-truncated bounds check (`fb64d7f94`) + `genvar` parallel 32b lo/hi byte counters + 8:1 `PortSpeedMbps` mux |
| `g6lc_net_virtio_switch64` | 23.5 | **17.7** | 0.0 | `408e70208` | Fixed 8-port truncation bug + pure bit-slice decode (0 subtractors) |

### Full-SoC 4-Port Multi-Speed RTL & Remote Evidence
- Built `hyp8-net-4p-multispeed-build` (`-GNetDataWidth=64 -GNetCacheInvalEn=1 -GNetNumPorts=4`, `PortSpeedMbps = 1000/2500/5000/10000`, 279 PGO profiles, 0 errors):
  - `net4p_mmio_smoke.c`: `NET4P_SMOKE_PASS` (all 4 slots/MACs/speeds verified in 5s)
  - `net4p_dma_bench.c`: `NET4P_DMA_PASS` (4 concurrent ports, 8,192B in 12,294 cycles, `bad=0`, all 4 IRQs & native counters exact, `l1_acc=3775 l1_miss=2548 net_inv_req=476 net_inv_done=476`)
- `memprobe.c`: closed bootgrind root cause (`g6lc64_hyp8_netboot` has `L2En=0`, 32 KiB 8-way WT L1D with 16B lines, `DcacheMshrDepth=0` -> 15.0 cyc/word seq load/store, exact 4:1 timebase).
- Cross-run SQLite testdb (`verif/net/ingest_probe_runs.py` over 282 hyp8 runs) root-caused deterministic boot crash (`pci_slot_init` without `pci_driver_init`, fixed in `94dbab527`) and `.bss` initrd overlap on `minlinux` (fixed in `cfaedac87`).

---

## 3. Completed Wave C1/C2 — Storamic & AI Island (Strict `hyp/` Scope)

| Subsystem / Module | Base FO4 | New FO4 | New R2R | Fail Paths | Mechanism & Verification |
|---|---:|---:|---:|---:|---|
| Storamic `g6lc_storamic_checkpoint_ctrl` | 80.3 | **32.3** (**2.49x**) | 32.3 | `117/121 -> 64/115` | Split 550-bit packed `control_t` into `p_fsm_regs` + `p_ctx_regs`, A134 precomputed `publish_generation_q`, parallel 16-bit chunk equality trees for 160b `module_id` & 64b `generation`, flat parallel abort terms; verified **`CHECKPOINT_CTRL_PASS checks=115`** in Verilator `tb_g6lc_storamic_checkpoint_ctrl` |
| AI Island `g6lc_ai_gemm_arplan` | 59.0 | **30.0** (**1.97x**) | 30.0 | `14/30 -> 11/31` | Part XII threshold (`\|rem[31:SatBits]`) + single narrow `(SatBits+1)`-bit `beats_for_rem`; moved `dram_beats_in_stripe` from S1 (`s1_addr_s` comb) into S2a (`s1_addr_q` reg) with narrow bit-complement; removed dead `cur_addr` multiply; verified **`PASS tb_arplan_eq jobs=6 pops=50`** with `--assert` (`NrChannels=1,2` stripe wraps, `g6lc_hyp8_arplan_beats_eq` + `room_eq` + `elems_eq` = 0 errors) |
| L2/L3 `g6lc_l2_mshr` | 39.8 | **11.8** | **6.5 (CLOSED ≤8!)** | `-> 5/45 (0 R2R fail)` | **6.12x R2R drop**: replaced all 4 procedural loops (id_match, lookup CAM, alloc/free scan, entry update) with parallel `genvar` per-entry blocks + 16-bit chunk equality trees + prefix-OR one-hot encoders; eliminated A120 `OneHotEncodeDecode` round-trip by feeding `merge_oh[i]`/`free_oh[i]` directly to row-local `always_ff`; verified **`[L2UNIT] RESULT pass`** against `g6lc_l2_mshr_reference` in Verilator `tb_g6lc_l2_units` |
| L2/L3 `g6lc_l2_tag` | 29.1 | **27.6** | 25.6 | `26/78 -> 26/82` | Parallel 16-bit chunk tag compare (`TAG_CHUNKS`) + shared `valid_row = valid_q[index_i]` across all ways; verified **`L2TAG_MITER_PASS checks=4257`** in Verilator `tb_g6lc_l2_tag_miter` |
| L2/L3 `g6lc_l2_wtrk` + `rdtrk` | 27.9 / 18.6 | **11.0 / 10.5** | **10.5 / 10.5** | `33/75 -> 7/57`, `-> 1/18` | **2.66x / 1.77x R2R drop**: parallel `genvar` age-column oldest select + 16-bit chunk hazard CAM + A120 direct one-hot row-local `always_ff` + vectorized bitmask `older_q` update; verified **`PASS tb_wtrk_sbs cycles=50000`** (`w_push=16794 w_pop=16788 w_mb=16791 r_push=5072 r_pop=5068`, Verilator `--assert`, 0 mismatches) |
| Coherence `g6lc_inval_bus` | 33.9 | **19.1** | **9.5** | `-> 9/38` | **3.15x R2R drop** (`29.9 -> 9.5 R2R`): A136 registered 56b `tail_addr_q[c]` / `tail_valid_q[c]` mirror + `count_eq1_q[c]` companion flop + 4-chunk parallel 56b compare + `translate_off` mirror assertions; verified **`INVBUS_PASS cores=3 depth=2 scenario=3 cycles=636 accepted=271 pops=405 merges=9 stalls=59`** in Verilator `--assert` `tb_g6lc_inval_bus` |
| Coherence `g6lc_snoop_filter` | 27.2 | **≤8.0 (CLOSED!)** | **6.5 (CLOSED!)** | **`0/11`** | **4.18x R2R drop**: row-local `genvar` per-entry `always_ff` (A135) + direct bit-slice indexing + parallel 16-bit chunk tag compare (`TAG_CHUNKS`) + parallel per-core `inv_clear` pre-decode; verified **`PASS tb_sf_sbs cycles=50000 hits=4139 allocs=25121`** (full entry-state + output miter under Verilator `--assert`, 0 diffs) |
| Net 64b `g6lc_net_xgmii_tx` (v4) | 227.1 (44.2 v3) | **22.4** (**10.14x**) | **22.4** | **`111/120 -> 13/25`** | H-RL1 double IEEE 802.3 invariant: col1 only reads `eof_win`/`pack_count_q` when `c0_cons ∈ {0, 4}` (1–3 forces `c0_gap >= 6 -> GAP`), so col1 active (`eof_win[7:4]`, `pack_count_q-4`) & start (`eof_win[3:0]`, `pack_count_q`) compute in 100% parallel with col0 off registered state + shared DIC LUT; verified 5/5 PASS (`xgmii_loopback`, `xgmii_clockcomp`, `pcs64_loopback`, `pcs64_gearbox_loopback`, `pcs64_serial_loopback`, `errors=0`) |
| Storamic `g6lc_storamic_checkpoint_media` | 54.4 | **28.3** (**1.92x**) | **28.3** | `156/228 -> 98/210` | Split ~1500-bit `control_t` into 5 independent `always_ff` domains (`p_fsm`, `p_ctx`, `p_records`, `p_crc_reg`, `p_shift_data`), A134 precomputed `best_next_gen_q`, parallel 16-bit chunk equality trees, A38 standalone predicates; verified **`CHECKPOINT_MEDIA_PASS checks=336 rsp_cycles=4`** in Verilator `--assert` `tb_g6lc_storamic_checkpoint_media` |
| Net 8b/legacy `g6lc_net_legacy` | 464.8 | **24.9** (**18.7x**) | **14.1** (**33.0x**) | `9/19 -> 14/26` | **Instantiated by 8b `g6lc_net_soc_ep -> g6lc_net_legacy32`**: replaced flat byte arrays (`tx_mem[4096]`, `rx_mem[16384]`), 8-byte loops, and 16b subtractors with 8-lane banked 64b word memories (`tx_bank_q[8][512]`, `rx_bank_q[8][2048]`, `tc_sram`-ready), bit-slice decode, and separated `always_ff` domains; verified 3/3 PASS (`tb_g6lc_net_legacy`, `tb_g6lc_net_legacy32`, `tb_g6lc_net_legacy_system_loopback`) + Verilator lint rc=0 |
| AI Island `g6lc_ai_cluster_set` | 71.5 | **≤8.0 (CLOSED!)** | **5.5 (CLOSED!)** | **`0/2`** | **13.0x R2R drop**: fenced non-synthesizable `FP_REAL_MODEL` sim reference under `translate_off` (`AGENTS.md` §0.1 #1), replaced duplicated 32×32 multiplies with one shared signed 8×8 INT8/INT4 `int_dot2`, and split `c_lane`/`wrote_lane` into row-local `genvar` per-cluster `always_ff` (A135); verified Verilator lint `rc=0` |
| Storamic `g6lc_storamic_regs` | 40.9 | **35.5** | **35.5** | `52/86` | 2-substep (`vsub=0` parallel 65-bit sums -> `vsub=1` pure registered compares + `prev_base_end_q` reuse) pipelining of `vstate 3/4` map validator preserving exact 1..9 doc priority; verified **`STORAMIC_REGS_RT_COMPARE iters=200 mism=0`** & **`STORAMIC_REGS_PASS checks=105`** in Verilator `--assert` `tb_g6lc_storamic_regs` |
| L2/L3 `g6lc_l2_pf` | 30.1 | **28.9** | **28.9** | `38/104 -> 39/107` | Parallel 16-bit chunk page compares (`PG_CHUNKS`) + A118 `PushSelect` + algebraic `(cur_off << 1) - last_off` identity for `tr_exp_next_s` with `translate_off` assert; verified **`PASS tb_pf_sbs cycles=50000 emits=253`** (Verilator `--assert`, 0 mismatches) |
| Net 64b `g6lc_net_native_regs` (v2) | 62.2 | **34.2** (**1.82x**) | 27.5 | **`27/37 -> 4/11`** | 3 parallel read sub-muxes (`global`, `comp`, `port`) + subtractor-free completion LUT + elaboration-resolved speed LUT; verified **`PASS tb_g6lc_net_native_regs`** |
| Coherence `g6lc_coherence_hub` (MC) | 47.9 | **42.6** | **42.6** | **`121/346 -> 79/315`** | H-PT1/H-PT2/H-PT3 channel-domain isolation: standalone circular `p_w_fifo`, row-local `genvar` `p_ar_ot_row`, `p_aw_ot_row`, and `p_inv_ot_row`, standalone 1-bit `slot_used_next`, direct one-hot `core_aw_may_inv`, removed redundant `!aw_ot_full`/`!ar_ot_full`, and parallel 16-bit chunk hazard CAMs; verified **8/8 integrated multi-core `COH_L2_PASS` scenarios `0..7`** (incl. 515,895-cycle `scenario=5` sweep, 42,960 DRAM reads) under Verilator `--assert` `tb_g6lc_coherence_l2` with ALL 8 redesigned MC Coherence + L2 modules active together |
| L2/L3 `g6lc_l2_top` (MC) | 41.8 | **38.9** | **38.9** | **`266/557 -> 251/539`** | H-PT1 standalone `p_fill_fifo_cnts` process for `fifo_rd_q`, `fifo_wr_q`, `fifo_cnt_q`, `issued_cnt_q`, and `collect_cnt_q` driven by mutually exclusive 1-bit event strobes (`ev_fifo_push`, `ev_fifo_pop`, `issue_done`, `collect_done`, pinned by `translate_off` assert), removing 3-deep serial read-modify-write counter chains from the 111-LHS monolithic `always_comb`; verified **8/8 integrated multi-core `COH_L2_PASS` scenarios `0..7`** (incl. 515,895-cycle sweep) under Verilator `--assert` |
| Net 64b `g6lc_net_dma_axi` (v2) | 43.0 (37.0 v1) | **30.4** | **19.3** (**1.77x**) | **`22/58 -> 8/49`** | H-RL3 bounded-domain `burst_len_m1`/`wburst_len_m1` computed in 2-bit/3-bit space via `~rd_head0[4:3]` / `~wrq_head0[5:3]` + registered `wburst_m1_q`, eliminating 10b/4b boundary adders, redundant clamps, and 8b/4b `len - 1` subtractors; verified **`PASS tb_g6lc_net_dma_axi`** in Verilator `--assert` |
| AI Island `g6lc_ai_cluster_tile` | 31.9 | **13.0** (**2.45x**) | **13.0** | `6/11` | H-PT1/H-PT2/H-RL3: fenced `FP_REAL_MODEL` under `translate_off`, decoupled `p_tile_fsm` / `p_ab_mem` / `p_c_mem`, parallel `genvar` 16-bit sign-extended INT8/INT4 lane products + balanced binary adder tree, narrow `DIM_W` counters; verified **`PASS tb_ctile_quick`** (`LANES=8` vs `LANES=1` + `cluster_set` signed INT8 exact, Verilator `--assert`) |
| Net 64b `g6lc_net_virtio_mmio` (v2) | 52.8 (32.9 v1) | **24.7** (**2.14x**) | **24.7** | `17/40` | H-PT2/H-RL3: constant-index `genvar` `qsel_oh` & `notify_set` (removes 32b dynamic `wdata_i`/`queue_sel_q` indexing at L284), bit-slice `0x100..0x11f` config decode, parallel `cfg_rdata`/`mmio_rdata`, `wdata_hi_zero` flags; verified **`PASS tb_g6lc_net_virtio_mmio`**, `tb_g6lc_net_virtio_port64`, and `tb_g6lc_net_multiport_throughput` |

### Rejected Trials (A120 Measure-Before-Retain)
- `g6lc_coherence_hub` (`hyp_redesign_corev_apu_8fo4`): factoring `core_aw_may_inval[c]` before `aw_winner` regressed `47.9 -> 52.2 FO4` due to added hop without removing dynamic index; reverted cleanly.

---

## 4. Planned Waves B–D (Strict `build-platform/workspace/hyp/` Scope)

- **Wave A-finish (`hyp_redesign_corev_apu_8fo4/corev_apu/net/`):** Enable `OutPipeEn=1` in `g6lc_net_soc_ep64.sv`, precompute 4-entry DIC LUT in `g6lc_net_xgmii_tx`, 2-cycle registered MMIO control plane (`axi_slave32` -> `native_regs`/`virtio_mmio`).
- **Wave B (P3 Coherence Hub `75.4` & P5 L2/L3 `55.5` in `hyp_redesign_corev_apu_8fo4`):**
  - `g6lc_coherence_hub`: split into H0 (tournament RR arb) -> H1 (stationary hazard CAM + snoop filter) -> H2 (slot alloc + inval/L2 launch) -> H3 (per-slot ACK gather).
  - `g6lc_l2_top`/`tag`/`mshr`: separate demand/PF arb (`L0`), parallel way+forward tag compare (`L1`, Part XII #6), stationary MSHR/wtrk CAMs (`L2`), off-critical-path PF training (`s2_miss_event_q`).
- **Wave C (P1 AI Island `271.5`/`71.5` & P2 Storamic `80.3` in `hyp_redesign_corev_apu_8fo4` / `hyp_redesign_storamic_8fo4`):**
  - `g6lc_ai_fp_dot`/`pe_dot_float_pipe`: staged 3:2 CSA mantissa reduction + chunked carry-select CPA + De Morgan flat ready.
  - `g6lc_ai_gemm_arplan`/`seq`/`cluster_set`: decouple tile coord / incremental stride addr gen / AXI issue via 1-slot elastic skids.
  - `g6lc_storamic_checkpoint_ctrl`/`media`: split policy eval (A134 cached thresholds) / incremental line walker / DMA skid.
- **Wave D (P6 OoO Core `44.5`/`37.0` in `hyp_redesign_core_8fo4/core/`):**
  - `g6lc_decode_s3` split (`s3a`/`s3b`), `g6lc_rename_read`/`resolve` late-select tree, `g6lc_lsq_cam_bank` A134 cached `be[7:0]`, `wt_dcache_wbuffer` versioned stationary slots (Batch E), `load_unit` registered publish record.
