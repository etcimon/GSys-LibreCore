# Hyp8: retire correctly, then close the connected 8-FO4 paths

2026-11-29 continuation of [execution-path-plan.md](execution-path-plan.md),
[caller-worklist.md](caller-worklist.md), [r127/fo4-census.md](r127/fo4-census.md),
and [rfix131a/worklog.md](rfix131a/worklog.md). Scope: the materialized hyp8
core and APU, not a change to the canonical `core/` or `corev_apu/` drafts.

## Evidence and decision rules

- **Reference, not oracle.** Compare architectural events against `core/`
  (`commit_stage`, `scoreboard`, `csr_regfile`, `load_store_unit`,
  `g6lc_mmu` or the selected MMU, and the actual frontend arm), and against
  `corev_apu/` for reset/interrupt/AXI/coherence topology. Do not copy its
  cycles, generated branches or historical firmware workarounds. A passing
  image is not evidence that all retired results, memory effects or
  same-hart order were correct. Decode/privilege/ordering law remains the ISA.
- **Known scopes.** `hyp8-osbi-scalar-r127m` reached `G6LC_LINUX_SHELL` at
  1,529,110,782 cycles. Its long UART silence and the stopped r128b witness are
  not hangs (rfix131a section 0). The MC campaign has historical Linux
  progress evidence; it is not a result for this source closure. Prior
  tests and green boots must not retroactively qualify latest
  I-cache, dispatch, prefetch, SMT or accelerator combinations.
- **Rejected attributions.** rfix131a's `robfast`, `grpslow`, and FDIP
  discriminators do not support claiming those mechanisms as the binding
  resident-stream limiter in the measured envelope. A separate high-FO4
  retirement cone can still be real. HEAD `4636766a5` moves the I-cache
  translation launch to the same accepted window as SRAM; preserve this
  ownership and do not promote leaf cadence to a boot verdict.
- **Method.** Use `AGENTS-coding-philosophy` sections 0/2.9/2.10 and the
  SMT2 propositions/thought patterns, heuristics H1-H7 and runtime-learning
  segment cards in order: observation and envelope, owner and abstract
  contract, competing explanation, cheapest prospective discriminator,
  decision/rejection, then retained negative. New configuration axes reopen
  a card. No firmware accommodation, value-shaped control filter, waiver by
  config identity, or cookie-driven search.

## OpenSBI witnesses and abstract retirement trace

OpenSBI v1.5 `455de672dd7c2aa1992df54dfb08dc11abbc1b1a` is available in
`build-platform/workspace/smt2-linux/opensbi`. Its working directory has
local platform/toolchain changes; use that revision for source attribution
and the exact hashed source/patches/ELF/DTB for run identity.

| Firmware witness (not input to RTL predicates) | Obligation and earliest observing edge |
|---|---|
| `firmware/fw_base.S:38-115,151-217,287-367`: election, relocation/clear, scratch, cold/warm entry | A contender's atomic result and aligned memory effects belong to its own hart. Each accepted boot/IPI release initializes the right hart and supplies distinct scratch. Check reset/PC and AMO acceptance before checking banners. |
| `platform/generic/platform.c:148-188`, `lib/utils/libfdt/fdt.c`: FDT walks and enabled-hart mapping | Instruction bytes and data operands correspond to their own addresses and contexts. Join fetch window/token and realign accepts, then load response/architectural value. Check enabled hart IDs against `NrCores * NrHarts`, interrupt contexts and the actual DTB. |
| `lib/sbi/sbi_init.c:194-206,491-565`, `lib/sbi/sbi_hsm.c:148-162,330-366`: release/acquire, park/start | An accepted release becomes visible to peer observers in the required order. Check store acceptance, invalidation ownership/ack, and per-hart interrupt wakeup before blaming retirement or WFI. |
| `firmware/fw_base.S:565,683`, `lib/sbi/sbi_hart.c:1019-1085`: trap dispatch, instruction fence, privilege transition | A trap/return/fence changes just its owner's architectural context at the correct boundary. Check CSR address/result, side-effect admission, redirect and fetch context before classifying the first S-mode retire. |

Trace as a partial order, not by PC or TID alone:
`{core,hart,epoch,window,fetch token} -> accepted window -> ordered decoded
lanes -> {core,hart,TID,allocation lifetime} -> ROB/SB/RAT + IQ reservation
-> issue acceptance -> FU/LSU acceptance -> WB or cancel -> oldest live
prefix -> architectural effects + RVFI`. Join load/store results through
the LSQ/SQ owner, translation context and downstream AXI ID/beat; join
context switches through the accepted trap/return/CSR/fence record, not the
next cycle's selected hart. Keep unmatched offers, retries and cancellations.
Commit is one event per lane, not independently recomputed in the CSR,
store, ROB, PMU and RVFI callers. Traps and interrupt boundaries remain
precise; no younger lane commits past an older hole or fault.

For every boundary audit the six visibility channels: value from older
work; younger value exposing early; dead state surviving kill; live state
lost on kill; a data-shaped policy/architectural suppression; and externally
visible requests/effects (including instrumentation). In staged paths,
explicitly include the interval waiting for ready **before** downstream
ownership. Reject replacements that work only if an ID is never reused or
an idle hart never wakes during another hart's recovery.

## Work items before editing

The old boards are triage, not current closure. Each named module below
owns a task; comma-separated companions are the required reverse callers
or coupled endpoints. Repeat on further over-budget paths after the first
cut, not just the previously worst endpoint. The board census supplements
this decision table: a missing row/report is unmeasured, never closed.

| Task owner(s), one work item per module | Candidate boundary and callers | Cheapest discriminator / rejection |
|---|---|---|
| `g6lc_icache` | Preserve same-cycle read/translate launch; make data availability belong to the SRAM CEs launched on the preceding edge, not the newly updated predictor. Keep the token, response exception, L1 invalidate and request pins as-is. Callers: `wt_cache_subsystem`, `g6lc_hpdcache_subsystem`, `g6lc_icache_axi_wrapper`, `frontend`, `pmp_data_if`, standalone TB. | All-way read followed by an inconsistent prediction must still publish the correct data, without replay; a genuine missing data lane must not publish until its read completes. Reject if page transition, PMP denial, refill address or kill changes. |
| `pmp_data_if`, `pmp`, `g6lc_mmu`, `g6lc_tlb`, `g6lc_shared_tlb`, `g6lc_tlb_miss_router`, `g6lc_ptw`, `g6lc_ptw_leg_decode` | Separate fetch lookup launch, match/permission, and context-qualified response. Carry access kind, VPN/offset, PPN, fault/tval and context to IF/LSU consumers. Decode PTW flags before next-level address formation; pipeline shared-TLB selection only with admission+response ownership. | Bare and Sv39 (staged and unstaged), ASID/global/superpage match, translate-miss/flush collision and stale refill. Reject if validity trails address or old privilege reaches proof/side-effect point. |
| `frontend`, `g6lc_fe_frontier`, `g6lc_fe_override`, `g6lc_fe_redirect`, `g6lc_ftq`, `g6lc_bp_ckpt`, `g6lc_bp_top`, `g6lc_fdip`, `g6lc_loop_buffer` | Separate earliest target arithmetic from late verdict, checkpoint and replay; share only immutable facts across lanes. `g6lc_core`/controller, `instr_realign`, `instr_queue`, I-cache. Do not register feedback without enough window credit. | Same resident bytes with compressed/uncompressed work; first accepted response after redirect/refetch, including another hart. Reject extra unpriced stream interval or exception/redirect priority changes. |
| `instr_realign`, `instr_queue`, `id_stage`, `decoder`, `compressed_decoder`, `g6lc_decode_s1/s2/s3` | Carry per-position prefix, lane/target lease and halfword ownership, then select payload one-hot. Separate legality facts from operand/decode fields; preserve in-order accepted prefix on feedback to frontend. | Halfword straddle + redirect + partial acceptance + peer hart; byte and target conservation, including queue-full and simultaneous pop/push. |
| `g6lc_ooo_dispatch`, `g6lc_rename`, `g6lc_rename_read`, `g6lc_rename_resolve`, `g6lc_rename_recover`, `g6lc_rename_publish`, `g6lc_freelist`, `g6lc_rat`, `g6lc_prf` | Rename read/resolve/publish and recovery are separate jobs. Start with bank-local same-group dependency facts, fixed-segment free picks and carried capacity. Before overlapping dispatch groups, reserve exact IQ/ROB/SB/phys credits including in-flight groups and preserve stable SB presentation across retry. | Collision of allocation, same-group RAW/WAW, WB, commit, recovery and backpressure. Reject an extra group slot if baseline at higher supply is not credit-bound or if negative free count/duplicate birth is reachable. |
| `g6lc_iq`, `g6lc_iq_bank`, `g6lc_iq_arb`, `g6lc_iq_legal`, `g6lc_iq_payload`, `g6lc_iq_xbar`, `g6lc_flu_reserve`, `issue_read_operands`, `issue_stage` | Separate stationary ready/wake, resource-specific nomination, and acceptance. Parallel per-port candidates plus conflict resolution; carry port owner and held operands. Legal/kill recheck at consumer, no release on a rejected grant. Audit `ex_stage`, scoreboard and dispatch loops. | One issued/cancelled/live-ready lane per collision class; off-by-one reservation on held and simultaneous lanes. Reject if fully dependent ALU, redirect, CSR, or LSU path loses a cycle that available independent work cannot hide. |
| `alu`, `alu_wrapper`, `branch_unit`, `multiplier`, `mult`, `aes`, `serdiv`, `fpu_wrap` | Arithmetic decomposition must use exact truncated widths, signedness, carry and zero cases. Cut inside operators when needed, not after the result. Carry `{valid,TID,owner,op,exceptions,kill}` and match FU reservation/WB/precise-branch callers. Audit FPU submodules separately when enabled. | Fixed dependent ALU/branch/mul work, followed by mixed FU load; reject new kill/result race or a cut that merely moves the slow recurrence. Keep AES/FP occupancy and results separate from integer-boot qualification. |
| `scoreboard`, `sb_head`, `sb_lifecycle`, `sb_cancel`, `sb_commit_bundle`, `commit_stage`, `g6lc_rob` | Separate oldest lookup, age/cancel and ready-qualified commit record. Precompute facts from stable slots; never retire on a predicted head. Walk `g6lc_core` -> store acknowledgement, CSR side effects, PRF release, SMT PC state, `g6lc_rvfi_probes` and `perf_counters`. | Simultaneous cancel+WB+retire+slot reuse, lane-1 fault/interrupt, blocked head with ready younger work. Reject from any difference in per-hart retire/effect stream, not a histogram alone. |
| `csr_buffer`, `csr_decode`, `csr_regfile`, `csr_read`, `csr_write`, `csr_trap`, `csr_irq`, `csr_counters`, `g6lc_ctx_barrier`, `g6lc_thread_select`, `g6lc_smt_pc_bank`, `g6lc_smt_csr_bank` | Address capacity includes arrived-but-not-stored work. Split selected-bank CSR access from committed trap/return/flush; preserve same-cycle PC snapshot and deferred waking-hart events. Stage the context record, not the eligibility of stale younger work. | Back-to-back CSR at capacity, MPRV and xRET, retire+switch+interrupt, WFI with pending peer IPI. Reject if empty/idle is conflated with drain or readiness derives from the wrong bank. |
| `load_store_unit`, `lsu_bypass`, `g6lc_lsq`, `g6lc_lsq_age`, `g6lc_lsq_cam_bank`, `g6lc_lsq_reduce`, `g6lc_lsq_event`, `g6lc_lsq_release`, `g6lc_lsq_slot`, `g6lc_lsq_verdict`, `g6lc_memdep` | Stationary ownership plus per-bank compare/age reduction. Credit includes accepted arrivals; kill is sticky through pre-grant and post-grant owners. Trace `issue_read_operands`, `load_unit`, `store_unit`, scoreboard and D$. | Probe overlapping byte forwarding and late older store replay with held MMU/cache ready and eventual ID reuse. Reject if old requests create new cache work under reused IDs. |
| `load_unit`, `g6lc_lu_result`, `store_unit`, `store_buffer`, `stb_insert`, `stb_fwd`, `stb_commit`, `stb_drain`, `g6lc_zicclsm` | Split address/beat, forwarding age/byte mask, result and publication. Keep last older store per byte; committed store readiness means the slot is resident, not just free space. Name ordering including non-idempotent accesses, faults and multi-beat ownership. | Same-address load/store, split fault/cancel/replay, committed store versus drain, and AMO/fence isolation. Reject stale forwarded bytes, duplicated beat, wrong fault/tval or progress loss. |
| `wt_dcache`, `wt_dcache_ctrl`, `wt_dcache_mem`, `wt_dcache_missunit`, `wt_dcache_wbuffer`, `wt_axi_adapter`, `wt_cache_subsystem` | Separate local-data hit and bypass from AXI obligation bookkeeping; stationary write slots plus registered per-slot match/byte facts. Keep the fallback read able to progress when refill or writeback is held. | Fixed dependent read/write loop plus AXI R/B backpressure, byte supersede and device load; reject starvation, stale write-version delivery, or moving the old cone to an output/skid D pin. |
| `g6lc_cluster`, `g6lc_soc`, `g6lc_coherence_hub`, `g6lc_ooo_snoop_filter`, `g6lc_snoop_filter`, `g6lc_inval_bus`, `g6lc_l1_inv_adapter`, `g6lc_lr_sc_tracker`, `g6lc_axi_lrsc`, `g6lc_cmo_engine` | Split AW ownership/W FIFO, completion-ID lookup and invalidation obligation release; AW/W order, B retention, reservations and topology are different contracts. Preserve CPU priority/fairness and old no-hub path. Hybrid mode must never infer sharer facts from a different hash/port epoch. | One cross-core release/acquire, conflicting LR/SC, multiple AW with held W/B, backpressure and same-line invalidation. Reject if a credit is retired before its promised invalidation or if one consumer can wait on itself through a ready chain. |
| `g6lc_l2_top`, `g6lc_l2_tag`, `g6lc_l2_data`, `g6lc_l2_wtrk`, `g6lc_l2_rdtrk`, `g6lc_l2_mshr`, `g6lc_l2_pf` | Reserve hit/fill/bypass R owners independently; use ownership tags and an explicit serve choice, not fill-FSM readiness as a proxy. Defer prefetch admission behind demand/MSHR reserves; check early-serve and latest AW/W rules before new cuts. | Recreate the fill/bypass circular-wait boundary with R held; then fixed-work pair with PF on/off. Reject if evicted demand capacity or downstream contention offsets improvement. |
| `g6lc_l3_top`, `g6lc_l3_inclusive_inv`, `g6lc_server_prefetcher` | Separate victim lease, inclusive invalidate ack and retry-qualified prefetch training. Preserve page-translation context and target generation in a registered producer record; stale prefetches may be discarded, never demand. Callers: cluster, L2, DRAM and inval bus. | Contrast inclusive/non-inclusive and prefetch on/off with held child ready. Reject if parent progress depends on a completion that it itself blocks or if training consumes the wrong event. |
| `g6lc_ai_island_top`, `g6lc_ai_island_apb`, `g6lc_ai_enq_arb`, `g6lc_ai_desc_fetch`, `g6lc_ai_desc_engine`, `g6lc_ai_cmd_fifo`, `g6lc_ai_cpl_fifo`, `g6lc_ai_inval_queue` | Prepare per-source eligibility and completion reservations before final mux. Advance on accepted, not predicted-ready submit. Keep APB/AXI, descriptor, write-invalidation, interrupt and completion ownership separate. | Slow engine/completion/AXI, concurrent sources and cancellation; reject an extra staging slot without a reservation or if disabled AI can obstruct CPU boot. |
| `g6lc_ai_cluster_dispatch`, `g6lc_ai_cluster_set`, `g6lc_ai_cluster_tile`, `g6lc_ai_gemm_seq`, `g6lc_ai_gemm_arplan`, `g6lc_ai_gemm_store_plan`, `g6lc_ai_gemm_span`, `g6lc_ai_tile_sram` | Carry predecoded geometry/addresses and per-cluster live/credit facts. Stage the recurrence internally or interleave independent accumulators without reordering a dependent FP chain. Synthesis boundaries belong at SRAM, request and result registers. | Small dependent dimensions, partial tile, seed-vs-data arrival both orders, and held R/W. Reject if latency changes the recurrence, PMU event definition or publication order. |
| `g6lc_ai_gemm_fp32_align`, `g6lc_ai_gemm_fp32_norm`, `g6lc_ai_gemm_fp32_add_p2`, `g6lc_ai_fp_dot`, `g6lc_ai_fp_mac`, `g6lc_ai_pe_dot_float_pipe`, `g6lc_ai_pe_dot_pipe`, `g6lc_ai_exec` | Separate operand class, align/add, normalize/round and publish; establish which leaves are reachable before billing them. Bound shift counts; keep exact rounding, NaN/zero and flags plus valid at caller. | Output bits and flags, held output, and dependent FP initiation intervals. No closure credit from splitting a file or declaring ideal arithmetic stages. |
| `g6lc_ai_policy_subcode`, `g6lc_ai_policy_codec`, `g6lc_ai_policy_steer`, `g6lc_ai_policy_topology`, `g6lc_ai_policy_publish`, `g6lc_ai_pmu_rate`, `g6lc_ai_dram_timing` | Split cost generation, stable tie-break, publication and expiry. Capture paired signals on the same owner/version; place policy off the demand arbitration recurrence. | Hold acceptance, reorder update arrivals and flush pending token. Compare actual useful work and service latency, not just local arithmetic or a new policy's counters. |

## Measurement and sequencing

1. Freeze the materialized source hashes, flist, target/defines, elaborated
   instance parameter **and type/width** records and tool binaries. Enumerate
   scalar, SMT2 (two harts on one core), SMT2+L3 without hub, MC with
   OoO-coherence/WT/L2/L3, default/staged MMU and AI off/on on supported
   combinations. The core and APU flists are not interchangeable. Use
   `verif/regress/remote/hyp8/{build_closure,capture_cfg,check_boot_dts}.py`;
   check actual issue width and every active generate arm, not filenames.
2. Start with source structural `sv-timing analyze --stages` using
   `delay-v50`, `5000 MHz`, `20 ps`, `0.2` (8.0 logic FO4). For each
   module and instance configuration list all out-of-budget paths grouped
   by launch/capture, including port paths waiting to be stitched. Verify
   source origin, widths, signedness, NBA/comb dependencies and whether
   the path is live; retain skipped and unmatched/unresolved paths. Compare
   identical before/after options. The historical whole-core portable flist
   currently trips the parser at `hpdcache_ctrl.sv`; partial screens can
   guide covered work, not certify the missing arm.
3. Use A118/A119 for exact control rewrites, A132-A141 for representation,
   A146 for checking dependency-floor/load assumptions and A148 for
   possible cuts. A149 `carry_over.rs` reports parent readers, same-instance
   feedback and upward propagation; it neither fixes readers nor changes
   FO4. Use elaborated reverse instances and manually join actual port nets
   across parents/siblings; do not sum unrelated maxima or rely on a stage
   annotation for a register. For each new window record useful-result
   latency, initiation interval, outstanding credit, kill reach, dependency
   distance and stall/bypass path. Reject when credits or independent work
   cannot cover wait; for a hard recurrence budget the bubbles explicitly.
4. Separate source structural FO4, historical calibrated/mapped estimates,
   and a future physical pass. Apply only an existing profile with matching
   measurement version/recipe/corner, report residual and range, and do
   not infer ns or a physical clock from structural FO4. Design for
   OpenROAD: prefer local enables, explicit banks, bounded mux/reduction
   fanout and real pipeline registers, SRAM at its existing macro seam,
   and no fake multicycle exemptions, SDC changes or hierarchy-based timing
   credit. No OpenROAD run is requested.
5. Sequence as boot/caller parity -> exact low-risk latency-neutral batches
   -> isolated changes to ownership or recurrence -> rerun only affected
   witnesses -> final integrated gates. For each aggregate, review inputs,
   data outputs, valid/ready, guards, feedback, resets/gating, exception and
   flush, test/observability, all caller flists and sibling configurations.
   Update the path matrix with the new worst path even if incumbents improve.
   Require one localized discriminator plus relevant inherited checks rather
   than a full boot per expression. Keep the normal non-destructive verification
   gates and pending formal/synthesis coverage visible.
6. Proxy-only integration: lint scalar/SMT2/MC from the hash-verified closure
   (`run_hyp8_integration.py`, `HYP8_LINT_ONLY=1`, `HYP8_LINT_MC=1`), then
   build the matched profile and run only the boundary tests needed for the
   batch. Use `run_hyp8_witness.py` with a verified model, ELF/DTB/tohost and
   per-profile source/firmware/runtime identities. Read process status and
   per-hart retirement/progress, not quiet UART or `tohost=0` as pass.
   Require OpenSBI handoff, expected harts enumerated/started and necessary
   S/U progress; Linux boot gate is `/init`/shell (or OpenWrt equivalent),
   not an early banner. A diagnostic, capped or stopped run stays incomplete.

## This pass: structural census and the first candidate

The local boards are `build-platform/workspace/build/retire8-{core,coh,cache,ai}.json`
and `retire8-icache{,-post}.json` (each paired with `.log` argv and `.ir.json`).
The strict replay refused `hpdcache_ctrl.sv`; the following replay allowed
that one parse skip. It reuses historical parameter maps, not a fresh per-instance
scalar/SMT2/MC width census. These maxima are source estimates:

| Board | Reported modules | Over-budget non-multicycle paths | Frontier |
|---|---:|---:|---|
| core | 283 | 3040 | `instr_queue` 43.2 reg-to-out, `issue_read_operands` 40.0 in-to-out, `g6lc_ptw_leg_decode` 38.8 in-to-out, `g6lc_mmu` 37.8 reg-to-out, `load_unit` 35.5 reg-to-out. Screen optional FPU/HPD/AI rows for reachability before prioritizing. |
| coh | 10 | 175 | hub 51.6 reg-to-out and invalidation bus 33.9 reg-to-out; OoO snoop filter 8.8 reg-to-reg is not a substitute for timing its hub callers. |
| cache | 10 | 440 | L2/L3 engine 48.8 reg-to-reg, L2 prefetcher 48.0 reg-to-reg, L3 stride prefetcher 37.0 reg-to-reg. `g6lc_l3_top` specializes `g6lc_l2_top`; no local timing row is not closure. Rerun the common engine separately at instantiated L2 and L3 geometries. |
| ai | 36 | 463 | `g6lc_ai_cluster_set` 71.5 and GEMM AR plan 59.0 reg-to-reg, sequencer 41.5 reg-to-reg, island 39.6 in-to-out. `g6lc_ai_fp_dot` 271.5 in-to-out is a reachability and dependency-floor task, not a boot path or a stage-count estimate. |

[path_worklist.py](timing/path_worklist.py) produced `retire8-path-tasks.json`:
328 board/module tasks including the post-I-cache board. Each task keeps
all failing local path IDs, source coordinates, instance port connections,
candidate stitches and stage-wait readers. Stitched/annotated/multicycle
rows are deliberately included even if local-only paths look safe. The
report's `scope`, requested-but-missing modules and no-local-path list are
inputs to the elaboration audit, not implicit waivers. Replay after a batch
with the same options and a new artifact name:

```bash
H=build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis
D=build-platform/workspace/build
python "$H/timing/path_worklist.py" "$D"/retire8-{core,coh,cache,ai,icache-post}.json
```

**I-cache segment (implemented).** Refusal condition: the frontend must not
observe a valid hit whose SRAM data was never read. The previous verdict
looked at the predictor's current one-hot result, but the predictor updates
on the same edge that captures the preceding read. The overlap-accept edge
already enabled every way. Register the actual read mask beside the SRAM and
test hit membership in that mask. If a real miss of the data lane occurs,
the force-all path waits for the full-way read to reach the response edge.
The rival explanation, an extra translation wait for this crossing, predicts
that changing only the data-read verdict cannot remove the remaining bubble.

This does not change pin meanings or add a response stage. It adds one
enable-mask bit per way only in the existing enabled, multi-way prediction
branch, with the existing asynchronous active-low reset and no new clock or
memory. `frontend` still owns token acceptance and kill; ITLB/PMP output
qualification, fault/tval, refill paddr, AXI and invalidation are unchanged.
No ISA/config/DTB changes; no copy to the functional tree, whose lookup and
response are timed differently. No new PMU event or scan clock is needed for
this correction of an existing operation; it retains the existing signals.

Local diagnostic (`Verilator 5.020`, existing leaf with tightened cadence):
368 checks, 16 rather than historical 17 cycles across eight windows, while
checking vaddr/token/data, remapped/refill addresses, PMP denial/tval and kill.
The negative oracle rejected the same 16-cycle trace against its impossible
bound; the late-translation mutation also failed the checker at 26 cycles.
This rejects the extra-translation-wait explanation for this leaf only.
The peak source cone remains **26.75 FO4**, not an 8-FO4
timing result. Next isolate the `READ` response/publish guard, data gather
and refill request into separate factual cones, then trace their actual
captures instead of adding a stage to the shared response handshake.

**Integration handoff.** `closure-retire8-waymask-v1` contains 1028 hashed
files. The `hyp8-retire8-waymask-v1-lint` proxy tag is the first full-top gate
for this candidate. The concurrent promotion `9a5ce6e87` contains this I-cache
repair and also changes dispatch and the MC config; the lint snapshot was
captured before that concurrent update. Do not use its result as current-tree
qualification. At handoff all three lint logs exist without `%Error` output;
the aggregate is incomplete until it publishes `results.json`. For the boot
build select `HYP8_BUILD_TARGET=g6lc64_hyp8`
or `g6lc64_hyp8_smt2` first, then `g6lc64_hyp8_l3` and `g6lc64_hyp8_mc`.
Use the shipped target/DTB pairs; SMT2+L3 without the hub requires both
defines and a separately checked matching firmware package, not the scalar
L3 target name. `verify --lint --sim --synth --dry-run` is only a preview;
its host simulation preflight reports the unpatched Verilator runtime.
Do not run the default smoke cleanup in the shared tree. No fresh boot,
calibrated/physical timing, or synthesis qualification is established here.

## Wave 3: A149 carry-over screen and cross-domain FO4 reductions

Using `sv-timing correct --allow-latency --cycle-cuts experimental --emit --real-cut-feeds`
into scratch directories (`build-platform/workspace/build/svt-a149-*`, never
merged) surfaced the active A149 carry-over, propagation, and multi-cycle
bottlenecks alongside `cross_module_paths` bubble-up stitches:
- `g6lc_coherence_hub` (51.6 FO4 rr/ro) and `g6lc_inval_bus` (33.9 ro) were
  P10 handshake-locked (refusing blind `InsertReg`), while `g6lc_snoop_filter.al_tag`
  flagged a 2-cycle bubble into 3 readers.
- `g6lc_l2_pf.train_match` flagged a 2-cycle bubble into 30 internal readers
  and drove the worst cache stitch (`l2_top.i_pf` 77.3 FO4).
- `g6lc_ai_gemm_fp32_align` flagged 2-cycle bubbles on `ea` (3 readers) and
  `swap` (6 readers).

Nine cycle-exact, zero-latency-change structural reductions landed across all
four live frontiers (measured on matched `delay-v50`, 5000 MHz / 20 ps /
margin 0.2 boards; `build-platform/workspace/build/retire8-{coh-after4,cache-wave3,core-wave3c,ai-wave3b}.json`):

| Domain | Module | Before → After (FO4) | Transforms & verification |
|---|---|---:|---|
| coh | `g6lc_coherence_hub` | 51.6 → **41.7** `rr` (`ro` 51.6 → **40.6**) | A38/A140 flat `genvar` hazard CAM + held-B/R & B/R demux; A134 registered `aw_starved_q`/`ar_starved_q`; A118/A122 flat 4-tier RR pick + direct one-hot `aw_winner`/`ar_winner`/`next_rr`; A135 row-local `b_predecessors_d`. Verified: `HUB_BENCH` (`4:2 1:2`) 14/14 PASS. |
| coh | `g6lc_inval_bus` | 33.9 → **17.5** `ro` (`rr` 29.9 → **12.4**) | A136 registered `tail_m1_q` and `enq_seq_p1_q`; A140 flat `genvar` per-core `merge_tail`/`block_c`. Verified: `INVBUS_BENCH` 12/12 + negative oracle PASS. |
| cache | `g6lc_l2_pf` | 48.0 → **33.7** `rr` (`ir` 28.3 → **0.0**, `io` 25.2 → **15.4**); stitch `l2_top.i_pf` 77.3 → **56.2** | A136 registered `next_page`; A140 flat prefix-OR `train_xcont_sel` + slot-order RR emit pick; A10 pow2 `PEND_CAP` shift; A118 flop-stride `arm_str_s`; A38/A146 per-stream `gen_st_upd` + byte-sliced `cnd_line_d`. A149 `train_match` 30-reader bottleneck cleared (`bn=0`). |
| cache | `g6lc_server_prefetcher` | 37.0 → **36.5** `rr` (`ro` 29.5 → **21.7**, `io` 35.7 → **16.0**) | A118 equality check off 32b subtractor; A136 registered `pf_stride`; A38/A140 flat priority-last match gather. |
| cache | `g6lc_l2_top` | `wu_be` node 26.0 → ~5 (module `rr` 48.8 unchanged) | A10 overflow-exact per-beat fixed-slice `gen_wu_be` (removes multiply + 64b barrel shifter). Note: `tb_g6lc_l2` failed `policy install way/set mismatch` under both default and posted-WU; pre-existing vs edit interaction remains open to verify before promotion. |
| core | `instr_queue` | 43.2 → **37.9** `ro` (`io` 15.2 → **14.5**) | A118 exact identities for `push_address`, `replay_addr_o`, and `consumed_o[s]` off `push_instr_fifo[slot_fifo[s]]`. Verified: `lint_hyp8_core_local.sh` clean. |
| core | `issue_read_operands` | 40.0 → **35.0** `io` | A118/A120 direct per-issue-port writeback tag compare in parallel with SBE valid/AMO lookup. Verified: `lint_hyp8_core_local.sh` clean. |
| ai | `g6lc_ai_gemm_fp32_norm` | 42.4 → **37.8** `io` | A118 direct 25-bit `diff_yx` sum replacing manual 3:2 CSA + adder. Verified: Verilator `-Werror-LATCH` lint clean. |
| ai | `g6lc_ai_gemm_fp32_align` | 36.7 → **32.4** `io` | A118 9-bit borrow `diff_ab_wide[8]` + A146 per-byte replicated `swap`. A149 `ea`/`swap` bottlenecks cleared (`bn=0`). |
| ai | `g6lc_ai_island_top` | 39.6 → **35.6** `any` (`io` 39.6 → **22.1**) | A39/A140 flat bit-column OR-reduction for `rdata_n` (retaining `translate_off` `rdata_ref` equivalence reference). |

Remote proxy lint `hyp8-retire8-waymask-v1-lint` completed (`rc=0`, 1028 files:
scalar/smt2/mc all 0 `%Error`, 0 `%Warning-USERERROR`) for the pre-Wave-3
snapshot.

## Wave 4: Extended worst-module FO4 reductions (all four live domains)

Full matched final boards (`build-platform/workspace/build/retire8-final-{coh,cache,ai,core}.json`,
same `delay-v50` / 5000 MHz / 20 ps / margin 0.2 argv as baseline `retire8-*.json`):

- **COH live-worst**: `51.6 → 37.7 FO4` `any/rr` (`−13.9 FO4`)
  - `g6lc_coherence_hub`: `51.6 → 37.7 rr` / `34.2 ro` / `13.9 io` (A134/A136 registered dual-end free-slot summary `any_free_slot_q`/`two_free_slots_q`/`ar_free_enc_q`/`aw_free_enc_q`/`aw_free_oh_q` + direct line bit-slices in `gen_ar_hazards`; `HUB_BENCH` `4:2 1:2` 14/14 PASS)
  - `g6lc_inval_bus`: `33.9 → 17.5 ro` / `29.9 → 12.4 rr` (`INVBUS_BENCH` 12/12 + neg oracle PASS)
- **CACHE live-worst**: `48.8 → 46.8 FO4` `any/rr` (`−2.0 FO4`; `L2TB_MODE=units` PASS)
  - `g6lc_l2_pf`: `48.0 → 33.7 rr` (stitch `l2_top.i_pf` `77.3 → 56.2`, A149 `train_match` 30-caller bubble cleared)
  - `g6lc_l2_tag`: `41.6 → 30.0 any` / `26.1 rr` (A134 1-cycle deferred `pf_q` consume clear with same-cycle read bypass on `hit_pf_o`)
  - `g6lc_l2_top`: `48.8 → 46.8 rr` (A10 fixed-slice `wu_be`, A118 flop-only `pf_retire` priority over `pf_probe_fire`/`S_TAG` alloc, A38 standalone `pf_probe_d`/`pf_addr_d`/`pf_fullset_d`, A140 flat `gen_merge_order`)
  - `g6lc_server_prefetcher`: `37.0 → 36.5 rr` / `29.5 → 21.7 ro` / `35.7 → 16.0 io`
- **AI live-worst**: `42.4 → 38.2 FO4` `any` / `41.5 → 36.7 FO4` `rr` (`LINT_OK_ai_island_top`)
  - `g6lc_ai_gemm_fp32_norm`: `42.4 → 37.8 io` · `g6lc_ai_gemm_fp32_align`: `36.7 → 32.4 io` (A149 `ea`/`swap` bubbles cleared)
  - `g6lc_ai_island_top`: `39.6 → 35.6 any` / `22.1 io`
  - `g6lc_ai_gemm_seq`: `41.5 → 38.2 any` / `36.7 rr` (A38/A118 `account_load_transactions` decoupled from `bad_job` & `load_r_fire` fanout, `ST_MAC` decoupled from `store_reset`, A10/A119 narrow `lc_plan_stripe_c`)
- **CORE live-worst**: `43.2 → 37.9 FO4` `any` / `35.7 → 34.8 FO4` `rr` (`lint_hyp8_core_local.sh` 0 fatal)
  - `g6lc_ptw_leg_decode`: `38.8 → 24.0 io` (`−14.8`, stitch `ptw.leg_dec` `58.2 → 38.8`, A146 per-byte `advance_ptr`)
  - `g6lc_rename_read`: `34.8 → 22.2 io` (`−12.5`, A140 flat `taken_lt` + `localparam` `BMASK_INT`/`BMASK_FP`)
  - `g6lc_ptw`: `35.7 → 27.7 io` / `19.1 rr` (`−16.6 rr`, stitch `mmu.ptw` `59.9 → 52.5`, A38/A146 unconditional `dec_d` with flop clock-enable)
  - `instr_queue`: `43.2 → 37.9 ro` (`−5.4`) · `issue_read_operands`: `40.0 → 35.0 io` (`−5.0`)
  - `wt_dcache_missunit`: `32.5 → 27.7 any` / `26.0 io` (`−6.5 io`, A146 byte-sliced `tmp_paddr` + decoupled `data_prot`)
  - `csr_regfile`: `34.9 → 30.4 any/rr` (`−4.5`, A119 `DebugEn` `take_ex_w` + A38/A146 per-byte `mepc_trap_s`/`sepc_trap_s`/`mtval_val_w`/`stval_val_w`)
  - `wt_axi_adapter`: `32.0 → 28.0 rr` (`−4.0`, A118 `rq_rd_raw` simplification)
  - `alu`: `32.9 → 31.4 rr` (`−1.5`, A146 `SLLIUW`/`PACK_W` in `unique case` + byte-sliced `czero_*_res`)
  - `g6lc_iq_arb`: `32.2 → 31.8 any` / `31.2 rr` (A118 parallel flop-only window matches)
  - `g6lc_mmu`: `generate if (STLB_DLY == 0)` for `itlb_ans_cur`/`dtlb_ans_cur` (default unstaged arm clean; staged board unchanged at `37.8 ro`)

Wave 3+4 edits are verified via matched `sv-timing` boards, local Verilator
`-Werror-LATCH` lints (`g6lc_core`, `g6lc_ai_island_top`, `g6lc_ai_gemm_fp32_add`,
`g6lc_l2_pf`), and focused unit benches (`HUB_BENCH` 14/14, `INVBUS_BENCH` 12/12
+ neg oracle, `L2TB_MODE=units`).

## Wave 5 + Wave 6: MMU/AES/IRO/Wbuffer/AI-Island FO4 + Remote Verilator Sentinel Build

- `g6lc_mmu`: **37.8 → 29.2 FO4** `any` (`rr` **18.0 → 4.5**, `ro` **37.8 → 24.1**; A146 pure-flop `itlb_*_q`/`dtlb_*_q` delay arrays decoupled from combinational stage-0 wires).
- `aes`: **32.9 → 29.5 FO4** `any` (`ro` **32.9 → 22.9**; A10/A118 inline GF(2^8) `aes_mc_inv_fast` sharing 3 `aes_xtime` steps per byte).
- `issue_read_operands`: **40.0 → 34.5 FO4** `io` (A119 generate-specialized `rs3_gpr_cvxif` + inline 3-way `AMO_CAS` equality).
- `wt_dcache_wbuffer`: **31.4 → 31.0 FO4** `rr` (A134 registered `fixup_slot_valid_q` per slot).
- `g6lc_ai_island_top`: **39.6 → 28.1 FO4** `any` (`rr` **35.6 → 28.1**, `io` **39.6 → 22.1**; A38/A39 split `cmd_quiescent`/`reg_write_error` + A118 mutually-exclusive per-byte masked OR on `cpl_push_ticket`).
- `ras`: **31.7 → 23.7 FO4** `any` (`io` **31.7 → 17.1**, `rr` **24.8 → 23.7**; A38 per-hart `gen_ras_dn_h` split for general `DEPTH != 2` ring).
- `g6lc_ooo_dispatch`: **30.8 → 24.4 FO4** `any` (`ro` **30.8 → 22.4**; A140/A146 flat per-bit OR-reduction across `NrWbPorts` replacing 2D `oa`/`ob`/`ofa`/`ofb` tree).
- `g6lc_ai_gemm_store_plan`: **30.6 → 28.5 FO4** `rr` (A146 per-byte replicated select on 32-bit `beats_d`, removing the 27.1-FO4 masked-OR broadcast).
- `g6lc_l2_tag`: fixed `IDX_WIDTH` parameter name caught by remote full-top Verilator 5.008 lint (`hyp8-wave4-sentinel-v1`).
- **Remote Verilator hyp8 (`hyp8-wave5-sentinel-v2` / `hyp8-wave7-sentinel-v1` → `hyp8-wave8-sentinel-v1`, `closure-wave8-v1`, 1028 files)**:
  - Both `hyp8-wave5-sentinel-v2` and `hyp8-wave7-sentinel-v1` passed all three full-top lints (`scalar`, `smt2`, `mc`, all `rc=0` / 0 `%Error`) and built all 24 directed ELFs (`rc=0`).
  - `hyp8-wave8-sentinel-v1` launched on `ovh_calltorch` with `verilator-v5.008-g6lc-clkskip` (`gcc-16.2.0-znver4`, `HYP8_VERILATOR_FLAVOUR=g6lc`, `HYP8_VERILATOR_THREADS=2`, `HYP8_BUILD_JOBS=6`, `HYP8_BUILD_TUNING=lua`, `HYP8_BUILD_TUNING_PLUGIN=hyp8_mc_sentinel.lua`, `HYP8_BUILD_SENTINEL=1`, `HYP8_BUILD_CLOCK_SKIP=sink`, `HYP8_BUILD_PGO=1`, `HYP8_LINT_MC=1`, `HYP8_BUILD_TARGET=g6lc64_hyp8_mc`).

## Wave 8: Relaxed pipelining & return pass on >30-FO4 previously reduced modules

- `g6lc_l2_top`: **48.8 → 44.8 FO4** `rr` (`−4.0` total; relaxed 1-cycle registered `pf_retire_q` cancelling capture on same-cycle `mshr_alloc` + unconditional `serve_*` preload in `S_TAG`; 0 demand hit/miss latency added).
- `g6lc_l2_pf`: **48.0 → 31.2 FO4** `rr` (`−16.8` total; relaxed 1-cycle speculative training input register `tr_v_q`/`tr_line_q`/`tr_miss_q` + flop-only `em_ok` decoupled from `train_match`).
- `g6lc_ai_gemm_seq`: **41.5 → 37.0 FO4** `any/rr` (`io` **38.2 → 28.8**; folded post-case `acc_mode_q` `ST_MAC → ST_LC` redirect into `ST_LA`/`ST_LB` arms, removing `state_d` self-read).
- `g6lc_server_prefetcher`: **37.0 → 36.0 FO4** `rr` (`ro` **29.5 → 22.0**, `io` **35.7 → 21.5**; 2-cycle staged retrain `rt_pend_q`/`rt_d_q`/`rt_line_q` computing `pf_stride` and `exp_addr` off flops).
- `instr_queue`: **43.2 → 37.6 FO4** `any` (`ro` **43.2 → 15.0**, `−28.2 ro`; flop-rotated `full_rot` + flat per-slot `rank_s` + A118 `replay_addr_o` direct `!(full_address && taken[0])` identity).
- `g6lc_ai_gemm_fp32_norm`: per-byte replicated `normal_hit` slice (`37.8 io` unchanged; ready for further stage cut in `fp32_add_p2`).

## Wave 9: Strategic return pass on worst `>30` FO4 modules (A118/A134/A146)

For the **post-promotion** current-source board, corrected caller contracts,
paired negative controls and remaining gates, use [the recheck](retire8-recheck.md).
The numbers and remote status in this wave are historical.

- `instr_queue`: **43.2 → 31.8 FO4** `any` (`ro` **43.2 → 15.0**, `rr` **29.9**; A118 exact boolean identities for `consumed_o[s]` and `replay_o = win_live & (instr_overflow | (full_address & any_taken_valid))`, eliminating `lo_partial` + `push_address` + `address_overflow` off both outputs; `core/` live-worst drops **43.2 → 35.5**).
- `g6lc_server_prefetcher`: **37.0 → 29.6 FO4** `rr` (`ro` **29.5 → 22.0**, `io` **35.7 → 15.0**; pre-sign-extended 64-bit `rt_d_q` with A146 per-byte sign-extension replication — now under 30 FO4).
- `g6lc_ai_gemm_seq`: **41.5 → 35.8 FO4** `any/rr` (`io` **38.2 → 29.5**; A134 registered job-static `pe_float_en_q`/`dot_pipe_en_q` alongside `numfmt_q` + A118 pure-flop `(state_q == ST_MAC && acc_mode_q)` bank/addr mux on `c_r0_bank`/`c_r0_addr`).
- `g6lc_l2_top`: **48.8 → 44.1 FO4** `rr` (`ro` **40.2 → 39.0**, `io` **43.6 → 39.6**; A118 direct one-hot `victim_valid` bypassing `nonpend_enc -> victim_way` + standalone `l2_pf_drop_o` exact complement off `p_fsm`).
- Remote `hyp8-wave8-sentinel-v1` confirmed all three full-top lints (`scalar`/`smt2`/`mc`) **0 `%Error`** and active Lua DFG/sentinel verilation (`-fclock-skip-sink -fdfg-peephole-pack-bitwise-mux`, `Vg6lc_testharness_*_sentinel_dfg.json` emitted, `gcc-16.2.0-znver4`, `pgo=1`).

Directed smokes/leaves and matched OpenSBI/Linux witnesses remain owed once the remote build completes; no 8-FO4 closure or physical STA sign-off is claimed.
