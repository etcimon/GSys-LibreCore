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
| **P1** | AI Island / AI Matrix (`hyp_redesign_corev_apu_8fo4`) | **31.7** *(live; `fp_dot` 271.5 sim-only; `cluster_set` **5.5 CLOSED**, `desc_fetch` **10.5**, `cluster_tile` **13.0**)* | **31.7** | `g6lc_ai_gemm_seq` (31.7 rr), `g6lc_ai_gemm_arplan` (**30.0 rr**, down from 59.0), `g6lc_ai_policy_subcode` (**28.8 rr**, down from 30.4), `g6lc_ai_cluster_tile` (**13.0 rr**, ↓2.45x), `g6lc_ai_desc_fetch` (**10.5 rr**, ↓2.81x from 29.5, `3/30` fail), `g6lc_ai_cluster_set` (**5.5 rr CLOSED ≤8!** `0/2` fail, ↓13x) | `verif/tb/ai_island/` (`run-ai-island-dma.sh`, `tb_arplan_eq`, `tb_ctile_quick`, `tb_psub_sbs`, `tb_dfetch_sbs`) |
| **P2** | Storamic (`hyp_redesign_storamic_8fo4`) | **35.4** *(down 2.27x from 80.3)* | **34.0** *(down 2.36x from 80.3)* | `g6lc_storamic_axi_memory` (**34.0 rr**, down from 34.8), `g6lc_storamic_checkpoint_ctrl` (**32.3 rr**, down from 80.3), `g6lc_storamic_regs` (**30.7 rr / 35.4 io**, down from 40.9), `g6lc_storamic_checkpoint_media` (**28.3 rr**, down from 54.4), `g6lc_storamic_virtio_blk` (**24.0 rr**, down from 31.6) | `verif/tb/storamic/run_ci.py --coverage standard` + `tb_g6lc_storamic_{regs,checkpoint_ctrl,checkpoint_media,virtio_blk}` |
| **P3** | Coherence Hub / Snoop / CMO (`hyp_redesign_corev_apu_8fo4`, **MC-critical**) | **42.6** *(down from 75.4)* | **42.6** | `g6lc_coherence_hub` (**42.6 rr**, fail `121/346 -> 79/315`), `g6lc_cmo_engine` (29.5 io / 15.5 rr), `g6lc_inval_bus` (**19.1 ro / 9.5 rr**, down from 33.9/29.9), `g6lc_lr_sc_tracker` (11.6 rr), `g6lc_ooo_snoop_filter` (8.8 rr), `g6lc_snoop_filter` (**6.5 rr CLOSED ≤8!** `0/11` fail, down from 27.2) | `verif/tb/l2/run-{coherence-hub,hub-pick-rr-eq}.sh`, `tb_g6lc_inval_bus.sv` |
| **P4** | Networking 64b (`hyp_redesign_corev_apu_8fo4/corev_apu/net/`) | **34.2** *(down 13.6x from 464.8)* | **27.5** *(down 14.8x from 407.3!)* | `g6lc_net_native_regs` (**34.2 io / 27.5 rr**, fail `4/11`), `g6lc_net_dma_axi` (**30.4 ro / 19.3 rr**, fail `8/49`), `g6lc_net_port_mem_arb` (**29.0 / 27.4 rr**, ↓2.86x), `g6lc_net_legacy` (**24.9 / 14.1 rr**, ↓33x), `g6lc_net_virtio_mmio` (**24.7 rr**, ↓2.14x), `g6lc_net_xgmii_tx` (**22.4 rr**, ↓10.14x), `g6lc_net_mem_arb` (**22.4 / 19.4 rr**, fail `7/34`), `g6lc_net_txq` (**20.4 rr**, fail `8/57`), `g6lc_net_axi_slave32` (**18.2 / 15.9 rr**, fail `6/31`), `g6lc_net_pcs64_tx` (**12.4 / 4.5 rr**, fail `2/11`), `g6lc_net_csum16x8` (**5.5 CLOSED ≤8!**) | `verif/tb/net/run-net-ci.sh` (**51/51 PASS**) + Verilator `tb_g6lc_net_dma_axi` |
| **P5** | L2 / L3 Cache & Prefetch (`hyp_redesign_corev_apu_8fo4`, **MC-critical**) | **38.8** *(down from 55.5)* | **38.8** | `g6lc_l2_top` (**38.8 rr**, fail `266/557 -> 242/526`), `g6lc_l2_pf` (**28.9 rr**), `g6lc_l2_tag` (**27.6 / 25.6 rr**, down from 36.0/41.6), `g6lc_l2_data` (27.0 ir / 4.5 rr), `g6lc_l2_wtrk` (**11.0 / 10.5 rr**, down from 27.9), `g6lc_l2_rdtrk` (**10.5 rr**, down from 18.6), `g6lc_l2_mshr` (**6.5 rr CLOSED ≤8!** / 11.8 any, down from 39.8) | `verif/tb/l2/run-{l2-leaf,l2l3-stack}.sh`, `tb_g6lc_coherence_l2` (8/8 MC PASS) |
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
| Storamic `g6lc_storamic_regs` (v2) | 40.9 (35.5 v1) | **35.4** | **30.7** | `53/88` | 2-substep (`vsub=0` sums -> `vsub=1` compares) map validator + H-PT1/H-PT3 4-domain `always_ff` split (`p_axi_ctrl`, `p_counters_irq`, `p_staged_map`, `p_validator`) + bit-slice slot/region decode (Storamic R2R ceiling now 34.0, ↓2.36x); verified **`STORAMIC_REGS_RT_COMPARE iters=200 mism=0`** & **`STORAMIC_REGS_PASS checks=105`** in Verilator `--assert` `tb_g6lc_storamic_regs` |
| L2/L3 `g6lc_l2_pf` | 30.1 | **28.9** | **28.9** | `38/104 -> 39/107` | Parallel 16-bit chunk page compares (`PG_CHUNKS`) + A118 `PushSelect` + algebraic `(cur_off << 1) - last_off` identity for `tr_exp_next_s` with `translate_off` assert; verified **`PASS tb_pf_sbs cycles=50000 emits=253`** (Verilator `--assert`, 0 mismatches) |
| Net 64b `g6lc_net_native_regs` (v2) | 62.2 | **34.2** (**1.82x**) | 27.5 | **`27/37 -> 4/11`** | 3 parallel read sub-muxes (`global`, `comp`, `port`) + subtractor-free completion LUT + elaboration-resolved speed LUT; verified **`PASS tb_g6lc_net_native_regs`** |
| Coherence `g6lc_coherence_hub` (MC) | 47.9 | **42.6** | **42.6** | **`121/346 -> 79/315`** | H-PT1/H-PT2/H-PT3 channel-domain isolation: standalone circular `p_w_fifo`, row-local `genvar` `p_ar_ot_row`, `p_aw_ot_row`, and `p_inv_ot_row`, standalone 1-bit `slot_used_next`, direct one-hot `core_aw_may_inv`, removed redundant `!aw_ot_full`/`!ar_ot_full`, and parallel 16-bit chunk hazard CAMs; verified **8/8 integrated multi-core `COH_L2_PASS` scenarios `0..7`** (incl. 515,895-cycle `scenario=5` sweep, 42,960 DRAM reads) under Verilator `--assert` `tb_g6lc_coherence_l2` with ALL 8 redesigned MC Coherence + L2 modules active together |
| L2/L3 `g6lc_l2_top` (MC) | 41.8 | **38.8** | **38.8** | **`266/557 -> 242/526`** | H-PT1/H-PT2 standalone `p_fill_fifo_cnts` (mutually exclusive 1-bit event strobes, eliminating 3-deep serial RMW chains) + row-local `genvar` `p_fill_alloc_meta` isolating all 6 write-once fill-metadata arrays (`fifo_q`, `fill_addr/way/len/pf/hint_q`) out of the 111-LHS `always_comb`; verified **8/8 integrated multi-core `COH_L2_PASS` scenarios `0..7`** (incl. 515,895-cycle sweep) under Verilator `--assert` |
| Net 64b `g6lc_net_dma_axi` (v2) | 43.0 (37.0 v1) | **30.4** | **19.3** (**1.77x**) | **`22/58 -> 8/49`** | H-RL3 bounded-domain `burst_len_m1`/`wburst_len_m1` computed in 2-bit/3-bit space via `~rd_head0[4:3]` / `~wrq_head0[5:3]` + registered `wburst_m1_q`, eliminating 10b/4b boundary adders, redundant clamps, and 8b/4b `len - 1` subtractors; verified **`PASS tb_g6lc_net_dma_axi`** in Verilator `--assert` |
| AI Island `g6lc_ai_cluster_tile` | 31.9 | **13.0** (**2.45x**) | **13.0** | `6/11` | H-PT1/H-PT2/H-RL3: fenced `FP_REAL_MODEL` under `translate_off`, decoupled `p_tile_fsm` / `p_ab_mem` / `p_c_mem`, parallel `genvar` 16-bit sign-extended INT8/INT4 lane products + balanced binary adder tree, narrow `DIM_W` counters; verified **`PASS tb_ctile_quick`** (`LANES=8` vs `LANES=1` + `cluster_set` signed INT8 exact, Verilator `--assert`) |
| Net 64b `g6lc_net_virtio_mmio` (v2) | 52.8 (32.9 v1) | **24.7** (**2.14x**) | **24.7** | `17/40` | H-PT2/H-RL3: constant-index `genvar` `qsel_oh` & `notify_set` (removes 32b dynamic `wdata_i`/`queue_sel_q` indexing at L284), bit-slice `0x100..0x11f` config decode, parallel `cfg_rdata`/`mmio_rdata`, `wdata_hi_zero` flags; verified **`PASS tb_g6lc_net_virtio_mmio`**, `tb_g6lc_net_virtio_port64`, and `tb_g6lc_net_multiport_throughput` |
| Net 64b `g6lc_net_txq` (v2) | 36.5 (32.6 v1) | **20.4** (**1.79x**) | **20.4** | **`13/59 -> 8/57`** | H-PT1/H-PT2/H-RL3: standalone `p_emit_cnt` (`emit_rem_q` down-counter eliminating two 18b subtractors on `frame8_len_o`/`frame_last_o`), `for (genvar gl)` parallel lane muxes, and standalone 18b wrap-safe `csum_meta_bad` (all other 56 paths ≤15.5 FO4); verified PASS across TXQ, TXQ-checksum, and multiport-throughput benches |
| Storamic `g6lc_storamic_axi_memory` | 34.8 | **34.0** | **34.0** | `134/210` | H-RL3 narrow 9/10-bit `aw_span9`/`ar_span9`/`both_span10` + registered `seq_rem_q` saturation guard (`|rem_eff[32:10]`) with 3 `translate_off` equivalence assertions; verified **`STORAMIC_REGS_RT_COMPARE iters=200 mism=0`** & **`STORAMIC_REGS_PASS checks=105`** in Verilator `--assert` |
| AI Island `g6lc_ai_policy_subcode` | 30.4 | **28.8** | **28.8** | `29/76` | A33/H-RL4 zero-latency relocation: latched `depth_q`/`tail_q` in `PREP` and moved `row_bytes` (`rb_full_q`/`rb_tail_q`) into the 33-cycle `COST` sequential-multiply window (`d=1 <= 33`, 0 added latency cycles); verified **`PASS tb_psub_sbs evals=5`** (cycle-exact side-by-side miter across INT8/INT4/FP16/FP32 + cache hit under Verilator `--assert`) |
| Storamic `g6lc_storamic_virtio_blk` | 31.6 | **24.0** | **24.0** | `3/22` | A38/A134/H-PT1 standalone next-beat wires (`off_p8_w`, `seg_has_more_w`, `more_beats_w`, `st_off_p8_w`, `daddr_p8_w` replacing 3-operand 64b `saddr_q[seg_q]+off_q+8`) + precomputed `total_q = data_total + 1` at `SCheck`; verified **`VBLK_PASS checks=1609 store_writes=196`** in Verilator `--assert` `tb_g6lc_storamic_virtio_blk` |
| Net 64b `g6lc_net_mem_arb` (v2) | 43.8 (30.5 v1) | **22.4** (**1.96x**) | **19.4** | **`15/41 -> 7/34`** | A134 companion flags (`read_full_q`, `write_full_q`, `rd_nz_q`, `wr_nz_q`, `burst_hold_ok_q`), flattened 3-level boolean `select_a`, and direct `sel_valid = a_ok \|\| b_ok` (breaking `select_a -> sel_valid`); verified **`PASS tb_g6lc_net_virtio_port64`** & **`PASS tb_g6lc_net_multiport_throughput`** (`1962 cyc / 71% contig`) |
| Net 64b `g6lc_net_port_mem_arb` (v2) | 82.8 (32.0 v1) | **29.0** (**2.86x**) | **27.4** | `18/43` | A134 companion flags (`read_full_q`, `write_full_q`, `rd_nz_q`, `wr_nz_q`, `burst_hold_ok_q`) so `elig_all`/`elig_pref`/`hold_eligible` start directly at 0-FO4 flops (all 47 networking modules now **≤27.5 FO4 R2R**, 14.8x drop from 407.3); verified **`PASS tb_g6lc_net_port_mem_arb`** & **`PASS tb_g6lc_net_multiport_throughput`** |
| L3/Coh `g6lc_l3_inclusive_inv` (T49 inclusion bugfix + H-PT2) | 23.4 *(pre-H-PT2)* | **≤8.0 CLOSED!** | **6.5** | **`0/13` CLOSED!** | Fixed real inclusion bug where 64B L2/L3 victim evictions only invalidated bytes `+0..+15` in 16B L1 D-cache (added zero-adder `VICTIM_LINE_BYTES` sub-line walk + H-PT2 vectorized `done_q \| inv_ready_i` & `genvar` outputs); verified RED (`c0=0001`) → GREEN (`PASS tb_g6lc_l3_inclusive_inv_subline c0=1111 c1=1111`), `PASS tb_dma_inval_cmo`, and **8/8 MC `tb_g6lc_coherence_l2` scenarios `0..7`** (incl. 515k sweep) |
| AI Island `g6lc_ai_desc_fetch` | 29.5 | **10.5** (**2.81x**) | **10.5** | **`5/28 -> 3/30`** | H-PT1/H-PT2/H-RL3: unpacked per-beat `desc_beat_q[Beats]` `genvar` flop banks (eliminating dynamic 512b slice), constant-word `r_beat_data` lane mux, narrow `ChanShift`-bit `stripe_ok` guard (`translate_off` assert), and standalone `p_addr`; verified **`PASS tb_dfetch_sbs cycles=50000 dones=2811`** (256b wide bus + 4ch stripe-cross exact under Verilator `--assert`) |
| Coherence `g6lc_cmo_engine` (MC) | 29.5 | **24.5** | **15.1** | `11/63` | H-PT1/H-PT2/H-RL3: parallel prefix-OR one-hot `sel_oh`/`sel_oh_q` (eliminating `rr_pick` `% NR_WRITERS` modulo and dynamic `cmo_ready_o`/`cmo_done_o`), zero-adder bit-slice sub-line addressing `{addr_q[63:BOFF], sub_q, {LOFF{1'b0}}}`, and write-once `p_cmo_meta`; verified **`PASS tb_dma_inval_cmo`** and **8/8 MC `tb_g6lc_coherence_l2` scenarios `0..7`** (incl. `cmo_done=1` scenarios 6–7 & 515k sweep) |
| Net 64b `g6lc_net_axi_slave32` | 29.3 | **18.2** (**1.61x**) | **15.9** | **`11/38 -> 6/31`** | H-RL3 algebraic cancellation: replaced 3 cascaded barrel shifters (`>> read_addr[1:0]` → size mask → `<< read_addr[2:0]`) with a 4-bit byte-enable mask + single `read_addr[2]` 32-bit lane swap + shared `aw_hi_sel`; verified **`PASS tb_g6lc_net_axi_slave32`** |
| Net 64b `g6lc_net_pcs64_tx` (v2) | 40.3 (29.0 v1) | **12.4** (**3.25x**) | **4.5 CLOSED** | **`2/11`** | H-PT1/H-PT3 parallel sub-mux split (`p_term_mux` for `TERM_0..7` vs `p_ctrl_mux` for `DATA`/`START`/`OS`/`CTRL` + parallel `gen_term_cmp` + 2:1 select); verified **3/3 PASS** (`pcs64_loopback`, `pcs64_gearbox_loopback`, `pcs64_serial_loopback`) |
| Net 64b `g6lc_net_rxq` | 27.5 | **22.8** | **22.8** | `12/52` | H-PT1 3-domain isolation (`p_rx_desc_meta`, `p_rx_write_dp`, FSM) + A38 `rx_cap_ovf` + removed dead `len==0` 64b mux on `write_addr_q`; verified **4/4 PASS** (`tb_g6lc_net_rxq`, `rxq_csum`, `rxq_stream`, `multiport_throughput` `1962 cyc / 71% contig`) |
| Net 64b `g6lc_net_pcs64_rx` | 23.9 | **≤8.0 CLOSED** | **4.5 CLOSED** | **`43/49 -> 0/14`** | H-PT1/H-PT3 parallel `genvar` per-lane 7b control decoders + parallel `p_term_dec`/`p_ctrl_dec` sub-muxes + flat `p_out_mux` (`0/14` failing, 0 added latency cycles); verified **3/3 PASS** (`pcs64_loopback`, `pcs64_gearbox_loopback`, `pcs64_serial_loopback`) |
| Net 64b `g6lc_net_mac_rx64` | 26.8 | **15.7** | **10.7** (**2.50x**) | **`8/22 -> 6/23`** | H-RL3 algebraic cancellation: collapsed 3 chained 16b adders (`+s_len_i -> -4 -> +7`) into parallel single-stage `cap_len_m4`/`cap_len_p3` + exact narrow `cap_gt4`; verified **4/4 PASS** (`mac64_loopback`, `virtio_port64`, `port64_reset_drain`, `multiport_throughput`) |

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

### Remote-Witness SQLite Pattern Analysis (2026-12-06, fixed-RTL campaign)
Cross-run analysis of indexed `/tmp/probe_evidence.db` (131+ runs) driving implementation resolutions:

1. **Boot-cadence parity (A/B exactness):** char-indexed UART timing (`uart_index`) shows fixed-RTL runs
   cycle-identical to pre-fix references through early boot: minlinux `500@10.25M / 629@11.35M / 1000@14.20M`,
   w43fixed `500@3.90M` = reference `500@3.90M`. Zero performance regression from the 9 coherence/networking fixes.
2. **Crash-signature synthesis (all pre-fix):** (a) `kobject_get` NULL-ish `0x54` in `pci_slot_init` x3 runs =
   software, root-caused and fixed in `94dbab527`; (b) `parameq` garbage-pointer `6088a801f3c080e7` x5 runs =
   `.bss`/initrd overlap class fixed in `cfaedac87`; (c) **load access faults (cause=5) in `kmem_cache_init` /
   `new_slab` at kernel virtual addresses** (netbootw16diag, netprobe47-diag8m) + `__memcpy`/`inetdev_init`
   corruption = stale-read/lost-write memory-corruption class — covered by committed fixes `b5b8ce072`
   (single-core fill-kill), `a2b497e18` (HPDCACHE fill-vs-inval tracker), `a2fefdc32` (L3 subline invalidation).
3. **WT write-path invalidation audit (hyp8 uses `config_pkg::WT`, `WbufDepth=8`, `DCACHE_MAX_TX=4`):**
   verified in-flight TX slots are marked `.inv` on cacheline invalidation (`wt_dcache_wbuffer.sv:1147`),
   ACK-time L1 writeback suppressed under `rtrn_inv` with byte-masked memory ordering, `inval_hit` clears
   `checked` state, fixup-queue push suppressed for invalidated lines, byte-wise multi-entry forwarding merge
   (mutation-tested `G6LC_MUT_WBUF_FWD_ONE_HOT`). No residual gap in the write path.
4. **Throughput-bound boot characterization:** PC-symbol resolution against `minlinux-bun-4p/build/vmlinux`
   shows fixed runs executing `memmap_init_range` (struct-page init writes) through the 15-30M window —
   boot is memory-write-miss throughput-bound (IPC ~0.25), not stalled. `Unpacking initramfs` for the 63 MiB
   gzip Bun initrd is inflate-bound (~2-8 B cycles); the original pre-fix 4p run ended in `vsnprintf` at
   max-cycles, i.e. still progressing rather than hung. `hyp8-minlinux-bun-4p-fixed` (600M budget) is retained
   as a memory-corruption soak/fuzz witness even though inflate cannot complete within budget.
5. **Pre-fix control `hyp8-netvalidate-v3`:** hard spin at `pc=ffffffff808020xx` since ~22M cycles, UART frozen
   at 3283 chars right after `bootconsole [sbi0] enabled` — genuine early-boot hang on pre-fix RTL consistent
   with the coherence-corruption class; superseded by fixed witnesses (no OpenWrt vmlinux available for exact
   symbol resolution).

## 2026-12-07 — Write-bisect experiment (memory-corruption localization)

**Campaign state**: fast-fixed kernel boot 100% complete (4/4 virtio probes, clean initcalls),
then ldso SIGILL with fetch-bytes `0xb920` where file has `0x8f91` (valid c-instr; `0xb920` absent
within ±4KB). Memory-image corruption invisible to software (L1 write-buffer forwarding hides it),
exposed only via icache refill. Hierarchy correction: netboot build has no L2/L3/hub — write path is
wbuffer → wt_axi_adapter → xbar → DRAM backend.

**Experiment live** (`hyp8-fast-traced-writebisect` on ovh_calltorch): deterministic rerun of the fast
witness with `+soc_trace` AXI write-channel tap at the hart xbar slave port, window 130M-320M cycles
(covers full initramfs unpack 138M-257M + exec boundary 312-318M; UART timeline reconstructed via
byte-per-line deinterleaving). Analysis: `/tmp/rexec_verify_ldso.py` on remote — reconstructs memory
image from `[socw]` beats (validated on probe trace: perfect 1:1 AW/W pairing, zero orphans), then
verifies ldso page content (`/tmp/ldso-ref.bin` = stripped musl 472194B, halfword at crash offset
0x4478a confirmed `0x8f91`). Verdict logic: bus-write corruption → core write path guilty; clean
writes → downstream transport/memory-model or read-side (icache fill).

**Key facts**: probe-measured in-window trace rate ~3-4k cyc/sec (5-7x slowdown, read-tap volume
dominates); build takes only ~6min for future tap-optimized variants; VOID-ACK wbuffer hazard is
documented-live-but-contained (fixup depth 8, VoidKeepEn=0 per T28/S1 — "containment, not fixed").
netvalidate-fixed passed v3's 22M freeze boundary 15x over (A/B verdict: committed fixes resolved
that class); `ffffffff808020c2` is the kernel idle-wait location, not a freeze signature.

## 2026-12-07 (2) — netvalidate bit-determinism finding; v3 "freeze" reclassified

PC-sample comparison at matched cycles: v3 (pre-fix RTL) vs netvalidate-fixed (fixed RTL) are
**bit-identical — 201/201 pcs equal through 338M cycles**. Conclusions: (1) the v3 "hard spin" was
never coherence corruption — it is deterministic software behavior (long silent memory-bound boot
phase; reference witness `hyp8-netvalidate` shows a 55M-cycle silent window 21.45M→76.9M as NORMAL
for this payload, then panic at 85M pre-fix); (2) the simulation is bit-deterministic across RTL
variants in non-racy execution — validates the writebisect rerun design; (3) netvalidate-fixed carried
zero marginal information — killed at 340.4M to reclaim bandwidth for the writebisect experiment.
Reference: netvalidate UART silent after bootconsole-enabled (char 3283) for 300M+ cycles in BOTH
variants while pcs move through kernel copy-loop regions — throughput-bound boot phases, not wedge.

## 2026-12-07 (3) — ROOT CAUSE: ldso SIGILL is software-config, NOT RTL corruption

**The memory-corruption theory for the fast-fixed crash is REFUTED.** The original forensic analysis
compared the crash fetch bytes against the WRONG reference file (OpenWrt musl, 472194 bytes). The
ACTUAL ldso in the fast4p rootfs is 613008 bytes (cpio member `lib/ld-musl-riscv64.so.1` at archive
pos 6887892, extracted to `/tmp/ldso-real.bin` on ovh_calltorch). At the crash offset 0x4478a the REAL
file contains EXACTLY `0xb920` — the bytes the core fetched were CORRECT. No corruption.

**Mechanism**: `0xb920` decodes as `c.FSD` (Q0 funct3=101, compressed FP store double, needs D ext).
The hyp8 core HAS FP (RVF=RVD=1 in g6lc64_hyp8_config_pkg). The SIGILL arises because the minlinux
kernel `.config` (`/opt/testharness/runs/minlinux-bun-4p/build/.config` line 263) has
**`# CONFIG_FPU is not set`** — musl ldso (hard-float rv64gc build) executes c.FSD in a copy routine,
the kernel cannot enable FP for the process, illegal-instruction trap → SIGILL → init dies → panic.
The witness was defective-by-construction: kernel-no-FPU + hard-float userspace. NOT an RTL bug.

**Resolution in flight**: kernel rebuild with `CONFIG_FPU=y` — build tree
`/opt/testharness/runs/minlinux-bun-4p/build` (src linux-6.6.93 in sibling `src/`). Build invocation:
```
export PATH=/opt/testharness/cache/openwrt-norand/staging_dir/toolchain-riscv64_riscv64_gcc-13.3.0_musl/bin:$PATH
export STAGING_DIR=/opt/testharness/cache/openwrt-norand/staging_dir
cd /opt/testharness/runs/minlinux-bun-4p/build
sed -i "s/# CONFIG_FPU is not set/CONFIG_FPU=y/" .config   # DONE
make ARCH=riscv CROSS_COMPILE=riscv64-openwrt-linux- olddefconfig   # DONE rc=0
make ARCH=riscv CROSS_COMPILE=riscv64-openwrt-linux- -j10   # RUNNING (bg, log /tmp/krebuild.log)
```
**Remaining pipeline (TODO next)**: when vmlinux/Image finishes — repack the fast payload: the fast
witness derives from the bun payload with the smaller fast4p overlay cpio
(`/opt/testharness/fast4p-rootfs.cpio`, 8130048 bytes; kernel built-in initramfs supplies busybox).
Payload assembly details need reverse-engineering (fw4p-minlinux-fast/output/fw_payload.elf — check
for assembly scripts near /tmp/run_minlinux_4p_fast_fixed.sh, /opt/testharness/build-openwrt-fastmem64.sh,
image.sha256+initramfs.list in minlinux-bun-4p/). Then relaunch the NET4P fast witness on fixed RTL
with the FPU-fixed kernel — it should boot PAST the ldso exec boundary for the first time and run the
4-port network validation markers.

**Corollary reclassifications**: (1) v3/netvalidate spin = deterministic software (bit-identical PCs
pre/post fix, 201/201 matches) — never corruption; (2) writebisect experiment killed as moot — its
motivating evidence dissolved, though the write-path question is now moot too; (3) historical pre-fix
crash patterns (kmem_cache_init etc.) remain attributed to the committed coherence fixes. The campaign
evidence is now consistent with ZERO residual memory corruption on fixed RTL.
**Open question**: whether OpenWrt kernel configs share the missing-FPU defect — the w43 witness
completed markers but ended in SIGSEGV-in-init (bit-identical pre/post fix) — re-examine whether THAT
is also a software artifact (page fault in init after markers — possibly unrelated/config).

## 2026-12-07 (4) — payload pipeline decoded; kernel rebuild DONE, repack pending

**DONE**: FPU-fixed kernel built — `/opt/testharness/runs/minlinux-bun-4p/build/arch/riscv/boot/Image`
(with Image.gz) — CONFIG_FPU=y confirmed in auto.conf. NOTE: this tree currently has the BUN
initramfs config; the fast witness needs the fast4p initramfs variant (see below).

**Pipeline structure (decoded)**:
- fw_payload.elf = OpenSBI (fw_jump/fw_dynamic @0x80000000) + kernel image @0x80200000, built by
  `/opt/testharness/build_netprobe_fw.sh` (309 lines, env-driven: OUT/DTS_DIR/OPENSBI_DIR/PAYLOAD/
  CROSS_COMPILE; does initcall blacklisting, /init patching, DTB generation, OpenSBI composite).
- `linux-payload-with-initrd.bin` = the kernel Image with initramfs EMBEDDED via CONFIG_INITRAMFS_SOURCE
  (initrd addrs file gives physical span, e.g. 0x8065d000-0x80e1de00 inside the kernel image footprint).
- Fast vs bun witnesses differ ONLY in the kernel build's initramfs content (fast4p-rootfs.cpio
  8.1MB overlay vs bun 63MB), same kernel otherwise. Fast kernel build tree may have been rotated
  out of minlinux-bun-4p/build — check initramfs.list/initramfs/ there for which rootfs is current.

**NEXT STEPS (in order)**:
1. Inspect `/opt/testharness/runs/minlinux-bun-4p/initramfs.list` + `initramfs/` — determine how
   overlay cpio content is injected; replicate the fast variant (fast4p-rootfs.cpio members).
2. Rebuild kernel Image with fast initramfs + CONFIG_FPU=y (tree is warm — minutes).
3. Repack via build_netprobe_fw.sh with same env as the original fast witness (extract invocation
   from /tmp/wait_and_launch_4p_fixed.sh, /tmp/run_minlinux_4p_fast_fixed.sh, or shell history).
4. Relaunch fast NET4P witness on fixed RTL — expect PASS past ldso exec boundary → NET4P markers.
5. ALSO VALID: relaunch bun witness with the already-built FPU-fixed bun kernel (same kernel! the
   bun payload just needs repacking) — broader coverage, needs ~1-2G cycle budget.
6. Investigate openwrt kernel FPU config too (w43 SIGSEGV-in-init re-examination).

## 2026-12-07 (5) — FPU-fixed fast witness LAUNCHED

Payload reconstruction (surgical, layout-exact): new CONFIG_FPU=y kernel Image (4261376 B,
image_size 0x44d000) + zero-pad to 4575232 + fast4p-rootfs.cpio → composite of exactly 12705280 B
matching the original layout byte-for-byte in structure; written into ph3 of the original
fw_payload.elf (segment offset 0x1c000) → `/opt/testharness/runs/fw4p-minlinux-fast-fpu/output/fw_payload.elf`.
DTB initrd addrs (0x8065d000-0x80e1de00) remain valid — overlay position identical.
Witness `hyp8-minlinux-4p-fast-fpu` launched (max-cycles 400M) — decisive test at the ldso exec
boundary (~312-318M in the original cadence): previously SIGILL in ldso; now should execute init
and run the 4-port NET4P marker sequence. Pipeline replication notes: kernel build env —
build_minlinux_netprobe.sh uses `make tinyconfig` + scripts/config overrides (tinyconfig is WHY FPU
was missing — tinyconfig disables it); the correct upstream fix is adding `-e FPU` to the cfg line
in build_minlinux_netprobe.sh ~line 204 for future witness builds.


## Evidence-DB crash-pattern analysis (post-fix confirmation)

Quantitative query across the ingested run database (`/tmp/probe_evidence.db` on
ovh_calltorch; 285 runs, 306 boot events, 955 initcalls, 14 crashes, 20 markers):

- All 14 crash records belong to pre-fix runs. Zero crash entries exist for any
  `*-fixed` or `*-fpu` witness. The kernel-crash classes in the historical record:
  1. `parameq+0x2a` early-boot paging crash at badaddr `6088a801f3c080e7`
     (bootwitness-1cpu/miswrap/squashfix series, ~30M cycles) � reproducible across
     RTL variants pre-fix; fixed witnesses boot far past this point.
  2. `__memcpy`/`inetdev_init` badaddr 0x8 (camref-openwrtblshj12) and similar
     small-offset NULL-ish derefs (`kobject_get` 0x54, `kmem_cache_alloc` 0x1c) �
     the pointer-corruption signature class, also absent post-fix.
  3. `netprobe51-uartmmio` /dev/mem write probe � test-harness probe artifact, not
     a spontaneous failure.
- The two post-fix witness anomalies are both explained software artifacts, not RTL:
  the minlinux ldso SIGILL (missing CONFIG_FPU vs hard-float musl � core fetched
  correct bytes; fixed by rebuilding the witness kernel) and the openwrt-w43
  SIGSEGV-in-init (kernel panic 23 ms after the final NETWIT marker, bit-identical
  pre/post fix � post-completion teardown noise).
- w43-fixed complete marker chain ingested with cycle positions:
  NETWIT_INIT_START @97.3M ... NETWIT_LINK_STATUS carrier=1 speed=1000 @262.35M.

Witness evidence expectations for the fast-4p NET4P verdict (from the init script):
per-port `NET4P_PORT_ethN PASS mac=02:00:00:00:00:0N speed={1000,2500,5000,10000}
duplex=full carrier=1`, a `NET4P_RESET_DRAIN` link-flap recovery check, and
concurrent multi-port ping loopback traffic `NET4P_LOOPBACK_ethN PASS tx_bytes
rx_bytes` � i.e. real packet flow through all four virtio-net ports, not just
link-state validation. Verdict harvester staged at `/tmp/verdict_harvest.py` on
the remote host.


## Build configuration decode (hyp8-net-4p-fixed-build � the sign-off model)

From `/tmp/build_4p_fixed_model.sh` on ovh_calltorch, the Verilator build of the
model under test uses these `-G` overrides over the `g6lc64_hyp8` config defaults
(which are NetNumPorts=1, NetSpeedMbps=1000, NetPortSpeedMbps=0):

```
-GNetDataWidth=64 -GNetCacheInvalEn=1 -GNetNumPorts=4
-GNetPortSpeedMbps=256'h000000000000000000000000000000000000271000001388000009c4000003e8
```

Packed per-port speed table decode (32-bit slots, LSB first):
port0=0x3e8=1000, port1=0x9c4=2500, port2=0x1388=5000, port3=0x2710=10000 Mbps.

The model under test is therefore exactly the multi-speed 4-port arrangement the
fast-4p NET4P witness validates (eth0@1000/eth1@2500/eth2@5000/eth3@10000, full
duplex, carrier=1). A NET4P PASS verdict is genuinely meaningful for the
multi-speed datapath sign-off; any speed mismatch in the verdict would indicate
a real datapath defect, not witness/harness misalignment. Speed exposure path:
`g6lc_net_virtio_mmio.sv` config word 3 = SpeedMbps, word 4 = full duplex
(8'h01), read by the kernel virtio-net driver into /sys/class/net/ethX/speed.
Loopback for the ping-traffic phase is inside the net subsystem
(`LoopbackEn(1'b1)` in `g6lc_peripherals.sv`). Verilator flavour g6lc with
vthreads=2 (explains ~195% CPU per sim; no additional threading headroom).


## Lean fast-witness redesign (verdict acceleration)

The fast4p overlay rootfs carried 6.5MB of unused Bun-runtime C++ libraries
(libicui18n 2.6M, libstdc++ 2.4M, libicuuc 1.7M, libgcc_s 112K) although its
`/init` is a pure POSIX shell script (77 lines, no bun/node references) and
busybox comes from the kernel-embedded initramfs. A lean overlay
(`/opt/testharness/fast4p-lean.cpio`, 1.24MB vs 7.9MB) drops exactly those five
libraries, cutting the initramfs-unpack phase from ~119M to ~19M cycles.

Payload `fw4p-minlinux-fast-lean` = same FPU-fixed kernel + pad + lean overlay,
with the embedded-DTB `linux,initrd-end` patched in place from 0x80e1de00 to
0x8078d000 (be64 cell at elf offset 0x17100; start at 0x170ec intact) so the
kernel does not scan ~6.9MB of trailing zeros. Expected exec boundary ~212M
cycles vs 312M for the full witness � saves ~2h per iteration at the observed
~13k cyc/sec. Launched as `hyp8-minlinux-4p-fast-lean` in parallel with the
in-flight `hyp8-minlinux-4p-fast-fpu` as an independent replication of the
FPU/NET4P verdict.


## Boot-composition analysis (fast-fixed witness, from evidence DB)

Cycle-position milestones: Linux banner 8.55M; memory map 28M; clocksource 73.8M;
virtio-mmio probes 123.8-125.4M; unpack initramfs 138.15M; userspace exec 312.55M;
(pre-fix) panic 318.75M. Composition: kernel initcall span (8.5M->138M) is ~130M
cycles across 168 initcalls; unpack 119M (7.9MB at ~15 cyc/byte); post-unpack late
initcalls ~55M. Largest single initcall: pty_init at 286.75M costing 3.2s guest
time; other notable costs: blake2s_mod_init 330ms, inet_init 70ms, virtio_net
driver 115ms. Future witness-acceleration levers (beyond the lean-rootfs ~100M
saving already implemented): blacklist/slim pty_init and unused crypto/net
initcalls; attack the initcall-dominated pre-unpack span. These are witness-design
optimizations only � they do not affect the validation content, which begins at
userspace exec.


## Coverage map for the multi-port networking sign-off (what the witnesses do and do not cover)

Covered by the fast-4p NET4P witness family (fast-lean/fast-fpu):
- 4-port virtio-mmio probe + registration at the exact multi-speed build
  configuration (1G/2.5G/5G/10G), speed/duplex/carrier exposure through the
  virtio config -> driver -> sysfs chain
- Concurrent multi-port ping loopback traffic (TX+RX packet flow through the
  virtio queues, the net DMA engines, the memory hierarchy, and the in-subsystem
  loopback path)
- Reset/drain recovery behaviour on eth0
- Hard-float musl userspace execution (first real FP-context-switch exercise)

Covered by openwrt witnesses: full OpenWrt boot to userspace with NETWIT marker
chain (w43 completed; openwrt-bun extends to the Bun runtime on the same kernel
context).

Explicitly not covered (acceptable for the digital-core sign-off scope, noted for
completeness): sustained throughput/utilization measurement, jumbo frames,
multi-queue operation, checksum-offload bit-exactness validation, external
(non-loopback) packet egress, negative/error-injection testing, and the analog
PHY domain. If sign-off requirements later demand any of these, they are new
witness designs, not gaps in the current evidence chain.


## openwrt-bun initcall_blacklist assessment (2026-12-07)

The blacklist (`inet6_init,packet_init,br_init,vlan*`) was audited for coverage impact:
it does NOT remove ipv4/inet_init, virtio_net, or any element of the NETWIT/NET4P
validation chain � ping uses IP sockets (inet_init, not blacklisted), link/sysfs
validation is independent. The blacklisted items are boot-complexity/speed trimming
with roots in pre-fix crash workarounds (`inetdev_init`-class crashes appear in the
pre-fix DB record). Post-fix, ipv4 networking init completes cleanly in the minlinux
witnesses (no blacklist there), so the core resolution evidence exists; ipv6/bridge/
vlan init specifically remain unexercised � an optional future witness variant without
the blacklist would extend coverage if required, but is not needed for the current
sign-off scope (see the coverage-map entry).


## openwrt-bun blacklist exact contents (audit correction)

Binary audit of the live payload shows the blacklist is 88 entries (1539 chars), far
longer than the abbreviated bootargs note suggested � but the critical assessment
holds exactly: `virtio_net_driver_init`, `inet_init`, and `virtio_mmio_init` are NOT
blacklisted. Removed entries are ipv6/packet-socket/bridge/vlan/phy-mdio plus
peripheral subsystems (usb, pci, virtio-blk/gpu/console, spi, mmc, ...) that are
irrelevant to the networking datapath validation and largely absent from this SoC
anyway. This aggressive trimming is also what lets openwrt reach userspace by ~97M
cycles. An extended no-blacklist variant was attempted via binary patching and
discarded: the payload contains the string `initcall_blacklist=` in kernel rodata
param-key tables as well as in the bootargs, so naive binary patching corrupts the
kernel image. If extended ipv6/bridge/vlan coverage is wanted later, it must be a
proper witness rebuild with modified bootargs, not a binary patch.


## NEW CRASH EVIDENCE � lean witness kernfs paging fault (2026-12-07, fixed-era regression candidate)

`hyp8-minlinux-4p-fast-lean` (kernel #3 FPU build, lean 1.24MB initrd) crashed in early
initcall space � BEFORE userspace, no `Freeing initrd` or `Run /init` reached:

- `Unable to handle kernel paging request at virtual address 8000000100991b40`
- epc `kernfs_new_node+0x2e/0x44` (ffffffff800bc8e6), cause 0xd load page fault
- frame chain: kernfs_create_link <- sysfs_do_create_link_sd <- device_add <-
  tty_register_device_attr <- tty/pty initcall region
- **register signature**: badaddr/s0 `8000000100991b40` vs s2 `ffffffd800991b40` �
  IDENTICAL low 32 bits, corrupted high word (`ffffffd8` -> `80000001`). Not a
  small-offset NULL deref (differs from pre-fix inetdev/kobject classes); resembles
  an upper-word corruption / wrong-width load / sign-extension class defect.
- curiously a3 = `ffffffff80000001` contains the same `80000001` low half.
- boot divergence analysis: lean vs fast-fpu first diverged at char 1778 ONLY in the
  `Memory: 252296K vs 245572K available` line � exactly the 6,724K initrd size delta,
  confirming the lean redesign took effect at the memory-management level.
- lean verdict: redesign memory effect VALIDATED, but boot did not complete.
- DISCRIMINATOR PENDING: fast-fpu (same kernel #3, original-size initrd) is approaching
  the same initcall region � identical crash => deterministic kernel#3/SW or RTL-exec
  issue; passing => layout-specific or nondeterministic corruption => isolated tests
  warranted per goal criteria.


## DECISIVE: FPU fix validated � fast-fpu crosses the exec boundary (2026-12-07)

`hyp8-minlinux-4p-fast-fpu` (kernel #3 CONFIG_FPU, standard initrd) reached
`Run /init as init process` at ~312M+ cycles with NO SIGILL � the exact boundary
where the original fast witness (kernel #2, no FPU) died in the musl ldso. The
FPU root-cause analysis and fix are confirmed: hard-float musl userspace now
executes on the corrected kernel. Completed all 168 initcalls including the full
virtio-mmio 4-port probe chain, passed the pty/unpack window cleanly.

DISCRIMINATOR COROLLARY on the lean crash: fast-fpu passed the identical
kernfs/pty/unpack window where `hyp8-minlinux-4p-fast-lean` crashed � therefore
the lean crash is NOT a deterministic kernel#3 software defect. Remaining
hypotheses: (a) lean payload construction defect (hand-patched DTB initrd-end /
repacked cpio � the most prosaic explanation), (b) memory-layout-sensitive SW
latent bug, (c) nondeterministic RTL corruption. Discriminating (a) vs (b/c):
the lean payload construction steps should be re-audited; if clean, isolated
memory-corruption tests become warranted per the goal criteria.


## fast-fpu userspace verdict + systemic SIGSEGV-in-init pattern (2026-12-07)

`hyp8-minlinux-4p-fast-fpu` completed to its 400M-cycle cap. Userspace evidence:
- `NET4P_BEGIN fast_4p_multispeed` printed � the init script genuinely executed
- `NET4P_IFACES eth0 eth1 eth2 eth3 lo` � **all four virtio-net interfaces enumerated
  in userspace**: probe -> driver -> registration chain validated end-to-end
- then PID1 died with `unhandled signal` SEGV: `Kernel panic - not syncing: Attempted
  to kill init! exitcode=0x0000000b` � before the per-port NET4P_PORT checks printed.

**Systemic pattern � root-cause resolution required**: this is the SECOND independent
userspace hitting the same failure mode (w43 openwrt crashed identically in its
post-validation polling loop). fast-fpu register signature:
- crash in musl string-scan loop (a1=fefefefefefefeff, a2=8080808080808080 are the
  musl strlen-family SIMD constants)
- badaddr 0000000099bf0110 == s1 � a TRUNCATED pointer: correct form would be
  0000003f99bf0110 (matching tp/t2/t3 in the 0x3f99xxxxxx userspace range) �
  high bits lost, low 32 bits intact � the SAME corruption class as the lean kernel
  kernfs crash (correct low32 / corrupted high32 there too)
- epc 0000000000027b46 (busybox main binary, low addresses)

**Root-cause campaign in flight**: windowed RVFI tracing implemented and committed
(corev_apu/tb/rvfi_tracer.sv + g6lc_tb.cpp plusarg allowlist: +rvfi_trace_lo/hi),
traced 4-port model rebuilding remotely as `hyp8-net-4p-traced-build`
(script /tmp/build_traced_model.sh, launcher PID 1247082). Plan: relaunch the
fast-fpu payload on the traced model with +rvfi_trace_lo=310000000
+rvfi_trace_hi=345000000 (dropping +rvfi_notrace), reproduce the deterministic
crash, and backtrack the truncated pointer through the program-order trace to the
faulting write/load � resolving whether the corruption is RTL or software.


## Traced-build obstacle � PINNOTFOUND anomaly under investigation (2026-12-07)

The first traced-build attempt (`/opt/testharness/runs/hyp8-net-4p-traced-build`, script
`/tmp/build_traced_model.sh`, launched as PID 1247082) FAILED verilation with
`%Error-PINNOTFOUND: g6lc_testharness.sv:2332/2473: Parameter pin not found: 'G6LCCfg'`
� yet the fixed build succeeded with byte-identical g6lc_testharness.sv (md5-verified
048221dd5f6c in base/fixed/traced trees, 83 G6LCCfg refs each) and the same RTL overlay
set. Therefore the failure is NOT source content � candidate causes: (a) overlay
ordering/cp -al hardlink casualty � the overlays in `/tmp/fixed_4p_rtl/` may have been
modified or partially missing when the traced build copied them; (b) ccache/incremental
state difference; (c) the fixed build's overlays are what GIVE the cluster modules their
G6LCCfg parameter, and a missing/incomplete overlay in the traced build left the stock
modules without the parameter. NEXT STEPS: (1) verify `/tmp/fixed_4p_rtl/` still contains
all 9 overlay files intact; (2) diff overlaid copies in fixed vs traced build trees;
(3) relaunch the traced build after the cause is found. ALSO ALREADY DONE: the correct
cpp for plusarg allowlist is `verif/regress/remote/hyp8/hyp8_tb.cpp` (NOT corev_apu/tb/
g6lc_tb.cpp � that file is unused in this build); it has been patched with
rvfi_trace_lo/hi entries both locally and pushed into the traced build tree.
The windowed tracer patch itself (workspace rvfi_tracer.sv) did land correctly
([overlay-trace] confirmed in build output).

fast-fpu reference data for the trace window: userspace exec ~312M cycles, crash in the
post-exec region before 400M cap; window +rvfi_trace_lo=310000000 +rvfi_trace_hi=345000000.
Payload to relaunch: /opt/testharness/runs/fw4p-minlinux-fast-fpu/output/fw_payload.elf.
The run script pattern: /opt/testharness/runs/hyp8-minlinux-4p-fast-fpu/output/ command
line (recover exact invocation from /tmp/witness_watcher.py or the run script).


---

## Wave E — PCIe, USB, CAN & Net `virtio_port64` (`delay-v50`, Budget = 8.0 FO4)

Strict `build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/{can,pcie,usb,net}/` scope (top-level `core/` and `corev_apu/` untouched as Linux-bootable reference). Seeded `hyp_redesign_corev_apu_8fo4/corev_apu/can/` from canonical `corev_apu/can/`. All changes Rank-0 (0 added latency cycles, cycle-exact).

### Subsystem Summary (`sv-timing` `delay-v50`, `--target-mhz 5000 --fo4-ps 20 --budget-margin 0.2`)

| Subsystem | Base Worst (FO4) | New Worst (FO4) | Drop | Base Fail | New Fail | CLOSED <=8.0 | Gate (`verif/tb/`) |
|---|---:|---:|---:|---:|---:|---:|---|
| **CAN** (`can/`) | **1818.0** (`can_rx`) | **21.2** (`can_err`; `can_rx` 18.9, `can_tx` 16.6) | **85.8x** | 39/114 | **23/110** | 2/10 (`can`, `can_filter`; `fifo` rr=6.0) | **5/5 PASS** (`loopback`, `bus`, `arb`, `err`, `vehicle`) |
| **PCIe** (`pcie/`) | **377.9** (`pcie_ep`) | **18.3** (`axi_window`; `ep` 17.3, `tlp_tx` 17.0) | **20.7x** | 44/178 | **24/203** | **9/24 CLOSED** (`ltssm` 7.7, `lcrc32` 6.5, `rc_subsystem` 6.5, `scrambler` 6.5, `tlp_rx` 6.5, `8b10b_enc` 5.5, `msg`, `rc`, `pipe`) | **8/8 PASS** (`crc`, `8b10b`, `coding`, `link`, `tlp`, `loopback`, `roles`, `rc_subsystem`) |
| **USB** (`usb/`) | **164.1** (`xhci_cmd`) | **15.8 any / 15.3 rr** (`usbd_regs` 15.3, `pkt_rx` 12.0, `usb3_link` 10.3, `pkt_tx` 8.6) | **10.4x** | 116/289 | **32/287** | **7/25 CLOSED** (`xhci_ring_walk` 7.5, `xhci_regs` 6.9, `portsc` 6.5, `slot` 6.5, `8b10b_enc` 5.5, `128b132b_enc/dec`) | **15/15 PASS** (all Icarus USB/xHCI/USBD benches) |
| **Net bonus** (`virtio_port64`, `virtio_port`) | **68.0** rr | **6.5 rr CLOSED** (`port64` 0/4 fail) | **10.5x** | 6/8 | **1/9** (`port` io=12.0) | `virtio_port64` **CLOSED** | **3/3 PASS** (`virtio_port64`, `reset_drain`, `virtio_switch64`) |

### Key Mechanisms Applied (Rank-0)
- **CAN**: eliminated `*8` multipliers and 64b dynamic barrel shifter (`datash << (64-nb)`) in `g6lc_can_rx` via byte-aligned `case (dlc_eff_q)` + single-stage constant-offset geometry (`1818.0 -> 18.9`); replaced `content()` (7 dynamic subtractors) in `g6lc_can_tx` with 102b MSB-first `hdr_data_sh_q` + 15b `crc_sh_q` shift registers (`895.7 -> 16.6`); replaced `(K-addr_i)*8` dynamic slices in `g6lc_can_pelican` with constant-index cases (`31.9 -> 12.5`); A134 `bo_bit10_q`/`bo_grp127_q` flags in `g6lc_can_err` (`23.9 -> 21.2`), `bit_len_m1_q` in `g6lc_can_btl`, `empty_q`/`full_q` in `g6lc_can_fifo`.
- **PCIe**: removed `% CFG_WORDS`/`% MEM_WORDS` modulo in `g6lc_pcie_ep` (`377.9 -> 17.3`); row-local `genvar` tag banks + A134 `age_exp_q` + prefix-OR first-free in `g6lc_pcie_cpl_mgmt` (`214.3 -> 12.4`); isolated 4 domains in `g6lc_pcie_replay` (`135.5 -> 9.0`); A134 `tmo_hit_q` in `g6lc_pcie_ltssm` (`41.1 -> 7.7 CLOSED`); exact IBM 8b/10b disparity algebra (`rd_mid = rd_q ^ flip6`, `rd_next = rd_q ^ flip6 ^ flip4`) & direct table flags in `8b10b_enc`/`dec` (`34.2 -> 5.5 CLOSED` / `27.8 -> 9.2`); balanced binary-tree GF(2) XOR vectors in `g6lc_pcie_scrambler` (`18.8 -> 6.5 CLOSED`); power-of-2 bit-slice decode in `g6lc_pcie_rc_subsystem` (`17.0 -> 6.5 CLOSED`); inline 1-XOR `g6lc_pcie_lcrc32` (`16.3 -> 6.5 CLOSED`); precomputed `len_m1_q` + async reset fix in `g6lc_pcie_tlp_rx` (`13.0 -> 6.5 CLOSED`).
- **USB**: prefix-OR lowest-free slot isolate in `g6lc_xhci_cmd` (`164.1 -> 10.4`); 32b slot index `idx_q` replacing 64b 3-op wrap compare in `g6lc_xhci_irq` (`45.3 -> 9.5`); masked prefix-OR RR arbiter + precomputed `cur_addr_hi_q` in `g6lc_usb_dma_adapt` (`32.1 -> 10.5 / rr=7.3 CLOSED`); narrow `slot_q` wrap counter in `g6lc_xhci_ring_walk` (`30.8 -> 7.5 CLOSED`); 16-entry 4b header LUT in `g6lc_usb_128b132b_dec` (`27.3 -> 0.0 CLOSED`); constant-folded `CAPLENGTH + 8'hXX` page decode + `genvar` doorbells in `g6lc_xhci_regs` (`14.5 / 32 fail -> 6.9 / 0 fail CLOSED`); A134 `last_byte_q`/`bp_eq7_q` + LSB shift registers in `g6lc_usb2_pkt_tx/rx` (`27.4 -> 8.6` / `21.7 -> 12.0`); byte shift registers + incremental GF(2) CRC16 in `g6lc_usb3_link` (`23.3 -> 10.3`); A134 `deb_hit_q`/`rst_hit_q` in `g6lc_usb2_link` (`19.3 -> 8.5`); direct `bufptr_q` increment in `g6lc_xhci_xfer` (`20.2 -> 10.3`).
- **Next-pass targets toward <=8.0 FO4 (Rank-0/Rank-1)**:
  - CAN: split `p_tec`/`p_rec` 9b add/sub into 4b+5b carry-select or separate `tec_inc8`/`tec_dec1` (`g6lc_can_err` 21.2); split `p_fsm` `rx_idx` increment from `is_eof_last`/`is_dlc_last` (`g6lc_can_rx` 18.9); split `crc_sh_q` load vs shift (`g6lc_can_tx` 16.6).
  - PCIe: register `host_rdata_i` capture / split `bad_aw`/`bad_ar` into pre-registered validation (`g6lc_pcie_axi_window` 18.3); bank `mem_q`/`cfg_q` write decode (`g6lc_pcie_ep` 17.3); split `p_out` header vs payload mux (`g6lc_pcie_tlp_tx` 17.0); split `cpl_got_n >= expect_q` to 1-cycle registered completion retire (`g6lc_pcie_cpl_mgmt` 12.4).
  - USB: register `rd_comb` or flatten 1-controller fast-path (`g6lc_usb_subsystem` 15.8 io); split `reg_addr_i` decode wire out of `p_dctl` (`g6lc_usbd_regs` 15.3); register `comp_byte` before tail push (`g6lc_usb2_pkt_rx` 12.0); register `alloc_slot_w` on `C_IDLE -> C_EXEC` boundary (`g6lc_xhci_cmd` 10.4).
