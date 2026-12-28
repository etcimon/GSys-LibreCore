# MC8 retirement and timing evidence, 2026-12-27

Continuation of [retire8](retire8-caller-plan.md). Remote tags below are
under `/opt/testharness/runs/` on `ovh_calltorch`, via `testharness_proxy.py`.
Use a fresh database and preserve the original logs and manifests. All short
firmware runs here use `hyp8-w16-fw-mc8`, SHA-256
`527a06be597b23877839fa7fca72e15bbdd4a4d9ef187f9af234f627a2448fff`.
RC 120 is a budget stop, not a program exit or a successful boot.

## Retirement and ownership

Keep the 128-entry ROB and bounded replay escape. Changing only the MC8
scoreboard from 128 to 64 slots limits the speculative window and changes
TIDs from seven to six bits. Core 0 hart 0 counts; load replay is core-wide.
Remote names have prefix `hyp8-w16-`; append `-owrt2m` (`-owrt` for 7c).

| Model | C0H0 at 1.9M | Near 2M | Load replays near 2M | Load replays at 50k |
|---|---:|---:|---:|---:|
| part7c-mc | 585566 | 618332 | 1 | 0 |
| part7e-disp-mc | 379796 | 398185 | 1638 | 27 |
| part7j-sb64-mc | 585636 | 619415 | 3 | 0 |
| part7k-sb64-iq-mc | pending | pending | pending | 0 |

7c is sampled at local 2000000, 7e and 7j at local 1999986 (all eight
harts retired). The first 7e replay is at 36679, TID 83, PC 0x80011214,
VA 0x80045dc8, WAIT_PAGE_OFFSET at 64 with a speculative-store conflict.
This precedes secondary release. It does not establish a cross-core cause.
At 50k the OR counter `mem_viol` is 32/1/2 on 7e/7j/7k; do not conflate
memory-order recovery with `lu_replay` or architectural failure.

`-ipc-check` probes used equal ELF hashes. At fixed C0H0 retirement counts
10019/60617/10620, ALU/NOP/load-hit cycles fell from 6285/22746/35668 (7j)
to 5713/22170/34090 (7k). Program exit 0, harness 125 HELD: not SMP passes.
Only `mc_all_harts_present` completed RC 0 with C0H0=3263 and the other seven
at 25 each on 7k. Model SHA-256
`475a5344d4b6b03aaf9b2f947f9cf09cee9eb4c4702ebc87ef064b11bca53bb0`.

The isolated `hyp8-w16-part7l-edge-a1/output/peer-a1/progress.sqlite`
snapshot uses `runs` to distinguish `mc_peers=held` on the three probes
from `retired` on the presence test. The latter is a physical-core flag:
verify nonzero `thread.retired` on all eight distinct (core, local hart)
pairs separately. At local 200000 the live 7k witness reached 52382/17715
on C0H0/H1 vs 51049/17715 on 7j. This is not a 2M result or evidence of
secondary release. No shared DB rewrite. SHA-256 of the isolated scripts:

- `ingest.py`: `c55bd92a5c3b82ce92ded47457e503f59f74376db2de8fd25e93d370e438c88a`
- `query.py`: `185d04b92b4bbf97e32d397abc8500a4386792bbcb39b3de0143a56a9e53f385`

For 7e and 7j, `-edge50032-a1` preserves the complete `-stamped50k-a1`
trace byte prefix. The next rows are exactly the missing final PCs:
H0 0x8001116e @49991 and H1 0x800002f6 @49990 respectively. Compare the
per-hart difference of adjacent `+smt_cyc_progress=1` retired counts at
local c with the number of trace records at c+6, and compare `last_pc` with
the last lane on advancing edges. Through c=50015 this matched 100030
hart-edges per model and 14712/15895 retirements. Offsets 5 and 7 each
failed over 12000 comparisons per model. No count increase in the last
three local edges outside that comparison. This explains the cutoff, not
instruction identity; it is not a universal clock conversion.

`hyp8-w16-part7l-edge-a1/output/audit.sqlite`: ingest each tag separately
with `--rvfi-offset 0:6 --rvfi-offset unscoped:6 --window 1000 --anchors 32
--profile-step 0`. Only core 0 was released. All 27 7e events in each
recording match raw cycle/TID/PC/address; ordered context matches the raw
trace with at least 263 at/before and 29 after. The two recordings are not
54 independent events. Inspect `query.py around -r TAG -e replay.lu`.

`hyp8-w16-part7l-stq-mc-ref-rvfi50k` is **7k**, not 7l. Trace SHA-256
`3c5aabe5e354313fbc07131ec446c19fc39d1d00e39e139da5e54d1674ce8ea5`.
ROM and executable ELF bytes matched 13106 + 2947 M-mode records.
`rvfi_alucheck.py`: 8687 checked, 5 skipped, 16051 control-flow checks;
`rvfi_memcheck.py`: 2244 loads including 2 AMOs, 2051 stores, one skipped;
no mismatches. Reconstruct effective addresses and store operands from
pre-writeback registers per hart: 4296 addresses, 2054 writes including
AMOs and the MMIO byte 0x51 at 0x10000000 (`Q`), 2244 load destinations,
no mismatches. The two OpenSBI election swaps at 0x80000034 wrote 1 to
0x800400a8 and returned 0 then 1. The sibling polls `fw_base.S`'s
`_wait_for_boot_hart`; this is before HSM park, Sv39 and Linux.
Across the common 14709 positions, PC/mode/integer writes agree on 7e/j/k.
All 224 disputed 7e/j memory records decode as non-memory on 7k and have
no memory fields there. Do not use the older instruction bytes as an oracle.

## Timing and scope

`build-platform/workspace/build/sv-timing/part7l-ctrl-a1/mc8/identity.json`
records replay argv, tool and input hashes. Sorted JSON of the file hash map
(Python `json.dumps(files, sort_keys=True)`) hashes to
`1d68ea2581998c323bc4c32eddeb7760311c9f555056dc3a1c5cf382365bf91b`,
matching `hyp8-w16-part7l-stq-mc/output/source-sha256.json` after canonical
serialization. `hyp8-w16-part7k-cfg-a1` supplies MC8, scalar and SMT2 maps.
MC8: 4x2, issue 8, commit 4, IQ 8 banks x 8 physical slots, not flat 96,
LD/ST 32/16, HPDCACHE_WT, COH_FILTERED. Preserve observer bounds at TOT_CAP.

Reproduction pins (SHA-256). These are inputs to the 7l build, not a
completed binary hash. The remote pipeline first checks the 7k reference.

| Input | SHA-256 |
|---|---|
| MC8 configuration map | `33d2963a4c6a26e6c6bb18114432c0c0191503bed647fb8a3b790ba4076b1198` |
| sv-timing executable | `61eb3f42ff6cdcd50480406d9f7e8ee897c391bac7a39db8a81bf635eb929290` |
| 7l `output/command-build.json` | `3676f5c40af7a049161683440277f62f7e9dcf327a12f680251486879c9ffab9` |
| 7l `_part7l_qualify.py` | `4b8f8f5df32420c1d76a79733e395d1d0c7e71c01c08dbd9e90439065d668f8c` |
| Verilator v5.008-g6lc-clkskip `verilator_bin` | `8b390b26e29a5617c9105c3c82abd9ecb4ed2a90d9dbb73a133b38aa7f8e4346` |
| Runtime `include/verilated_funcs.h` | `1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4` |
| GCC 16.2.0-znver4 `g++` | `3c9fdb92ac9b1c7e565b2ae769af20dc83dbd6059bf703ce506e658e2c367395` |
| Corrected-map OpenWrt firmware | `f7a4f29de77cccc358f7d3ce9d9c0a4c9150af92cb4d39f3c31db5d5bb90a54b` |

IR v7, delay-v51, 5000 MHz / 20 ps / margin 0.2 = 8 FO4. `board.json`
SHA-256 `3e609586d22986c090332ea83ebb2dd0f35df5132e8e782739a21f6e49169fc3`:
653 files, no skips, 645 modules, 23995 paths, 6205 ordinary over budget
plus 224 over-budget multicycle rows, 812/956 over-budget stitch candidates,
57 stages, 40 bubbles. Run `timing/path_worklist.py` on `board.json`,
`selected.json`, `{store,verdict,dispatch_lsq}-bound.json` to retain local IDs
and caller edges. The full board has 565 task owners and 53 declarations
without local paths, including `g6lc_l3_top` (follow `i_l3_as_l2`). No waiver.

- AXI width conversion (97.85/76.27) is behind island-port or Ara defines
  absent here. Harness RVFI (93.8) is observer logic. Neither is the core limit.
- Prioritize HPDcache PE (75.85) with its caller (104.5 candidate, not STA).
  Check accepted WT stores versus write-buffer refusal and replay ownership;
  do not register ready alone. Restoring the controller's translate boundary
  recovers 257 paths. The 61.48 LSQ physical validation path needs COH_OOO.
- `mc8-delta-a1/identity.json` alongside `mc8/` pins the **20** listed
  sources that differ from the checkout. Isolated remeasurement, not the
  running model: frontend override 71.0 -> 30.0, selector 67.81 -> 34.86,
  nextline 62.3 -> 19.8. The old selector peak is in the hybrid arm, not
  the configured round-robin policy. Recheck the LSQ query's unique-live-ID
  assumption before adopting its masked OR. The harness also differs.
- `hyp8-w16-part7k-stq-a1/output/caller`: `commit_ready2_o` reuses the
  second committing TID's live matches, excluding the selected slot. This
  is valid only under the existing OoO ordered-ID check. Keep the in-order
  fallback, first split veto and staged-arrival guards. No extra state or cycle.
  Six SAT comparisons at 4/8/16 slots passed; the missing-veto control failed.
  `-stq-ready-a1` (7k) passed MC8/scalar/SMT2; `-stq-check-a1` caught
  `STQ_SECOND_SPLIT` when just that veto was removed. Nangate45 typical,
  ABC no wire, INV_X1, zero external load, (chain8-chain4)/4 = 21.3975 ps:
  810.71 -> 764.84 ps (37.89 -> 35.74 FO4). A different trial was rejected
  despite a better source estimate: 804 -> 827 ps. Neither result is sign-off.

- `hyp8-w16-part7m-pe-map-a1/output`: Nangate45 mapped synthesis and SAT
  characterization of frozen `hpdcache_ctrl_pe` (`e164cc79...`) with
  `hpdcache_pkg` (`d28b166c...`). Full PE combinational cone maps to 193 gates,
  area 206.68, delay 322.25 ps (15.06 adjusted FO4, `st1_req_is_cmo_flush_i ->
  evt_req_on_hold_o`); active MC8 WT-store cone maps to 49 gates, area 51.34,
  delay 269.36 ps (12.59 adjusted FO4, `rtab_fence_i -> req_cachedata_read_o`),
  confirming the 75.85 structural FO4 figure is dominated by monolithic
  `always_comb` program-order serialization rather than logic depth. Factored
  WT-store acceptance/RTAB/WBUF predicate matched RTL by SAT (`check.log`
  SUCCESS; `refuse_mut.log` omitting `wbuf_write_ready_i` FAIL).
- `hyp8-w16-part7m-fence-base-a1/output/reqd` and `hyp8-w16-part7m-fence-a1`:
  connected `g6lc_hpdcache_wrapper` + `commit_stage` leaf
  (`verif/tb/core/tb_g6lc_hpd_fence_hyp8.sv`, SHA-256 `ec84ed04d11489240a6dcedf0290ec84e0d044c32da4d91ce415e75fecde81f5`;
  `verif/regress/remote/hyp8/run_hpd_fence_leaf.sh`, SHA-256 `f4b8269819038a0a2ab72978161b402529b5c0a01d4341832324d23592d9adba`)
  proved on untouched `part7l` RTL that `FENCE` retired while a store waited in
  the HPDcache replay table (`HPD_RTAB_EARLY_FENCE`) and `FENCE.I` retired while
  an uncached IO store awaited `B` (`HPD_UC_EARLY_FENCE`). Explicit port-wired
  fix across `hpdcache_rtab.sv` (`0532279f...`), `hpdcache_ctrl.sv`
  (`f5d9344f...`), `hpdcache_uncached.sv` (`821d1f77...`), `hpdcache.sv`
  (`182749a4...`), `g6lc_hpdcache_wrapper.sv` (`4cd291c4...`) and comment sync
  in `g6lc_core.sv` (`9f091bbd...`) gates core-facing `wbuffer_empty_o` with
  `~rtab_store_pending & ~uc_store_pending` while keeping internal cache
  `wbuf_empty_o` unchanged and leaving read-only RTAB entries open on
  `wbuffer_empty_o` (closed only on `stores_quiet_o`).
  - `leaf-06`: private runtime wide-constant canary `failures=0`; positive
    `rtab`, `+direct` and `+uncached` PASS; `+oracle_negative` caught
    `HPD_FENCE_ORACLE_NEGATIVE`; pre-fix wrapper mutant caught
    `HPD_RTAB_EARLY_FENCE` (`rtab`, `+direct`) and `HPD_UC_EARLY_FENCE`
    (`+uncached`) on the first `%Error` line.
  - `formal-01`, `formal-05`, `formal-07`: Nangate45 mapped drain cone
    42.24 -> 157.82 ps (1.97 -> 7.38 adjusted FO4, 15 gates, within the 8-FO4
    budget); combinational drain SAT invariant PASS (idle-UC mutant FAIL);
    7-cycle sequential SAT on `hpdcache_uncached` PASS; 6-cycle sequential SAT
    on 8-entry `hpdcache_rtab` PASS (`head_q`-only mutant FAIL).
  - `lint-{mc,scalar,smt2}.log`: 0 errors, 0 latches, 73/75/76 UNOPTFLAT
    (unchanged).
  - `build-platform/workspace/build/sv-timing/part7m-fence-a1/mc8/board.json`
    (SHA-256 `038d4b2a2dc0d4bc7b24a8d3ac77c783073d7b41bd394d431acab4c32d5e6f07`):
    653 files, 0 skips, 645 modules, 24001 paths, 6277 opportunities (unchanged),
    956 cross-module paths (unchanged); all new status paths measure 4.00..6.85
    structural FO4 and no module peak or stitch peak increased.

## Part7n `< 20 FO4` active execution-path structural closure

Starting from the current `hyp_redesign_core_8fo4` + `hyp_redesign_corev_apu_8fo4`
MC8 checkout baseline (`build-platform/workspace/build/sv-timing/part7n-checkout-base/mc8/board.json`,
SHA-256 `fd14b657c13e4bc2e1566602cfe274550c12cd04c7dce19ccd7ccafb5d3cc82a`),
**104** modules with ordinary paths `>= 20.0 FO4` were structurally redesigned
below `20.0 FO4` using latency-neutral `ALGORITHMS-EXPERTS.md` transforms
(`A38` independent-LHS / unpacked per-field register ownership, `A118`
late-arrival `PushSelect` / early flop-comparator precompute, `A122` direct
one-hot bit-column OR gathers eliminating binary encode-decode round-trips and
wide dynamic struct indexing, `A136` hierarchical `4x4` group-first/last
selection and thermometer shift recurrences, and `A146` byte-sliced wide muxes
with `<= 4`-load fanout trees). Concurrent `corev_apu/apu/` and Storamic edits
remain untouched and excluded from the MC8 board.

- **Re-measured 653-file whole-MC8 board:**
  `build-platform/workspace/build/sv-timing/part7n-mc8-a1/mc8/board.json`
  (SHA-256 `ef49eb8ae018016819e0836ecf5352e3fbb0a490ade0077dabace91c0a0684c7`;
  `timing/path_worklist.py` verified, `0` skipped files, `645` modules,
  `23,075` paths, `563` worklist tasks):
  - Active SoC ordinary paths `>= 20.0 FO4` dropped from **1,206 -> 109**
    (**-91.0%**), and active paths `> 8.0 FO4` dropped from **3,784 -> 2,357**.
  - **Every first-party `core/` execution-pipeline, frontend, decode, rename,
    dispatch, IQ, PRF, ROB, LSU, store-buffer, HPDcache, MMU/TLB/PTW, commit,
    CSR, ALU, multiplier, Zfa, FMA, cast, and AES module is now strictly
    `< 20.0 FO4` (`0` remaining)**, as are **`g6lc_cluster`, `g6lc_coherence_hub`,
    `g6lc_cmo_engine`, `g6lc_l2_top`, `g6lc_l2_tag`, `g6lc_l2_data`, `g6lc_l2_pf`,
    `g6lc_server_prefetcher`, `g6lc_axi_write_combiner`, `axi2mem`,
    `g6lc_axi2mem_reg`, `g6lc_axi2apb_reg`, `rv_plic_target`,
    `g6lc_ai_dram_backend`, `g6lc_net_native_regs`, and `g6lc_net_xgmii_rx`**.
  - The only remaining `>= 20.0 FO4` entries on the 653-file SoC flist are
    non-core/peripheral or inactive-arm blocks: JTAG debug (`dm_mem`,
    `debug_rom`, `dm_csrs`, `dmi_jtag*`, and `g6lc_soc_top.i_dm_axi_master`
    `axi_adapter`), APB UART/timer (`slib_fifo`, `uart_*`, `apb_*`),
    `axi_err_slv` (`axi_atop_filter`), RV32-only `pa_fpu_dp`, and uncore
    Ethernet PCS/MAC (`g6lc_net_*`).
  - **Cross-module stitch accounting (`sv-timing-core/src/lower.rs:247-292`):**
    `cross_module_paths` (`port_bridged` / `series_upper_bound`) sums each
    module's worst path (`worst[child] + worst[parent]`, including
    `multi_cycle = true` observer/RVFI paths and internal `regtoreg` cones not
    connected to the port) rather than tracing combinational `regtoout ->
    intoreg` nets across ports; treat those rows as conservative upper-bound
    candidates rather than true cross-boundary paths. Major stitch candidates
    fell sharply:
    - `hpdcache_ctrl <-> hpdcache_ctrl_pe`: **104.50 -> 27.50 FO4** (**-77.00**)
    - `hpdcache_miss_handler <-> hpdcache_mshr`: **94.30 -> 22.40 FO4** (**-71.90**)
    - `hpdcache_mshr <-> hpdcache_regbank_wbyteenable_1rw`: **65.15 -> 15.10 FO4** (**-50.05**)
    - `g6lc_ai_dram_backend <-> axi2mem`: **66.45 -> 24.30 FO4** (**-42.15**)
    - `fpu_wrap <-> g6lc_fp_zfa`: **64.50 -> 27.80 FO4** (**-36.70**)
    - `alu <-> alu_shift_hi`: **45.90 -> 17.37 FO4** (**-28.53**)
    - `g6lc_cluster <-> g6lc_axi_write_combiner`: **50.40 -> 22.59 FO4** (**-27.81**)
    - `g6lc_fp_zfa <-> g6lc_fp_zfa_round`: **43.70 -> 18.30 FO4** (**-25.40**)
  - **Representative module peak reductions (`base -> part7n`, `gt20 = 0` on all):**
    `hpdcache_ctrl_pe` `75.85 -> 12.50`, `hpdcache_mshr` `56.55 -> 15.95`,
    `g6lc_thread_select` `34.86 -> 17.76`, `g6lc_coherence_hub` `34.85 -> 19.45`,
    `g6lc_l2_top` `34.85 -> 17.87`, `issue_read_operands` `34.60 -> 18.35`,
    `load_unit` `34.52 -> 19.75`, `g6lc_fe_override` `34.50 -> 17.50`,
    `g6lc_axi_write_combiner` `34.40 -> 19.65`, `instr_queue` `34.27 -> 18.05`,
    `fpu_wrap` `34.05 -> 13.50`, `fpnew_fma_multi` `33.35 -> 19.70`,
    `g6lc_loop_buffer` `33.30 -> 19.95`, `g6lc_iq_arb` `33.26 -> 18.55`,
    `g6lc_decode_s3` `32.82 -> 14.80`, `g6lc_icache` `32.60 -> 19.80`,
    `axi2mem` `32.55 -> 14.00`, `g6lc_hpdcache_if_adapter` `32.30 -> 17.50`,
    `g6lc_lsq_verdict` `31.94 -> 11.50`, `stb_commit` `31.70 -> 19.40`,
    `hpdcache_cmo` `31.55 -> 12.20`, `g6lc_fp_zfa` `31.55 -> 18.77`,
    `g6lc_ooo_dispatch` `31.47 -> 18.89`, `g6lc_rename_recover` `31.25 -> 18.20`,
    `rv_plic_target` `31.00 -> 15.07`, `g6lc_iq` `30.40 -> 18.26`,
    `sb_lifecycle` `30.38 -> 18.74`, `lsu_bypass` `30.27 -> 17.50`,
    `compressed_decoder` `30.00 -> 13.40`, `g6lc_iq_bank` `29.97 -> 19.82`,
    `g6lc_lsq_release` `29.50 -> 8.00`, `aes` `29.50 -> 17.35`,
    `sb_head` `29.27 -> 10.57`, `g6lc_lsq` `29.07 -> 16.36`,
    `perf_counters` `28.87 -> 8.37`, `g6lc_ifetch_pf` `28.85 -> 19.15`,
    `g6lc_l2_pf` `28.85 -> 18.00`, `csr_regfile` `28.65 -> 19.00`,
    `branch_unit` `28.30 -> 8.00`, `store_unit` `28.30 -> 18.20`,
    `multiplier` `28.25 -> 17.00`, `g6lc_bp_ckpt` `28.25 -> 13.95`,
    `hpdcache_wbuf` `28.25 -> 17.35`, `csr_buffer` `28.20 -> 18.25`,
    `g6lc_net_xgmii_rx` `28.20 -> 18.10`, `g6lc_lu_result` `27.90 -> 7.00`,
    `g6lc_lsq_slot` `27.90 -> 19.27`, `g6lc_ptw` `27.70 -> 17.75`,
    `g6lc_l2_tag` `27.62 -> 18.60`, `g6lc_shared_tlb` `27.50 -> 19.75`,
    `g6lc_tlb` `27.36 -> 14.55`, `g6lc_issue_barrier` `27.36 -> 19.36`,
    `g6lc_mmu` `27.00 -> 19.50`, `g6lc_l2_data` `27.00 -> 10.00`,
    `alu` `26.90 -> 18.84`, `g6lc_core` `26.50 -> 12.36`,
    `fpnew_cast_multi` `26.40 -> 19.50`, `ex_stage` `26.35 -> 19.55`,
    `stb_fwd` `25.65 -> 19.00`, `g6lc_cluster` `25.15 -> 12.74`,
    `instr_realign` `25.12 -> 16.35`, `commit_stage` `24.50 -> 16.20`,
    `g6lc_rob` `24.41 -> 19.72`, `g6lc_axi2mem_reg` `24.30 -> 11.40`,
    `g6lc_ptw_leg_decode` `24.00 -> 11.60`, `alu_shift_hi` `23.50 -> 7.50`,
    `g6lc_axi2apb_reg` `23.50 -> 12.50`, `store_buffer` `23.37 -> 19.87`,
    `tag_cmp` `23.37 -> 8.00`.
- **Integration lint, formal SAT equivalence, and leaf/mutation verification
  (`/opt/testharness/runs/hyp8-w16-part7n-{b1,b2,all}-verify/output`):**
  - Full-SoC Verilator integration lint (`--lint-only --assert -Werror-LATCH`):
    - `mc` (`Flist.hyp8_mc_sim`): **0 errors, 0 latches, 0 UNOPTFLAT** (reduced
      from `73..75` UNOPTFLAT warnings in baseline).
    - `scalar` (`Flist.hyp8_sim`): **0 errors, 0 latches, 57 UNOPTFLAT** (down
      from `75..77`).
    - `smt2` (`Flist.hyp8_sim -DG6LC_HYP8_SMT2`): **0 errors, 0 latches, 54
      UNOPTFLAT** (down from `76..78`).
  - Yosys `read_slang` formal equivalence proofs (`HEAD` gold vs transformed
    gate, `SUCCESS` / `Equivalence successfully proven!`): `hpdcache_ctrl_pe`
    (`pe_wt_ll`, `pe_wtwb_ecc_scr`, `pe_wb_noll`, `pe_wtwb_noll_ecc`),
    `hpdcache_amo` (`$onehot0(op_i)`), `hpdcache_data_downsize` (seq),
    `hpdcache_data_upsize` (seq), `hpdcache_mshr` (`s1w8`, `s4w2`),
    `extract_transfer_size`, `tag_cmp` (`548/548` cells), `g6lc_rrip_repl`,
    `g6lc_ifetch_pf`, `g6lc_lu_result`, `stb_insert` (seq), `alu_shift_hi`
    (exhaustive 64-bit), `compressed_decoder` (exhaustive `2^32` instruction
    encodings), and `csr_read` (exhaustive 64-bit CSR ops).
  - Directed leaf & mutation suites on `ovh_calltorch` against the transformed
    RTL: `run_hpd_fence_leaf.sh` (`PASS`), `run_stq_zicclsm_leaf.sh` (`PASS`),
    `run_zicclsm_leaf.sh` (`PASS`), and `run_icache_atrans_leaf.sh` (`PASS`,
    `2.0 cy/win` positive + `3.0 cy/win` late-atrans mutation caught).
  - Host suites: `build-platform` `tsc --noEmit` + `bun test` (`305 pass, 1
    skip, 0 fail`), `tracedb/test_ingest.py` (`RC=0`).
  - **Qualification boundary:** these structural `< 20 FO4` rewrites are
    verified by `sv-timing`, `mc`/`scalar`/`smt2` lint, leaf/mutation tests,
    and leaf SAT miters, not yet by a full `part7n` MC8 OpenWrt boot build or
    mapped physical STA.

## Part7o Storamic & Uncore Peripheral (`net`/`pcie`/`usb`/`can`/`hdmi`/`dp`) `< 20 FO4` Closure

Following full synthesis of `sv-timing/ALGORITHMS-EXPERTS.md`, domain-adapted
structural, algebraic, parallel-timing, and protocol-pipelined transforms were
applied across **50** RTL modules in `hyp_redesign_storamic_8fo4` (14 modules)
and `hyp_redesign_corev_apu_8fo4` (5 SoC-attached Storamic modules + 31 uncore
peripheral modules across `net`, `pcie`, `usb`, `can`, and `hdmi`), closing
**all eight subsystem groups (`169` synthesizable files) to `0` paths
`>= 20.0 FO4` (`126 -> 0`, `-100%`)**:

- **Subsystem `sv-timing` boards (`5000 MHz / 20 ps / margin 0.2 => B = 8.0 FO4`,
  `0` skipped files, `build-platform/workspace/build/sv-timing/periph-8fo4-base/*_now/board.json`):**
  - `storamic_standalone`: `max 27.82 -> 19.30 FO4`, `>= 20: 86 -> 0`,
    `> 12: 230 -> 93`, `> 8: 326 -> 197` (SHA-256
    `a9ef993116863f6a0d0f81bb6cae0bfe6ad8a2e62eb98142cd609922be6f7b1b`)
  - `storamic_apu`: `max 23.56 -> 17.70 FO4`, `>= 20: 10 -> 0`, `> 12: 7`,
    `> 8: 27` (SHA-256
    `a3b11c2b1e3cb0e7bd239be3246d70076f43ca96cafd7dd55a8c8b1cfa73709d`)
  - `net`: `max 25.50 -> 19.10 FO4`, `>= 20: 30 -> 0`, `> 12: 132 -> 73`,
    `> 8: 189 -> 119` (SHA-256
    `559854ca8be0fbeb13043fe51b59a626630c7aa6ccf6f343605cc320837f28c0`)
  - `pcie`: `max 18.30 -> 12.50 FO4`, `>= 20: 0`, `> 12: 9 -> 2`, `> 8: 25 -> 19`
    (SHA-256 `11f4a319f8a6361a3c87a216b449f8fe6b3c53df1d89fb871f8d8be9b4d63f24`)
  - `usb`: `max 15.80 -> 12.00 FO4`, `>= 20: 0`, `> 12: 3 -> 0`, `> 8: 32 -> 29`
    (SHA-256 `b9d4553fe379b40fee34011a1663aa2217f6bc81186fa9c87984e7424ad09b94`)
  - `can`: `max 18.85 -> 16.55 FO4`, `>= 20: 0`, `> 12: 9 -> 7`, `> 8: 21 -> 24`
    (SHA-256 `063d0827d409cc2eaa73e02a5735ad44beba99f44579be40d919fe067dd2596e`)
  - `hdmi`: `max 17.70 -> 13.30 FO4`, `>= 20: 0`, `> 12: 4 -> 2`, `> 8: 9 -> 7`
    (SHA-256 `ab79ba4a077b31cc9f4bec9f51211cfd7266a6ac0a5aedd99380382733aff4bf`)
  - `dp`: `max 7.90 FO4`, `>= 20: 0`, `> 8: 0` (SHA-256
    `5f9a842f53785533f7618d64bf59339278f1fb976cdd0f5b4ad0f165f1fb6e18`)
- **Updated 653-file whole-MC8 board (with `corev_apu/{net,pcie,usb,can,hdmi}`
  updates, keeping frozen Storamic control untouched on the MC8 comparison):**
  `build-platform/workspace/build/sv-timing/part7o-mc8-periph/mc8/board.json`
  (SHA-256 `8d0d76d652da418bab38b3c72e0290100e2fa4492c568b946eb04812c6dabc4d`;
  `0` skipped files, `645` modules, `23,140` paths, `956` stitches): active
  `>= 20 FO4` module count dropped further from **176 -> 72 (`part7n`) -> 59
  (`part7o`)**, eliminating all remaining `g6lc_net_*` uncore modules from the
  `>= 20 FO4` set (with `pcs64_gearbox_rx` `25.50 -> 8.00`,
  `pcs64_gearbox_tx` `22.56 -> 7.77`, `crc32x8` `15.80 -> 8.00`,
  `pma16_serial_medium` `21.80 -> <= 8.00`, `frame_mux` `21.70 -> <= 8.00`,
  `rx_fork` `21.40 -> <= 8.00`, `virtio_switch{,64}` `17.67 -> <= 8.00`, and
  `loopback` `14.40 -> <= 8.00` closing all the way within the `8.0 FO4`
  budget).
- **Simulation, formal equivalence, and full-SoC lint verification:**
  - **83 / 83** Icarus subsystem simulation suites (`net` `55/55`, `pcie` `8/8`,
    `usb` `15/15`, `can` `5/5`) — **PASS**.
  - **27 / 27** strict Verilator (`-Werror-LATCH -Werror-UNOPTFLAT`) simulation
    + `+oracle_negative` mutant-rejection suites (`sto-proto-three`,
    `sto-map-three`, `sto-map-wide`, `sto-map-rt`, `sto-discovery`, `sto-regs`,
    `sto-quiesce`, `sto-store-guard`, `sto-dstore-rsp0/4`, `sto-ckpt-service`,
    `sto-ckpt-ctrl-rsp0`, `sto-ckpt-media-rsp0`, `sto-ckpt-endpoint`,
    `sto-ctrl-bridge`, `sto-ctrl-stall`, `sto-vdma`, `sto-vdma-inval`,
    `sto-virtio-mmio`, `sto-virtio-ring`, `sto-virtio-blk`, `sto-virtio-dev`,
    `hdmi-display-top`, `dp-tx`, `usb-pcie-attach`, `net-txq64-vlt`,
    `net-rxq-vlt`) — **PASS**.
  - **20 / 20** formal equivalence proofs (`19` Yosys `read_slang` SAT /
    structural equivalence proofs: `net_frame_mux_seq`, `net_inval_join_seq`,
    `net_mem_arb_seq`, `net_virtio_sw_comb`, `net_virtio_sw64_comb`,
    `pcie_axi_window_seq`, `pcie_tlp_tx_seq`, `pcie_rc_seq`,
    `pcie_cpl_mgmt_seq`, `usbd_regs_seq`, `usb_subsystem_equiv`, `can_err_seq`,
    `can_tx_seq`, `sto_axi_req_chk_comb`, `sto_store_guard_seq`,
    `sto_ckpt_io_seq`, `sto_ckpt_svc_seq`, `sto_ckpt_ctrl_seq`,
    `sto_virtio_mmio_seq` + exhaustive `6,208`-vector `GF(2)^96` affine-basis
    proof of `g6lc_net_crc32x8` covering all `2^102` combinations) — **PASS**.
  - **Full-SoC Verilator integration lint (`ovh_calltorch:/opt/testharness/runs/hyp8-w16-part7o-periph-verify/output`,
    `--lint-only --assert -Werror-LATCH`):** `mc` `0` errors / `0` latches /
    `0` `UNOPTFLAT`; `scalar` `0` errors / `0` latches / `57` `UNOPTFLAT`;
    `smt2` `0` errors / `0` latches / `54` `UNOPTFLAT`.
  - **`build-platform`:** `bunx tsc --noEmit` + `bun test` (`305 pass, 1 skip,
    0 fail`).

## Live progression and staged part7m qualification

- `hyp8-w16-part7k-sb64-iq-mc-owrt2m`: isolated `tracedb-audit-01.sqlite`
  confirms all eight `(core, hart)` pairs retiring (0 assertions), with C0H0
  reaching 235803 @ 800k, 266992 @ 900k, 297462 @ 1.0M, 329911 @ 1.1M,
  364290 @ 1.2M and 399164 @ 1.3M (+2.59% vs `part7j` 389080 @ 1.3M).
- `hyp8-w16-part7c-mc-owrt`: 41.2M cycles, 24558057 C0H0 retirements in Linux
  virtual execution, 0 assertions.
- `hyp8-w16-part7l-stq-mc`: PGO phase-2 final compile/link active; queued
  probes + 50k RVFI + 2M + 400M corrected-map OpenWrt follow automatically.
- `hyp8-w16-part7m-fence-mc`: frozen and queued behind `part7l-stq-mc`
  (`_part7m_qualify.py` SHA-256 `18e6cda654c5c2986008a5c67d6de1d29e3ce307d88c0b10f9bd01b8944aeae0`,
  `output/command-build.json` SHA-256 `7a991d5d0e4ae512dce912f56e9c7c5b8c40cf1e6c1cf76cb3829fd56014a8b1`,
  `output/source-sha256.json` SHA-256 `88f8011cce5a274c0956ad76729652aeb1277fc35afb63ef4ba1f00530109a10`,
  private Verilator runtime canary `failures=0`).

## Open gates

`hyp8-w16-part7l-obs-a1` and `hyp8-w16-part7m-fence-a1` integration lint: zero
errors/latches on MC8, scalar and SMT2, respectively 73/75/76 UNOPTFLAT
warnings. Not clean STA, and the whole-core 8-FO4 objective remains open.
Require 7k 2M completion, then 7l and 7m builds, directed probes, independent
50k checks and matching traces, and 2M runs with unchanged firmware. Only then
qualify `hyp8-w16-part7l-fw-mc8-a1` (six local thread-name digits changed) in
the 400M run. Require the actual UART shell milestone, Linux eight-hart topology,
wakeup/IPI, traps/returns, translated memory and coherency evidence. The
full aggregate, compliance, physical timing, DFT and power gates remain open.
This campaign does not qualify optional APU or Storamic configurations.
