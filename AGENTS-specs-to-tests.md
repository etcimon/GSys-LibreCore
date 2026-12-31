# AGENTS-specs-to-tests.md — RISC-V spec ⇄ CVA6 test-suite map

This is the **living cross-reference from the RISC-V specification to the tests that exercise it**. When
you add, remove, retarget, or re-scope a test suite (or a `verif/tests/testlist_*.yaml`), update the
matching row here so "which spec chapter is this test protecting?" stays answerable in one hop.

- Tests are catalogued and run through the **build-platform orchestrator** (`bun` from
  `build-platform/`). It is the single entry point; suite definitions live in
  `build-platform/src/config/defaults.ts` (`tests.suites`).
- Underlying content: shell runners in `verif/regress/*.sh` driving test lists in
  `verif/tests/testlist_*.yaml` over the `verif/` DV flow (`verif/sim`, `verif/tb`, `verif/core-v-verif`).
- Companion docs: `AGENTS-specs-to-impl.md` (spec→RTL) and `AGENTS-specs-coverage.md` (status-only).

> **This file is a standing discipline (see `AGENTS.md`).** Co-equal with keeping `agents/spec/INDEX.md`
> current: a change to any test suite/testlist is not "done" until its row here (and the derived
> `AGENTS-specs-coverage.md`) is updated.

---

## Hyp8 timing evidence

`verif/regress/remote/hyp8/test_screen_mc8_fo4.py` checks that a tagged
divider path exactly at 20 FO4 fails the same structural threshold as
untagged RTL. Test harness paths remain separate. A `multi_cycle` flag
is not evidence of an STA exception or an ISA compliance test.
`sv-timing/fixtures/scalar_guard_load.sv` checks that scalar equality
loads its driving net while vector comparisons retain their broadcast
cost. This analyzer test does not exercise an architectural instruction.

## Hyp8 AI arithmetic - component evidence

`verif/tb/ai_island/hyp8_fp_widen.ys` compares the MAC input converter
against the package function across all formats, including unsupported
codes. The `fp_mac` C++ oracle separately checks pipeline behavior.
`run-hyp-suite.sh` exercises `island_wide` and the `desc_island`
`+review_rate_math` divider checks. This is not architectural F or Zfh
compliance testing.

The Hyp8 `atomics_aw`, `lrsc` and `litedram_wrap` benches sample between
DUT edges; `run-lrsc-oracle.sh` requires a disjoint-address SC failure with
one reservation, not just any nonzero status (`#ext:zalrsc`). For MC8 system
and peripheral replay see `verif/regress/remote/hyp8/AI_MC8.md`. The
peripheral manifest covers subsystem tests, not OpenWrt driver traffic.

## Storamic M0 — bounded protocol and configuration evidence

The optional `storamic-remote-leaf` build-platform suite invokes
`verif/tb/storamic/run-remote.sh`, delegating to the existing remote `py` gateway
with isolated source snapshots and tool/source identities. Stages are protocol,
config, integration, synth and formal. The standalone source list is first-party;
the integration fixture alone supplies the inherited external AXI interface.

`tb_g6lc_storamic.sv` covers 1/2/3/4/8 slots, disabled behavior, invalid capability
and geometry requests, independent AW/W arrival, read/write bursts and IDs,
backpressure, reset and safe pads. A deliberately failing oracle is required.
`tb_g6lc_storamic_config.sv` checks default-off/overlay propagation and geometry
rejection. `tb_g6lc_storamic_model.sv` covers the standalone typed model profile:
26 cases including top geometry/negatives at 1024-bit/16-bit-ID limits and both
corruption controls (`storamic-7eea26e38385`); the formal wrapper adds depth-12
safety plus rw-cover/stale-cover reachability, and component/selected-top
synthesis reports (`storamic-3c25eee4aaa3`). `tb_g6lc_storamic_soc.sv` covers
full-payload request comparison,
varied nonzero payload/attributes, the `BackendAddrWidth` interface-shape
negative case, the `g6lc_storamic_soc_synth` structural synthesis wrapper, and
64/512-bit buses, ID widths 5/9,
DDR/LPDDR/stripe/define/profile/width conflicts at the production backend seam,
and the real `g6lc_ai_dram_join`/`axi_mux` joined path at both ingress widths —
including stalled-read reset abort and the former readiness wiring's expected
timeout. Inherited mux/common_cells sources stay integration-only; the standalone
closure remains first-party.
`formal_g6lc_storamic.sv` bounds response-stability/error properties to depth 12.

`remote-runs/storamic-7e0760b67658/output/stage-results.json` retains the earlier
32-pass/5-fail configuration sweep as historical evidence. The current result is
`storamic-af46decd087b/output/leaf-result.json` (artifacts under
`%LOCALAPPDATA%/Temp/cva6-artifacts`): all 37 retained packages compile;
protocol, config, integration, synthesis and depth-12 formal pass, with source/
runner/tool identities and hashed non-system C++ dependencies.
`storamic-001e186eaa74/output/leaf-result.json` passes 10 protocol and 13
integration cases with expanded dependency capture that also includes system
headers. Synthesis reports 59 generic
cells, no latches and no combinational SCC; this is not target mapping, STA,
area/power qualification or a bandwidth measurement. Host tests live in
`build-platform/test/storamic.test.ts`.

Repository-wide verification was stopped after its smoke script invoked shared
cleanup; full compliance/boot/synthesis qualification remains incomplete. No
QEMU, Linux block/PMEM/DAX or VirtIO conformance or physical-media qualification result is claimed here.

## Storamic C0 - Load Translation Scheduling

The `load-translation`/`load-translation-synth` stages use
`tb_g6lc_review_load_cancel` in `verif/tb/core/tb_g6lc_rtl_review.sv`, including
new scenario 100 with real PA/hazard feedback. Four profiles run 31 scenarios
and four rejecting oracles; the exact LZC representation rule also rejects a
real-loop canary. Live-port synthesis has no latches/SCCs. Run
`storamic-all-ea64371c9fed` passes in about 53 seconds with source/model/PGO
identities. Independent original-RTL rejection and the control projection are
recorded in `g6lc_storamic/architecture/cpu-load-translation.md`.
No ISA chapter, full scheduling or native qualification status is promoted.

## Storamic C0 - Instruction Queue Admission

The registered `fetch-queue`/`fetch-queue-synth` stages
(`verif/tb/storamic/run_fetch_queue.py`) use `tb_g6lc_fetch_queue` with
`CHECKPOINT_FEEDBACK=1` over five geometries (S4/I2/H2/C1, S2/I1/H1/C1,
S2/I1/H1/C0, S2/I2/H2/C0, S8/I2/H2/C1). Each PGO model must pass the accepted-
stream scoreboard with nonzero checkpoints and reject `+checkpoint_negative`,
`+oracle_negative` and, for two harts, `+iq_oldest_neg`. Two real-loop canaries
reject through the `fire_prefix`/`fetch_entry_valid_o` split controls, and a
textual revert of the promoted admission to `instr_data_in[f].cf` must re-trip
`UNOPTFLAT`. Live-port synthesis of production `instr_queue` has 56,651
generic cells, zero latches and zero SCCs. Runs `storamic-e7ccb487a7dc`
(21/21 outcomes, ~13 min) and `storamic-5fbcd93abe66` (~12 min) pass with
`instr_queue.sv` sha `e2529c2e…f8ce` and compiler `ed686e68…`, using owned
tools passed through `run_remote.py --verilator/--yosys/--solver-bin`.
Leaf evidence only; full C0 and native qualification remain open.

## Storamic ST-036 - Block Address Boundaries

The existing `vblk` stage includes thirteen additional backend boundary cases:
high-sector IN/OUT, end-of-byte-space crossing, sector-sum overflow, successful
last-sector OUT/IN, empty status buffers and invalid segment counts. Independent
sparse byte memories and command counts check both values and absence of
unintended side effects. The unchanged cases can replay against the original
RTL with `+boundary_only=N`; six such cases reject the original implementation.
The existing `vblk-formal` and `vblk-flush-formal` stages also check full-width
byte extents and no DMA/store/flush effects for malformed tables. Remote
positive collection is recorded separately in
`g6lc_storamic/architecture/block-address-validation.md`; these checks do not
promote native, Linux, physical persistence or ISA compliance.

## Storamic ST-025 - Component Evidence And CPU Boundary

`run_origin.py` freezes source closures and runs profile/shim/queue/WT cache/
adapter checks. `storamic-profile-10/origin-r2` passes 54 positives and 54
rejecting oracles, including 12 profile checks. A separately archived
regression rejects the prior predicate on an unqualified shared accelerator.
These are local component results, not privileged source/provider admission.

The ownership follow-up tests partial RAM AW, held B/R, block responses, dirty
staging and real flush release at existing endpoint delays. Two separately
frozen SV mutants (omitted RAM hold and idle-only drain) fail the intended
assertions with matching source post hashes; those aborted stages are rejecting
oracles, not positive passes. A new store-drain formal fixture independently
tracks accepted writes and successful flushes, with dirty/flush/released covers
and a rejecting assertion oracle. Its protocol-valid follow-up passes depth-16
safety/three covers and the depth-8 negative oracle; an intentionally abandoned
flush is separately checked to retain endpoint ownership after raw media drains.
The first unconstrained-flush/history failure and its counterexample stay
archived, not reclassified as passing evidence.
The ten-stage SV matrix and default-off formal checks do not qualify native
providers, upstream quiescence, enabled endpoint liveness or physical persistence.

The independent VirtIO control seal passes eight frozen stages in
`storamic-all-d280ef9520f8`, with matching source post hashes. Eleven formal
goals pass (four unchanged legacy goals and seven depth-12 seal goals);
two hardware mutants reject missing control ownership and raw-valid execution.
All prior DMA pause/notification/reset tests remain intact. The combined-pause
prototype and its false expanded-contract probe stay failed/archived, not
reclassified as old DMA bugs. Generic device/transport synthesis reports
1407/279 cells and zero latches/SCCs. This is component evidence, not native
binding, whole-system drain or physical/PPA/DFT qualification.
See `g6lc_storamic/architecture/virtio-control-seal.md`.

Failed-gate follow-up: frozen `storamic-all-4aed2cd2cc55` passes thirteen of the
fourteen original failed stages. Register safety and four covers pass, but its
last cover is interrupted by the whole-stage deadline after repeated identical
preparation; the matrix remains incomplete. The repaired repository Yosys fork
passes the standard 126-test kernel executable; 95/96 optimization scripts pass,
with the remaining failure reproduced on the old fork. The original full codec
assertions pass with full optimization. No proof or synthesis check is waived.
The shared-preparation runner passes all six original SAT goals in 1001 seconds,
including commit failure. Its prepared model hash matches after completion;
unchanged goals/depths and tamper rejection have directed unit tests.
The subsequent pre-ownership frozen full matrix `storamic-all-5267d4deeb38`
passes all 56 registered stages with matching source post hashes, including
all fourteen former failures and both former incomplete stages. Its scope
remains isolated leaf evidence, not a latest-ownership-SV full sweep or native/
aggregate/compliance qualification.
A frozen remote snapshot passes all 111 Python tests with unchanged sources;
the preceding local disk-full errors remain archived. These are component/tool
receipts, not aggregate, native, physical, ISA or Linux qualification.

The later `storamic-debug-12/origin-r1` bundle passes 54 positives and 55
rejecting oracles. Its profile exhausts all 16 privilege/virtual/debug
combinations (28 total profile checks); shim off/on each pass 37 checks,
and the real bypass/store queues pass 76 including debug exit/entry after
allocation. `storamic-cpu-07/elab-r5` checks the new internal debug binding
through configured off/on CPU hierarchy and rejects the unsupported profile.
These checks do not execute CPU debug entry or qualify native debug policy.

`run_route.py --crossbar` exercises the actual 3-source/2-target
decode/demux/ID-counter/mux path ahead of route/service. The protected-target
lane `storamic-crossbar-09/xbar-r5` passes 669 checks in four authorization/
request-cut profiles, rejecting oracles and invalid geometry. The second
target is monitored unselected, not an atomic/unmapped responder qualification.
Earlier route-only proofs do not prove the crossbar or actual native topology.

`storamic-cpu-07/elab-r4` repeats configured full CPU hierarchy elaboration
off/on and unsupported-profile rejection. Bare ports do not execute instructions.
The M/S/U/MPRV program fixture is written but strict RTL compilation remains
failed on scheduling diagnostics. Two coarse CPU SCCs disappear after mapping
only those cones; neither this diagnostic nor a timed-out full bit-blast is a
CPU execution or timing pass. Independent netlist execution work must retain
the failed configured RTL gate and its separate evidence boundary.

The later `storamic-cpu-interpreter-13/configured-execution-r1` independently
passes six genuine configured CPU cases: off/on at response delays 0/16, four
software completions with five writes/four reads each and two rejecting origin
oracles. The program covers M/S/U and MPRV with MPP=S, retaining the real
CSR/LSU/queues/WT cache/FPU. The collector verifies source/ROM/model/script/log
artifacts, matching identities and both full-profile generation receipts;
startup, integer-only, incomplete and partial inputs reject. Altered RTLIL
rejects before tool invocation. This is zero-initialized two-state instruction
evidence, not strict compiler, FPU ISA, debug execution, native, physical or
Linux qualification. The insufficient 1,000-cycle delayed diagnostic remains
archived; later delayed configured cases complete within 5,000 cycles.

`storamic-cpu-schedule-14/extended-execution-r1` adds MPRV/MPP=U and M
to the existing S phase. Its six-case off/on, delay-0/16 matrix passes four
seven-write/six-read programs and two rejecting origin oracles. Six tests for
`g6lc_cpu_origin_program.py` verify the original ROM digest, mode/effective
privilege sequence and readback failure path; nine collector tests retain
the original gate and reject incomplete or mismatched extended evidence.
The extended collector verifies both original CPU generation receipts rather
than treating model reuse as generation. Current default-host execution and
collection of the original six-case evidence also pass. Strict Verilator
scheduling remains failed at 11 errors off/12 on in the fresh snapshot-r6
diagnostic; the narrow CSR experiment has no effect and no production RTL
change follows from it.

`storamic-cpu-debug-15/debug-execution-r1` collects four configured M-mode
debug round trips (six writes/four reads, debug three/two, two CSR checks)
and two rejecting debug-origin oracles, off/on at response delays 0/16.
`tb_g6lc_storamic_cpu_debug_netlist.sv` and its interpreter host drive actual
external debug entry, DCSR/DPC instructions and DRET without forcing state.
`g6lc_cpu_debug_program.py` has six structural tests; the debug collector has
eleven predicate tests for matrix, counts, artifacts, origin-oracle naming
and generation-stage/complete-execution separation.

The real CPU baseline fails at the wrong redirect target; the isolated
priority correction restores execution. `tb_g6lc_debug_redirect_priority.sv`
proves the corrected Boolean order without input restrictions and rejects
the former selector. The updated `g6lc_fetch_redirect_props.sv` retains
non-debug priority, total-order and ownership checks, adds debug precedence
and reaches all nine covers. Fresh strict scheduling still fails 11/12.
The interrupted platform lint/synthesis invocation has no final gate result.
S/U/debug-MPRV, single-step/breakpoint, virtualization/SMT and adversarial
queued transitions are not qualified by this M-mode-only matrix.

The later `storamic-cpu-debug-privilege-16/collected-s-r1` and
`collected-u-r1` add S/U external-request debug matrices: eight complete
programs and four rejecting debug-origin oracles total, the same exact
six-write/four-read counters, origin off/on and delays 0/16. Genuine PMP/MPP/
MEPC/MRET setup precedes debug; saved S/U DCSR/DPC and resumed S/U origins
after DRET are checked. The full configured CPU wrapper is unchanged.
Short 2,000-cycle delay cases and the S origin-off zero timeout remain archived;
complete 3,000-cycle delay and 1,000-cycle zero retries replace them.
Default M ROM identity, new-host M regression and legacy collector pass.
Ten generator and sixteen debug-collector tests cover actual boot encodings,
privilege/script binding, runner tampering and legacy defaults; all 41
Python tests and seven platform checks pass. This does not qualify combined
debug/MPRV, breakpoint/step, virtualization/SMT or queued-mode transitions.

`storamic-cpu-debug-queue-17/collected-r1` then checks scoped pending-entry
ordering in 20 cases: 14 complete programs and six named RTL origin oracles.
M AW/W/B holds cover origin off/on and read delays 0/16; S/U add enabled B
cases at delay 16. Ten cases enter debug while firmware traffic is pending;
four zero-delay AW/W cases complete B first. The delayed AW/W cases retain
the issuing firmware origin across actual debug entry. No universal drain
requirement or unsupported queue behavior follows from this observation.

`tb_g6lc_storamic_cpu_debug_queue_interpreter.sv` retains the exact original
program/CSR/data checks and adds 192-cycle holds and AW/W stability checks.
`g6lc_cpu_debug_queue_trace.py` has seven temporal tests;
`g6lc_collect_cpu_debug_queue.py` has nine synthetic matrix/identity tests.
They reject missing events/cases, altered models, hidden forcing commands,
probe relabeling, partial programs, unrelated assertion failures and absent
actual crossings. Six enabled-case false live-origin trace oracles reject.
Fifty-seven Python tests, seven platform checks, typechecking and scoped
MIT/source identities pass. No production RTL or native authority changes.
Remaining DRET/debug-MPRV/other-queue/physical/compiler/system gates stay open.

The independent `storamic-cpu-debug-return-18/collected-r1` then checks the
debug-issued B-response direction across DRET: 12 complete M/S/U programs
and six named RTL wrong-debug-origin oracles, with origin off/on and read
delays 0/16. A separate seven-write/four-read host requires debug four/two
and two CSR checks; six-write evidence cannot count toward it. The added
debug write follows the final load/fence and its B response is withheld
for 384 cycles. Every positive executes actual DRET while it remains pending.

`g6lc_cpu_debug_return_trace.py` checks W-before-exit-before-B and resumed
origin, with five synthetic temporal tests. The return generator has three
encoding/image tests; the collector has eleven synthetic script/matrix/
identity tests. They reject old counts/firmware, missing profiles/generation,
changed models, hidden forcing, unrelated assertions and absent crossings.
Six enabled false-live-return trace oracles reject debug-origin relabeling.
Seventy-six Python tests, seven platform checks, typechecking and a scoped
12-file MIT/source audit pass. No production RTL or native authority changes;
remaining queue classes/debug-MPRV/compiler/physical/system gates stay open.

No aggregate/compliance, DFT, physical protection, native FLASH_RSP=16,
CPU/DMA/atomic/Linux or optional DAX/virtio-pmem/virtio-mem qualification is
inferred from this evidence. The completion plan retains these as open gates.

## Hyp8 part7m - HPDcache replay and uncached fence drain

`verif/tb/core/tb_g6lc_hpd_fence_hyp8.sv` and
`verif/regress/remote/hyp8/run_hpd_fence_leaf.sh` connect the real MC8
`g6lc_hpdcache_wrapper` (adapter, PE, directory, RTAB, WBUF and uncached FSM)
to `commit_stage` on port 0 under delayed memory `R`/`B` responses (`#insns-fence`,
`#zifencei`). Pre-fix untouched RTL (`hyp8-w16-part7m-fence-base-a1/output/reqd`)
and the wrapper mutant in `hyp8-w16-part7m-fence-a1/output/leaf-06` fail
independently with `HPD_RTAB_EARLY_FENCE` (linked and `+direct`) and
`HPD_UC_EARLY_FENCE` (`+uncached`); fixed RTL passes `rtab`, `+direct` and
`+uncached`, and `+oracle_negative` fails `HPD_FENCE_ORACLE_NEGATIVE` on the
first `%Error` line. Bounded sequential SAT proofs (`formal-05`, `formal-07`)
check `hpdcache_uncached` and `hpdcache_rtab` store-pending ownership and
reject a `head_q`-only RTAB mutant; MC8/scalar/SMT2 lint stays at zero
errors/latches (`73/75/76` UNOPTFLAT). Component/seam evidence only, not full
multicore RVWMO, RVFI or Linux boot qualification.

## Hyp8 - boot topology

`verif/regress/remote/hyp8/check_boot_dts.py` checks the compiled scalar,
SMT2 and four-core SMT2 trees, with and without Linux overlays. Local thread
numbers restart per core; CPU phandles and interrupt contexts follow global
hart order. Non-ISA evidence only, not an eight-hart Linux boot verdict.

## Hyp8 - ordered dual-store retirement

`verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv` S8/S9 cover the Part I
RV64 store and Zicclsm misaligned-access implementation boundary. A split
second store vetoes a dual pop; a present but wrong second TID stalls;
two ordered plain stores survive a coincident flush. Check the number,
order, addresses, byte enables and data of accepted writes. The isolated
MC8 runner `verif/regress/remote/hyp8/run_stq_zicclsm_leaf.sh` also
removes the second split veto as a negative control (`STQ_SECOND_SPLIT`).
These are store-buffer checks, not full RVWMO, RVFI or OS qualification.

## Hyp8 r114 - SC backoff response ownership

The existing D-cache bench adds controlled atomic replies with unrelated
payloads before and after the valid response. Ten cases cover SC.D and
both word halves of SC.W, success clearing the retry state, failure
increasing it, and LR/AMO.ADD replies leaving the SC exponent unchanged.
The `sc-backoff` selection in `run_hyp8_memory.py` runs these cases alone.
On the frozen r113 RTL, the returned SC result passes but
`SC_D_SUCCESS_MASK` fails; corrected r114 passes 44 focused checks and
334 full D-cache checks. All 11 whole-core smokes pass, and aggregate
scalar/SMT2/MC lint retains its prior warning totals with zero errors.
The canonical repository verification invocation has an ISS-step failure
on the upstream `smoke-cv64a6` target; full qualification remains open.

## Hyp8 r113 — accepted control-flow successor under override

`tb_g6lc_hyp8_linecheck` in `verif/tb/core/tb_g6lc_hyp8_control.sv`
connects the production frontier calculation to the real OV1 checker.
Branch, Jump, JumpR and Return retain their predicted successor; additional
cases cover empty consumption, 16/32-bit NoCF instructions, a branch
predicted not taken, accepted-tail priority and ignored unconsumed slots.
`hyp8-r113-linecheck-c2` passes 75 checks.
`G6LC_MUT_FE_FRONTIER_FALLTHROUGH` restores the prior calculation and fails
`G_BRANCH_OV1_TARGET`, producing the same erroneous `0xffffffff8011eddc`
restart as the kernel diagnostic. Aggregate scalar/SMT2/MC lint has no
errors or USERERRORs, and all 11 whole-core smokes pass.
This is targeted control-transfer evidence (`#_conditional_branches`,
`#_unconditional_jumps`); the corrected Linux witness remains a separate gate.

## Hyp8 r112 — Zbb zero and boundary operands

`verif/tests/custom/hyp8_h38_zbb_zero.S`, registered in the isolated
integration runner, checks CLZ/CTZ zero, CTZW/CLZW controls, and the
`orc.b/not/ctz` string boundary at seven/eight bytes (`#insns-clz`,
`#insns-ctz`, `#insns-clzw`, `#insns-ctzw`). The existing
`tb_g6lc_hyp8_alu` adds result-owner checks, one-hot sweeps and a
bit-position oracle for generic LZC widths 1–9/32/64 in both modes.
Remote r112 passes 19,508 leaf checks and 11 whole-core smokes.
H36/H37 are general ordering regressions and pass on the faulty baseline;
they do not establish a replay cause for issue 6. Full boot and physical
sign-off remain separate gates. See the redesign `analysis/r100/worklog.md`.

## Hyp8 r98 — focused occupancy and PMP-write checks

`tb_g6lc_hyp8_control.sv` plus isolated `run_hyp8_memory.py` leaves cover
registered LSQ credits and the extracted PMP write bank (`#memorymodel`,
`#pmp`). PMP tests sweep RV32/RV64, addresses, VS mapping, enable and locks;
they do not qualify complete CSR owner/permission behavior. The MSHR miter in
`verif/tb/l2/tb_g6lc_l2_units.sv` preserves FIFO/pop/attach/completion checks;
its timing-negative candidate is archived and original RTL restored.
Two restored `hyp8_h33_st_fwd.S`/`hyp8_h34_shift_dep.S` inputs preserve prior
store-forwarding and dependency smoke coverage. Receipts and open integration
limits: `build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/r98/worklog.md`.

## Hyp8 r44 timing-boundary checks — targeted evidence

These checks exercise the hypothetical redesign, not the production-core
qualification envelope. The source and run record is
`build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/implementation-log.md`
under r44 final verification; the design/timing comparison is in
`analysis/r44-caller-specialization.md` beside it.

| Architectural obligation | Test surface | Evidence and bounds |
|---|---|---|
| Integer load value/exception identity; store-to-load byte visibility | `verif/tb/core/tb_g6lc_hyp8_memory.sv`, `run_hyp8_memory.py` memory profile | `hyp8-r44f-memory`: 120 checks pass, including two eligible slots, partial forwarding, default selection and tombstone drain. |
| Memory-order violation identity and delayed verdict/event pairing | `tb_g6lc_hyp8_control.sv`, LSQ profile | `hyp8-r44f-lsq`: 2018 checks pass; independent scalar winner model, ten selected configurations across 1/2/3/8/10 leaves and one/two stages, ties, changing payloads, waits and flush. Not full RVWMO qualification. |
| Forwarded load data/user bytes survive export removal | Same control bench, D-cache profile | `hyp8-r44f-dcache`: +2 pipeline passes 290 checks; retained cases distinguish priority across groups and T1 snapshot from later slot reuse. The earlier live-T2 mutant fails. +0 still fails the same PMU-pulse check with pre-r44 memory RTL and remains unqualified. |
| Integer/FP source classification follows the held issue record | Same control bench, dispatch profile | `hyp8-r44f-dispatch-r2`: 115 checks pass after correcting out-of-range test TIDs and adding an oracle range check. Held FP/int records, partial-flush reoffer and full flush covered; same-lane pop/take coincidence not observed. Not F/D arithmetic or full OoO qualification. |

Final scalar/SMT2/L3 full-top lint passes with zero errors. These results
promote no ISA chapter, OpenSBI/Linux boot, timing sign-off or production
configuration status.

r45 adds (record in `analysis/r45-mmu-request-specialization.md`):

| Architectural obligation | Test surface | Evidence and bounds |
|---|---|---|
| Disabled shared TLB: miss arbitration, PTW request/return routing, flush quiet window | `tb_g6lc_hyp8_mmu` (control bench, `G6LC_HYP8_MMU_LEAF`), runner profile `mmu` | `hyp8-r45-mmu-r6`: 716 checks / 771 miter edges pass against the real disabled-table module over depths {2,3,64} x HYP_EXT {0,1}; negative control fails `MMU0_IRET_VALID`; depth-1 reference does not elaborate (unsupported geometry, new router checked alone). |
| SFENCE.VMA flush semantics (all / address / ASID / both, global pages, NAPOT, superpages) and flush-over-fill priority in the local TLBs | Same leaf, TLB section, entries {4,16} x stages {1,3} x HYP_EXT {0,1} | Independent fill/lookup/flush oracle plus the in-DUT old-form predicate miter. Exposed and repaired a latent PLRU update defect (replacement policy only). Not VVMA/GVMA qualification. |
| Load physical-address capture only under a live translation hit | `tb_g6lc_hyp8_memory.sv` section H | `hyp8-r45-memory-r3`: 129 checks pass; capture/hold/cancel/clear edges plus the retained capture invariant. |

## OoO coherence contract tests (2026-09-24; partial)

- `tb_g6lc_coherence_hub.sv` scenarios 10/11 reproduce atomic R-before-B credit release
  (OT1/OT4) and full four-bit ID-space response loss (OT16). `run_inval_review.py` with
  `REVIEW_HUB_LIFETIME=1` selects them; `REVIEW_HUB_LIFETIME_BEFORE=1` classifies retained
  failing baseline sources. Before/after tags: `ooocoh-hub-before-20260924-v2` and
  `ooocoh-hub-after-20260924-v1`; the existing 16-record regression also passes.
  Scenario 13 adds B-before-R and simultaneous B/R, held components and full credit reuse;
  `ooocoh-hub-all-orders-20260924-v1` passes the six-record OT1/OT4/OT16 sweep. Final legacy
  and signature seam tags are `ooocoh-hub-regress-20260924-v2` and
  `ooocoh-signature-hub-20260924-v4`.
- L2 HUM scenarios 32/33 cover same-edge refill/invalidation and pending-write service under
  repeated cache hits. The old mechanisms fail their named checks. `REVIEW_L2_FAIR_WRITES=1`
  enables the candidate policy; `ooocoh-l2-after-20260924-v5` runs the 64-record suite and
  small RR0/RR1 synthesis with that policy enabled. Earlier compile failures and a fairness
  fixture watchdog remain recorded, not relabeled as RTL evidence. The restored same-edge
  install defect (`REVIEW_L2_HUM_FAULT=install_snoop`) is detected in
  `ooocoh-install-mutation-20260924-v1`.
- `tb_g6lc_ooo_snoop_filter.sv` checks acquisition conservation, collision precision, port
  backpressure and reset/reinitialization. `run_sf_review.py REVIEW_SF_SIGNATURE=1` selects it;
  `REVIEW_SF_FAULT=1` removes acquisition writes and is detected. `REVIEW_SF_FORMAL=1`
  proves four properties to ten frames on two cores/two indices, reaches the conflict cover,
  and detects the checker negative. Tags `ooocoh-signature[-fault]-20260924-v1` and
  `ooocoh-signature-formal-20260924-v1`; `ooocoh-signature-area-20260924-v2` rechecks the
  byte-write/padded-word implementation with the same formal/cover gate. This is bounded
  reduced-geometry evidence.
- Hub scenario 12 (`REVIEW_HUB_SIGNATURE=1`) checks the three-core signature seam, held AW
  identity, read resumption and a target-oracle negative. It does not model cache-line data
  visibility or speculative instruction retirement. `REVIEW_HUB_SIGNATURE_BAD_CREDITS=1`
  tests the minimum-two-credit elaboration guard with `-Werror-USERERROR`; `-Wno-fatal` alone
  downgrades static `$error` on Verilator 5.008 and is not a valid guard oracle.
- `run_wt_coherence_review.py` checks the actual source-extracted WT return decoder as a
  combinational contract, RVA off/on with checker negatives. Before/after tags:
  `ooocoh-wt-return-{before,after}-20260924-v1`. Full WT adapter/fill-lifetime proof remains open.
- `run_smt_mixed_probe.py --self-test` checks nine verdict controls. Verdict version 2 requires
  early completion, transport success, result words, the checked checksum and no assertion
  errors. Solo mode is read from ELF data, not inferred from absent peer results.
  `SMP_REASSESS_DIR` validates the new instrument against a frozen run without rerunning RTL;
  `ooocoh-verdict-reassess-20260924-v1` retains input log/ELF identities.
- `run_ooo_coherence_gate.py --prepare <fresh.zip>` captures the scripts generated by the
  native lint/synth dry-run and every consumed source/header. Via the credential-cache remote
  gateway it executes those scripts in a new source-bound run directory, without shared-mirror
  synchronization. The default-target snapshot gates keep lint 8/54 and synth 32/5; standalone
  slang skips and full simulation/formal/integration remain separate gates.
  `ooocoh-gate-20260924-v5` also assembles both optimizer kernels with `-x assembler`; these
  fixtures contain GAS comments/directives, not CPP. The earlier default-CPP attempt failed on
  a comment beginning `# line` and is retained as v4. Assembly success is not execution evidence.

## Physical-validation continuation evidence (2026-09-24; qualification still open)

- Load producer scenarios 16–21 in `tb_g6lc_rtl_review.sv` use the real load unit and bypass
  queue. `FAULT_REVIEW_PHYSICAL=1` selects them in `run_ooo_fault_review.py`. They cover the
  uncertified forward, delayed PA versus successor head, saved hart/size, owning versus unrelated
  cancellation, permission fault, flush and token reuse. `ooocoh-load-physical-after-20260924-v1`
  has 12 matched outcomes; owner/address/cancel/forward mutations fail their named checks.
  The unmodified policy path has 60 matched load/cancellation outcomes.
- LSQ scenarios 25–35 (`REVIEW_RTL_PHYSICAL_LSQ=1` with `REVIEW_RTL_LSQ=1`) check physical
  aliases, ignoring AGU values as certification, WB retention, retirement release, two-hart masks,
  stale hart events, same-cycle PA/modification, byte-disjoint accesses, non-idempotent exclusion
  and delayed older-load aliases. `ooocoh-lsq-physical-v3` has 22 matched outcomes. Legacy
  one-/two-hart LSQ controls have 88 outcomes (`ooocoh-lsq-legacy-v3`). Only store aliases train
  memdep; snoops and load/load aliases must not masquerade as store-predictor evidence.
- `run_sbcommit_leaf.py REVIEW_SB_PHYSICAL=1` connects the real scoreboard and commit stage.
  Scenarios 7–10 check uncertified-head stalls, modification-cycle retirement exclusion,
  precise replay, exception progress and both-hart replay routing. `ooocoh-retire-physical-v1`
  has 8 matched outcomes; `REVIEW_SB_PHYS_MUTATION=pending|mod` restores each omission and
  is detected. The original 7 scenarios plus no-overwrite mutation remain passing. This runner
  now pins the corrected runtime and checks actual compiler dependencies.
- `g6lc_ooo_phys_props`, in the existing age property file, is selected by
  `FAULT_REVIEW_PHYS_FORMAL=1`: 12-frame positive proof, reached completed-load/snoop witness,
  checker negative, and `FAULT_REVIEW_PHYS_RETENTION=1` restored WB-time release failure.
  Geometry is four transaction identities, two load records and two hart identities; this is
  not an unbounded full-core or multicore memory-model proof.
- `tb_g6lc_wt_fill.sv` and `run_wt_coherence_review.py REVIEW_WT_FILL=1` use the real WT
  miss controller and live-extracted cache bus types. Baseline v2 reproduces in-flight and
  allocation-edge stale installs plus the invalidation/flush-port collision. Candidate
  `ooocoh-wt-fill-after-v2` has 32 expected outcomes across single-core legacy, OoO coherence
  and in-order multicore WT. Killed responses preserve their byte offset and drain; the next
  fill installs; all flush indices remain covered, including a diverted terminal cycle.
  A private hashed `split_var` control for the packed mem_data_o port preserves fatal LATCH/
  UNOPTFLAT gates without changing the old RTL or suppressing diagnostics.
- `ooocoh-active-core-gate-v3` elaborates and synthesizes a **single cva6 top** with the new
  mode active, using a private recorded integer-package override and the qualification define.
  Its configured NrCores value is two; it is not a two-core simulation. Lint/synth report
  24/1 warnings and zero errors. The initial run found 53 actual commit/flush loops; the
  pending-mask dependency was removed, not waived. `ooocoh-physical-core-gate-v3` preserves
  default-target warning baselines 8/54 and 32/5. No production package or shared mirror changes.
- The first legacy-age rerun stalled in the local Bun wrapper before any proxy output or RTL
  result; only that owned process was stopped. It is inconclusive, not a failed/passing RTL run.
  The fresh `ooocoh-age-legacy-formal-v2` run subsequently completed the 14-frame legacy age
  proof and its reached violation cover.

Full applied-notification/atomic coverage, global write publication, full-model/anchor/compliance,
physical timing/power and promotion remain open. These expected-failure controls are not a
substitute for those gates.

## Production-request review evidence (2026-09-24; promotion blocked)

- `ooocoh-self-pa-before-r1` detects truncation of a displaced self-invalidation to cache-index
  bits. `run_wt_coherence_review.py REVIEW_WT_SELF_ADDR=1` extracts the actual decoder, retained
  reset/update assignments and apply registers, then checks them against independent full-address
  expectations over six frames. `ooocoh-self-pa-after-r1` passes the proof, checker negative and
  high-address cover; `ooocoh-self-pa-mutation-r1` detects restored truncation. The original
  RVA0/RVA1 combinational decoder checks pass in `ooocoh-self-decoder-r1`.
- Hub scenarios 19/20 hold core BREADY low across eligibility changes and lower-slot reuse.
  Both fail with `HUB_B_STABILITY` in `ooocoh-b-stability-before-r1` and pass with their negatives
  in `ooocoh-b-stability-after-r1`. Scenario 24 checks same-original-ID B ordering across unequal
  invalidation completion; `ooocoh-b-order-before-r1` fails, the candidate passes. Restored lock
  and ordering omissions are detected by `ooocoh-b-lock-mutation-r1` / `ooocoh-b-order-mutation-r1`.
- `ooocoh-publication-before-r1` records three distinct failures: scenario 21 atomic R before
  invalidation, 22 missing cache0 atomic invalidation, and 23 a stale refill in the AW-to-W window.
  Scenarios 21/22/24 and negatives pass after repair (`ooocoh-atomic-order-after-r1`, six records).
  Scenario 23 is still a failing standalone hub contract, not a demonstrated full-cluster failure;
  the test's slave permits AR during stalled writes, which must be checked against real L2 rules.
  The current core axi_shim sets CACHE_MODIFIABLE, so scenario 22 covers the generic hub interface,
  not claimed cache0 atomic reachability from that particular producer.
- `ooocoh-lifetime-review-r2` has 42 matched outcomes at 1/4/16 slots, including the new B tests.
  The first rerun exposed an outdated scenario 13 assumption: cache0 atomics now own invalidations.
  Scenarios 10/13 start their independent response-lifetime phase after the defined delivery/settle
  interval; no ownership assertion was removed. Scenarios 14 and 21/22 independently enforce
  earliest delivery exclusion. The failed initial run remains `ooocoh-lifetime-review-r1`.
- New `REVIEW_HUB_SYNTH=1` builds a signal-driven hub wrapper, not a constant-stimulus testbench:
  broadcast and three-core signature candidates pass synthesis/check-assert in
  `ooocoh-atomic-order-after-r1` and `ooocoh-signature-review-r1`. The first wrapper compile failed
  on an unqualified enum name (`ooocoh-b-order-after-r1`); the name was qualified, not waived.
  This leaf scope is distinct from the existing single-core-top lint/synthesis archive gates.

- Composed hub+L2 (`tb_g6lc_coherence_l2`, `REVIEW_HUB_L2_COMPOSED=1`): profiles
  `small`/`mod-only`/`stalled`/`target` pass scenarios 0 (concurrent read during stalled write) and
  1 (write only) with `COH_L2_FINAL_VALUE` negatives (`ooocoh-composed-*-r6`, stalled `-r8` after
  a bench ready-hold fix); `no-l2` reproduces `COH_L2_STALE_VALUE`; `REVIEW_COMPOSED_FAULT=self-inval`
  restores it; `REVIEW_COMPOSED_SCC=1` passes `scc -expect 0`. Scope: hub + real L2 + modeled WT
  invalidation consumer; not a CPU/L1/firmware simulation.

- Scenario 25 `same_id_r_order` (`REVIEW_HUB_PUBLICATION_CASES=25`, lifetime set at 4/16
  credits): younger same-(core, id) AR withheld until the older RLAST, non-conflicting reads
  admitted, in-order drain; negative and `REVIEW_HUB_B_FAULT=r-order` fail with
  `HUB_R_ID_ORDER` (`ooocoh-r-order-after-r1`, `ooocoh-r-order-mutation-r1`).
- Inval-bus pointer/tail rewrites re-verified by the default leaf plan (10/10,
  `ooocoh-inval-hoist-r1`), the hub lifetime/regression sets and the promoted gate.
- `tb_g6lc_wt_amo_apply` (`REVIEW_WT_AMO_APPLY=1`, real adapter under `g6lc64_ooo_int2`):
  AMO_SWAP / AMO_CAS1 / AMO_LR return `DCACHE_INV_REQ` and raise the full-PA apply event;
  external-invalidation-coincident CAS orders external then self with `inval_ready_o` low while
  retained; negative `WT_AMO_APPLY`; mutation exempting AMO_CAS1 → `WT_AMO_INV_MISSING`
  (`ooocoh-amo-apply-r6`, `ooocoh-amo-apply-mutation-r1`).
- `tb_g6lc_coherence_credits` (`REVIEW_HUB_L2_CREDITS=1`, `REVIEW_CREDITS_MSHR`): hard bounds
  `ar_live <= 4`, `fills <= 4`; metrics for depth 2 and 4 (`ooocoh-credits-mshr{2,4}-*`).
- PMU group 2 events 5/6 compile through the perf leaf (`REVIEW_RTL_PERF=1`, 8/8) and the archive
  gates; the events have no directed counter test yet.

Promotion of `g6lc64_ooo_int2` followed the rights holder's acceptance of this review; no capacity
reduction or performance claim follows. Application acknowledgement on non-WT consumers, matched
firmware/compliance runs and physical gates remain deferred obligations.

## SMT2 secondary reset and boot observation (2026-09-25)

`verif/regress/remote/run_mc_int2_review.py` now carries a reset discriminator using the real
reset generator, functional clock gate and SMT PC bank (`REVIEW_MC_RESET_LEAF=1`). Six matched
records in `ooocoh-boot-reset-leaf-r1` cover initial-edge off/on, an explicit reset transition,
negative expected-address checking, two hart banks and gated/ungated clocks. The original
zero-initialized simulator recipe fails before release; `--x-initial-edge` supplies the missing
initial reset event. This is simulator fidelity coverage, not a new ISA implementation.

`REVIEW_MC_RESET_PROBE=1` recompiled the frozen generated C++ with the validated private runtime;
optional observer-on/off traces agree, and a real reset transition removes the secondary PC-zero
fault stream. `REVIEW_MC_INITIAL_REVIEW=1` rebuilds source with the fixed Makefile and no diagnostic
driver: its release-probe retirement hashes match the explicit-reset control. The same full-model
shared-line ELF still fails READY timeout after both cores boot. No full multicore, OpenSBI or
compliance closure follows. The old 127 classifications are incomplete, and ten classifier controls
now reject missing/duplicate/cap/failure banners and unvalidated soak encoding. See plan T7g.

`verif/tests/custom/multicore/mc_smt2_boot_release.S` is a retained failing completion probe:
all four software harts participate through CLINT MSIP writes/reads instead of cacheable flags.
`REVIEW_MC_BOOT_RELEASE=1` pins the rebuilt model and assembles positive/negative variants;
`ooocoh-boot-release-r2` times out on both, despite both cores retiring. Secondary release-clear
stores versus primary loads need boundary tracing; neither record is matched or PASS.

## Uncached WT freshness and MSIP byte lanes (2026-09-25)

- `run_wt_fixup_review.py`, `WT_FIXUP_NC=1`: 24 expected outcomes at queue depths 0/2/4,
  including non-cacheable addresses, cache-enable changes after acceptance, and full-queue ACK
  progress. The NC attribute is checked at its accepted-TX lifetime, not reconstructed at ACK.
  `WT_FIXUP_NC_FAULT=1` restores both exclusions' absence: 12 matched records detect retention
  and drain failures while cacheable/disabled-queue controls stay unchanged. Original cacheable
  fixup freshness regression: 16 matched outcomes. Artifacts `ooocoh-fixup-nc-after-r2`,
  `ooocoh-fixup-nc-mutation-r2`, `ooocoh-fixup-regression-r1`.
- `run_mc_int2_review.py`, `REVIEW_CLINT_LANE=1`: actual CLINT plus AXI interface, four MSIP
  slots on a 64-bit bus, RV32 and RV64 configuration controls, set/clear independence and R
  backpressure/ID checking. Original and `CLINT_LANE_FAULT=1` runs fail on the odd-slot lane;
  corrected positive/negative controls match (`ooocoh-clint-lane-{before,after,mutation}-r1`).
- Frozen `mc_smt2_boot_release.S` positive/negative ELFs now reach their intended opposite
  verdicts at cycle 775, with all-core retirement and no instruction-access faults, after both
  fixes (`ooocoh-nc-clint-int2-r1`). Earlier timeout records remain historical failures. This
  closes that directed boot/release check, not the still-failing cacheable READY handshake or
  stock OpenSBI/Linux/compliance qualification.
- Current-tree archive checks retain int2 lint/synth 24/7 and defaults 8/54, 32/5 warning
  baselines, with zero errors. Separate CLINT signal-driven synthesis and combinational-cycle
  checks pass (`ooocoh-clint-lane-synth-r2`; first wrapper's enum initialization error retained).
- The single-simulation-thread observer run has exact observer-off/on retirement equality for
  both probes (`ooocoh-visibility-single-r1`); it localized the stale READY to a locally served
  retained copy with no invalidation delivered. Closed below.

## Writer acquisition and retained-copy invalidation (2026-09-25)

- Hub scenario 26 `writer_acquisition` (`tb_g6lc_coherence_hub.sv`, OOO/NC=3): a write-only
  sharer is targeted by a second writer's invalidation; the writer itself and an unrelated core are
  not; reader acquisition control on a second index. Positive/negative 4/4 with scenario 12
  (`ooocoh-hub-signature-r2`); `REVIEW_HUB_B_FAULT=writer` restores AR-only acquisition and fails
  only scenario 26 (`ooocoh-hub-writer-fault-r1`). Hub lifetime 46/46, regression 16/16,
  publication 21/22 ±, synth, composed 4/4, credits 2/2 re-run green; standalone scenario 23
  remains the recorded open counterexample (`COH_BROADCAST` build, outside this change).
- `run_wt_fixup_review.py WT_FIXUP_INV=1`: 32 expected outcomes at depths 0/2/4 — drop after ACK
  and revive by a later same-word ACK, other-index retention, allocation-cycle precedence, in-flight
  suppression with TX progress, same-cycle suppression, refill-repair control, push/retire
  coincidence with a setup assertion (`ooocoh-wt-inv-r4`). `WT_FIXUP_INV_FAULT=drop|retain|count`
  each fail exactly their own assertion (18/18 each). Copy 16/16, NC 24/24 + fault 12/12, tag formal
  6/6 and sim 10/10 unchanged.
- Isolated int2 route (`ooocoh-mc-initial-r1`, overlay wbuffer/wt_dcache/hub/clint):
  `mc_shared_line_cross_core` SUCCESS at 1098 cycles with both cores retired; boot_release /
  boot_negative unchanged at 775. Observer run `ooocoh-mc-visibility-r2`: equal retirement hashes
  observer-off/on; invalidation to core 0 at 943 and its refill AR at 950 for `0x80090100`.
  Archive gates int2 24/7, defaults 8/54 and 32/5, zero errors (`ooocoh-gate-{int2,default}-r1`).
- Not covered: the other frozen multicore programs (still red, unchanged), in-order WT DI/anchor
  re-runs after the fixup-lifetime change, stock firmware/compliance, physical sign-off.

## Held-secondary verdict and current-tree OpenSBI (2026-09-25)

- `ariane_testharness.sv`: a test that ends while every silent secondary is still boot-held
  exits 125 with `[mc_verdict] HELD held_mask/retired_mask`; a released silent core keeps 127,
  a stopped core 126; `program exit code` is always printed. `run_mc_int2_review.py` verdict
  self-test 14 cases (HELD+scope '01' pass, HELD+scope '11' held-secondary, HELD+exit 5 fail,
  127 incomplete). `ooocoh-mc-initial-r2`: all 8 int2 expectations matched, including the
  `+mc_verdict_fault` control (`incomplete`, 127) and the probe (`timeout`, both cores retired).
- `REVIEW_MC_BUILD_ONLY=1` current-tree models (956 SV files identical to HEAD, C++/bootrom
  hashes compared): strict-dual OpenSBI passes on `g6lc64_smt2` (12,764,538 cycles) and
  `g6lc64_smt2_ooo_int` (10,704,402 cycles) with the frozen `opensbi-source-dual-v3-20260919`
  firmware (`ooocoh-smt2-osbi-r1`, `ooocoh-smt2ooo-osbi-r1`; experimental label, not the
  proxy-attested anchor). Prior green: 12,765,628 / 10,696,498.
- `run_opensbi_source_review.py` shape generalization: `SourceProfileVerdictTests` covers the
  4-hart/2-core oracle (every mark, every hart's progress, cluster verdict line, scope-less
  anchor form unchanged); `ariane-ooo-int2.dts` passes `dts_to_dtb.py` (plat_hc 4) and the
  Linux-binding validator (FAIL=0). The first two-core firmware run is a separate record.

## WT ACK-write hold, fixup phantom guard, AMO commit-head issue (2026-09-25)

- Root-cause instruments (kept): `run_mem_watch_probe.py` (filters `+smt_mem_watch` output of a
  long run to a small log), `[smt-flow]` lines now carry `scope=%m`, and the visibility mode's
  `+mc_vis_from/+mc_vis_until/+mc_vis_stuck=N` (per-channel, wbuffer, array-port, miss-unit,
  store-unit, store-buffer and commit-head stuck reports, once per stall). Discriminators:
  `ooocoh-int2-memwatch-r1` (`wt_word ... ack=0 denied=0` at the lost ACK write, later
  `wt_lookup hit=01 raw=…0002`), `ooocoh-int2-stuck-r3` (commit head `sd` never valid behind a
  full AMO buffer).
- WT leaf suites on the final wbuffer: `WT_FIXUP_INV` 38/38 incl. new scenario 7 (`ack_hold`,
  `ack_landed`) at depths 0/2/4 with negatives; mutations `besteffort` (pop regardless of grant)
  fails only scenario 7, `drop`/`retain`/`count` unchanged (`ooocoh-wt-inv-final-*`). Copy suite
  20/20 incl. `no_phantom_retire` in every scenario and new scenario 4 (VOID ACK coalescing into
  the head in its granted retire cycle); mutations `phantom` (guard forced true) and `retire`
  (coalesce guards removed, 4 sites) fail exactly their scenario; `capacity`/`bytes`/`export`
  still fail (`ooocoh-wt-copy-final-*`). NC suite 24/24; tag suite 6/6
  (`ooocoh-wt-tag-ackhold-r1`).
- IQ review scenario 10 `IQ_AMO_HEAD` in all four geometries with negative arms, 114/114
  (`ooocoh-iq-amohead-r3`); gate-removed mutation fails scenario 10 first
  (`ooocoh-iq-amohead-mut-r1`).
- csrbuf review scenario 5 `CSRBUF_PIPE` (issue→allocate latency: the credit read while a CSR
  allocates already excludes it) passes with its negative arm; reverted-credit mutation fails
  scenario 5 after scenarios 0–3 pass (`ooocoh-csrbuf-pipe-*`). The expanded current-source
  suite passes 20/20 expected outcomes (`ooocoh-csrbuf-boundary-r1`): scenarios 6–9 cover
  commit/allocation credit and address retention, cancellation concurrent with allocation,
  flush precedence over a full-table arrival, and rejection of unmatched commit credit.
  The in-order identity case remains included. `mc_csr_prologue.S` passes its 4000-iteration
  positive replay, but the original runner rejected the held-secondary negative result
  (`ooocoh-csr-prologue-r1`); this is not a qualified positive/negative pair and does not establish
  that trap context is necessary. The discriminating condition is pipelined credit reuse.
- CSR-fix archive results recovered after interruption: both OoO targets pass lint with 24
  warnings; their synthesis child processes end with rc=143, so neither is a synthesis pass
  (`ooocoh-csrbuf-gate-{int2,active}-r1`). Defaults complete at lint 8/54 and synth 32/5.
  The four-hart firmware run stops at 3,534,013 cycles with `outcome=incomplete` and
  `strictDualPassed=false` (`ooocoh-int2-osbi-r7`), before the previously failing sequence.
  Resumed archive r3 runs complete: int2 lint/synth 24/7 and active-core 24/1, zero errors.
  The full proxy/strict-verdict unit suite passes 75/75 under WSL; native Windows Bash-fixture
  path failures are retained as host-invocation failures, not RTL results.
- Shared-tohost completion: `REVIEW_MC_EXIT_LEAF` extracts the testbench selector and verdict
  equations; the original wiring fails secondary completion, and the repaired wiring passes
  60/60 outcomes at 1/2/4 cores (`ooocoh-exit-before-r1`, `ooocoh-exit-after-r1`).
  The full-model secondary-publisher variant of `mc_smt2_boot_release.S` times out before the
  repair and terminates positive/negative at 814 cycles afterwards. The primary-publisher pair
  remains 775 cycles (`ooocoh-exit-{secondary-before,secondary-after,primary-after}-r1`).
  Before/after secondary ELFs have different file hashes but identical disassembly; the firmware
  qualification uses the same frozen OpenSBI ELF, not a recompiled workload.
- Matched source-profiled SMT2 firmware passes on the repaired core RTL:
  `ooocoh-smt2ooo-osbi-csr-r1` at 10,701,925 cycles and `ooocoh-smt2-osbi-csr-r1` at 12,761,165.
  Both strict verdicts pass; both models remain experimental, qualification-only, not protected
  anchor replacements. The four-hart r8 trace has all payload marks but times out because its
  secondary completion was disconnected; that timeout is preserved. `ooocoh-int2-osbi-r9`
  strictly passes at 17,777,964 harness cycles with the same frozen firmware after testbench
  routing repair. All four supervisor marks and tohost success are present; retirements are
  472,120 / 652,285 / 14,942,663 / 412,622. Both current physical-core RVFI traces match r8's
  corresponding prefixes exactly (128,663,792 and 1,772,143,971 bytes). The strengthened
  exit oracle r2 passes 60/60 with scenario-specific failure markers. Scope: plan T7q.
- L3 under COH_OOO (plan T8a–T8d, 2026-09-26). Observer counters: `[mc_cache]` in the testbench
  `final` block (`l2_hit/miss/bypass`, `l3_hit/miss`, `dram_latency`), parsed by both remote
  runners; identity of the instrumented model against r9 is exact (`ooocoh-p0-osbi-d0-r1`,
  byte-identical traces, `l2_hit=0` over 948,230 requests). WT attribute leaf
  `tb_g6lc_wt_axi_attr` 36/36 with the nc-ignoring mutation caught (`ooocoh-p1-wt-attr-*`);
  composed hub+L2 scenarios 2/3 (sub-line service, post-write refetch) small/target ± negatives,
  self-invalidation fault control, 0 SCCs; `check_cfg` refusals 12/12 incl. both L3 packages as
  legal baselines; `g6lc64_smt2`/`g6lc64_smt2_ooo_int` strict re-runs match their frozen traces
  line-for-line (18,531,957 / 18,516,857). DRAM-latency instrument leaf `tb_g6lc_tb_dram_latency`
  20/20 at 0/7/40 (the vendor `stream_delay` serializes beats and truncates 40→8 — its runs are
  retained as invalid). Stack bench (`USE_L3`): scenarios 0–4 ± negatives, scenario 4 proves an
  L3 install + hit after an L2 eviction, L3-side fault fails scenario 3; credits with the L3 stage
  MSHR 4 = 16 service. Tag SRAM: HUM 78/78 both paths with identical metrics (scenario 41 = the
  stale-clear corner, buggy RTL fails `HUM_TAG_STALE_CLEAR`), tag miter with `L2TAG_MITER_CORNER`,
  deterministic dual-simulation flop-vs-SRAM equality at 512 B–8 KiB (`L2TB_EQ_TAGS`; a Yosys miter
  does not close on unpaired init — open), leaf sim/units/synth both paths, size review 32/32
  identical records. Full models: int2 (alloc) four-hart strict pass 18,675,595; int2_l3 pass
  19,341,802 (identical flop vs SRAM after the fix, `+l2_trace` 8.36M events equal); smt2_l3 pass
  14,300,834 exact both paths. Legacy pinned-reference `L2TB_MODE=equiv` is **red** (531 unproven,
  predates the retention repair) and is not whitelisted.
- L3 measurements and the write-update landing (plan T8e–T8g, 2026-09-27). Observer counters now
  include `l2_selfinv`/`l3_selfinv` (inval-match pulses that clear a live way) and
  `l2_wupd`/`l3_wupd` (resident-line write merges). Directed kernels (`verif/tests/custom/
  multicore/`, all with firing negative arms): `mc_l3_stride_scan` at 128 KiB/512 KiB/2 MiB
  measures where a non-inclusive L3 pays (only 512 KiB at DRAM latency 40: −6.1 %, ~4.6k L3
  hits); `mc_l2_write_read` was the write-update discriminator (6,060 purges / 8,192 stores)
  and under `L2WriteUpdateEn` reads back merged lines (selfinv 0, wupd 6,135, −36 % cycles at
  latency 40); `mc_pmu_l3` cross-checks PMU group-2 selectors against the TB totals. `mc_cbo_ewt`
  (M1a) is the end-to-end CBO discriminator: a `+mem_poke` harness write behind the
  caches, `cbo.inval`, then reads on the issuer and a peer hart — both must see the
  poked DRAM word; `cbo.clean`/`cbo.flush` must complete without disturbing it and
  `cbo.zero` still zeroes; the negative arm demands the wrong value and fails as
  designed (positive+negative green on int2, int2_l3, smt2, smt2_l3, smt2_ooo_int,
  stream8, server_math). The CMO engine leaf (`tb_g6lc_cmo_engine`) covers arbiter
  fairness, per-core ready backpressure, L2/L3 back-inval handshake with an inclusive
  victim collision, write-idle waiting, and dropped-core/dropped-level/early-done
  negatives; the WT leaf proves the CBO never reaches the wbuffer (mutation forwards
  it → stray byte write observed) with exactly one `rvalid`, and the HPDCACHE leaf
  proves the response hold. The composed bench's CMO scenario shows the resident line
  invalidated at every level with the next read missing at L2 and L3. The L2×L3
  geometry sweep (`run_cache_sweep_review.py`, 3×3 size points) elaborates everywhere with hits
  scaling monotonically. WU=1 leaf cases cover partial-strobe merge + memory read-back,
  multi-beat in-line writes, non-resident writes, ATOP/locked/nc exclusions, fill-race kill,
  and the composed `late_ar >= mem_b` contract; merge/tag fault controls fail as designed and
  `L2TAG_MITER_CORNER2` guards the `inv_clr` snapshot fold. Phase-5 qualification on the WU=1
  tree: int2 17,993,674, int2_l3 18,244,344 (ts0 flop-tag byte-identical), smt2_l3 13,814,448,
  smt2/smt2_ooo_int frozen-trace exact (12,761,165 / 10,701,925), latency-40 boots
  41,508,827 / 42,004,100 with the first boot-workload `l3_hit`. A `--threads 4` model build
  diverges from threads=1 at ~97.7 % of the trace — measurement-only, qualification stays
  single-thread (`SOURCE_REVIEW_ALLOW_THREADS` opt-in, recorded in provenance).
- T9b posted writes (`L2PostedWriteEn`): HUM scenarios 49-59 are the posted directed
contract — (a) same-line read miss holds until B (mutation `pw_r1` drops the R1 hold
→ `HUM_R1_FILL_LAUNCHED`), (a2) resident-line hit serves merged bytes immediately
(WU-required), (b) different-id same-line AW holds under `+mem_reorder_ids`
(mutation `pw_r2` → `HUM_R2_AW_ACCEPTED`, memory ends with the older value),
(c) same-id consecutive writes proceed with B order preserved, (d) full tracker
backpressures AW, (e) interleaved four-requester B routing, (f) NC-read burst
atomicity vs hit/serve, (g) same-id hit-vs-tracked-read hold (mutation `pw_r5` →
`HUM_DATA` per-id R reorder), (h) ATOP/lock keep the blocking path, (i) write
racing a same-line fill kills update eligibility while still posting, (j)
`l2_write_idle` tracks the drain. Matrix WU{0,1}xTAG_SRAM{0,1}xPOSTED{0,1}:
POSTED=0 metrics byte-identical to M1a (hashes `e0c8313b`/`c485eca3`); POSTED=1
hashes `a5ba46bc` (wu0) / `de33d621` (wu1), 92/92 and 108/108 records matched.
Composed hub+L2/L3 scenarios incl. CMO sc6 and HPDCACHE-shape sc7 pass under
POSTED=1 with `late_ar >= mem_b` and SCC 0; credits bench proves
fills+wtrk+rdtrk <= `CohMaxOutstanding` at OT4/OT8 (mixed-burst `wr_stall`
22->0 at OT8). Formal: `verif/tb/l2/formal/` — P1 same-line single-id, P2 B
conservation, P3 posted never enters `S_BYPASS_B`, bounded liveness; intended
mutations `mut_p1`/`mut_p3` fail (yices). Directed `mc_l2_write_read` at L40:
int2 518,507 / int2_l3 543,093 cycles (vs 526,714 / 559,492 M1a); strict boots
on every enabled package. T9c adds the hold-split observability
(`l2_hold_r1`/`l2_hold_r1_wu`/`l2_hold_r2`/`hub_aw_sc_collide` on `[mc_cache]`,
optional trailing fields so older lines parse) and the R1 isolator
`mc_store_load_new_line` (4,096 store→load fresh-line pairs on hart 0; all
four config×latency records matched, `l2_hold_r1`=0 — same-core ordering
serializes the shape upstream of the L2); the boot split itself is plan T9c.
T9e (M1d, downstream `WR_ID`): HUM sc51 is reworked — two posted writes to one
line from different slave ids under `+mem_reorder_ids` now pass with no R2
hold (memory sees one id); sc60 re-probes that contract expecting the second
write's value and zero `l2_hold_r2` cycles; sc61 holds a posted write behind a
same-line ATOP (different downstream ids). Fault controls: `pw_r2` is
retargeted to sc61 (leaked blocking AW → `HUM_ATOP_AW_ACCEPTED`); `pw_wrid`
drops the `WR_ID` retag on the forward path so memory Bs arrive on ids the
tracker cannot match — detected by the fail-fast B-routing assertion
("no live write-tracker entry") before the `HUM_WID_DRAIN` watchdog. Formal P1
moves to downstream ids; `hub_ar_hold` joins `[mc_cache]` (AR behind a
same-line live AW).
T9f (M3, frontend/window uplift): the SMT-restore switch-safety property lives
in two places — bounded formal `core/fetch_B/formal/g6lc_fetch_restore.sby`
(bmc yices depth 16, live `frontend` at NrHarts=2/FtqDepth=8/LoopBufEn=1,
PASS on the fixed RTL; `g6lc_fetch_restore.xml` 11 asserts, 0 failures) and the
directed leaf `verif/tb/core/tb_g6lc_fetch_restore.sv`, which additionally
checks the restore window is demanded exactly once (the M3 `SRC_RESTORE`
`arch_step` counterexample — a restore that reseeded the FTQ without stepping
the NPC cursor re-pushed the window and double-committed it). Mutant
`G6LC_MUT_FETCH_RESTORE_NOFLUSH` fails `FETCH_RESTORE_STALE count=2` as
designed. Directed IPC/PMU evidence (int2_l3, `PMU_G1`, pre/post ring-8→32):
`mc_l2_write_read`, `mc_l3_stride_scan` 512K, `mc_branchy`, `ooo_ilp_chain`,
`ooo_mem_dep` at L0 and L40 — all pos/neg arms matched
(`ooocoh-m3-{wr,scan512k,branchy,ooo-*}-int2l3-*-r6` and `*-pre-*` baselines).
The uplift was measured but **not adopted** (boots +21.7 % / +28.9 %,
`mc_branchy` +36.7 %): the knob ablation and `+misp_stats` recovery numbers
live under `ooocoh-m3abl-*` and are recorded in plan T9f.
- Visibility-model probes for this class (kept in `run_mc_int2_review.py`): `+mc_vis_stuck=N`
  stuck-handshake/commit-head reports, CSR exception and csr_buffer allocation/commit views,
  issue-port view within `+mc_vis_from/+mc_vis_until`. The review mode's directed cases still
  compare observer-off/on retirement; the firmware probe runs served localization only and are
  not qualification evidence.
- Archive gates after the wbuffer repairs: int2 24/7, defaults 8/54 and 32/5, zero errors
  (`ooocoh-ackhold-gate-*`); after the IQ rule: recorded in plan T7m.

## Current qualification boundary for misalignment and recovery

The results in the historical subsection below belong to its captured binaries, not the current
load_unit source (whose original fatal antecedents have been restored). Do not reapply the old
aligned-offset qualifications: they are tautological for the RV64 offset width. Replacement
properties must detect a missing precise exception, a faulting destination write and an accepted
cancelled completion; positive completion and wrong-expectation controls alone do not test them.

Stage32/33 tval checks currently allow zero unconditionally, while g6lc64_ooo_int sets TvalEn=1.
Make the expectation explicit per compiled configuration and keep a disabled-TvalEn control.
Stage34 additionally changes alignment/handler content/layout; it is not a strict single-cofactor
comparison. Preserve the frozen failing ELF, then create source-reproducible, disassembly-checked
layout variants and an independent request-lifetime oracle for same-VA refetch and kill overlap.
A failure in both backend modes does not prove a unique shared root cause or complete OoO safety.

Read-only recipe captures `stability-reassessment-work-ver-smt2-{loadcancel-v2,truezero-v1}-recipe-v1`
show that the old passing anchor includes the external split-counter.vlt compiler input and the
failing truezero model omits it. Reuse `run_pmp_transition_review.py` with its positive/reference-
negative/decoder-mutation controls; restore the complete pinned model recipe before firmware
requalification. For a protected-anchor run, `SOURCE_REVIEW_COMPILER_CONTROL` is now mandatory:
the runner refuses before simulator launch unless the control is supplied, exists, matches the
pinned sha256 and appears in the model's generated `verFiles.dat`; `SOURCE_REVIEW_ALLOW_MISSING_CONTROL=1`
waives the refusal but records `controlWaived` and forces `protectedAnchor: false`. Missing recipe
inputs must be detected before claiming a matched comparison.
No new simulation, proof or firmware PASS is claimed by this source/metadata review.

## S0 qualification-tooling regression boundary (2026-09-21)

`verif/regress/remote/test_testharness_proxy.py` covers compiler-control exact paths and hashes,
preflight refusal before simulator launch, streamed strict-store completion, dropped/extra/changed
reference lines, structured reference failures, and missing recipe evidence. Proxy regressions check
non-destructive overlap refusal and isolated concurrent Python outputs. These are tooling checks,
not extra ISA coverage. The retired LR reference contained a false write; the replacement checks
same-model replay only. LR read masks/address attribution and independent memory effects remain open.
Timing/SoC review: Python-only changes introduce no RTL timing, clock/reset, DTS or ISA change;
existing MIT attribution is retained. Remote final outcomes are recorded separately, not inferred
from these unit tests.

The parallel continuation repaired verification fixtures, not the core: dispatch scenario19 now
checks that a non-head CSR cannot issue, then advances the commit head before testing CSR_READ's
architectural result. Scenarios28/29 supply the correct head for CSR/LR late-result wakeup.
The restored commit-mirror defect is detected at the consumer-value assertion rather than setup.
`run_smt_drain_review.py` exposes pause_hint_i and the target's ZihintpauseEn in its live-port
synthesis wrapper; simulation controls and leaf synthesis pass. These do not close the outstanding
dispatch TID-reuse sequence or establish full-core all-FU/context ownership.

## T6b-4b: per-hart commit heads — leaves, mutations, measurement (2026-09-24)

`verif/tb/core/tb_g6lc_sbcommit.sv` (`run_sbcommit_leaf.py`): the mixed-geometry scoreboard wired
through a real `commit_stage`, a drained-geometry twin on the same stimulus. Scenarios 0-6: cross-hart
hole + one-cycle reclaim jump; full ring with a hole refuses allocation (`SBC_NO_OVERWRITE`;
`G6LC_MUT_SB_POPCOUNT_FREE` must fatal there); CSR head takes port 0 and suppresses the cross-hart
ack only on its ack cycle; exception head never acked; replay head routed to port 0 with
`commit_replay_o`; hart-A-only stream cycle-identical to the drained twin (`SBC_LEGACY_EQUIV`);
`A0 A1 B0 B1` — B0 commits cross-hart while A0/A1 are incomplete, then the A0/A1 pair retires in one
cycle. Translate-off invariants in `scoreboard.sv`: `SBC_PORT_HEAD`, `SBC_PROG_ORDER` (alloc-sequence
stamp), `SBC_P1_PRIV`, `SBC_P1_XFLUSH`, `SBC_P1_FLUSH`, `SBC_RECLAIM_WIN`, `SBC_NO_OVERWRITE`.
`tb_g6lc_rob.sv` (`run_rob_leaf.py`): out-of-ring-order tid frees keep `count_q` exact and re-anchor
the head; `G6LC_MUT_ROB_POSITIONAL_FREE` caught; `g6lc_ooo_rob.sby` PASS with 4 elaborated asserts
(the runner counts `$check` cells — a zero-assert PASS is an error). `tb_g6lc_rtl_review.sv`
store-recovery scenario 8 (`STB_HEAD_STALL`, nh2-ooo1): a non-head store's commit stalls
`commit_ready_o`, memory order stays head-first; csrbank scenario 4 (`CSRBANK_ACK_PORT`): a port-1
ack for hart 1 bumps only bank 1's `#minstret`. Full-core: mixed probe hart-1 checksum
`0x2d9e464b9adce718` exact with `cross_hart_port1_commits=24,086`, `hol_residual=26,215`
(head not presented on any port), `store_head_mismatch_stall=0`; drained/anchor probes cycle-exact;
OpenSBI dual-hart mixed 10,606,940, drained 10,696,498 exact, anchor 12,765,628 exact; integer
11/11 cycle-identical; FP 14 + 10 negatives; lint 8/54, synth 32/5. The first mixed model failed
the probe (`RES1=0x2`): a cross-hart port-1 retire on a full-flush cycle was refetched by the
peer-restart frontier — the `flush_i` gate and `SBC_P1_FLUSH` pin it. Leaf runners now pick the
deepest payload path deterministically (stale top-level copies in reused remote run dirs had
shadowed fresh sources twice) and every shipped leaf's `sources.json` was hash-checked against the
repo.

## T9d / M2: mixed residency promoted on `g6lc64_smt2_ooo_int` (2026-09-28)

All T6b evidence re-baselined on the eWT tree (`L2PostedWriteEn` era, post-`pmp_entry`
translate_off stabilization). Probe matrix (`ooocoh-m2-probe-*-r2`, threads=1): mixed
SUCCESS 3,103,699 (RES0=RES1=0x1, `h0_pp`=`h0_tlb`=0; `both_resident_cycles`=410,929,
`cross_hart_port1_commits`=21,977, `hol_residual`=25,993), solo 388,025, drained
overlay 3,018,235 and anchor `g6lc64_smt2` 3,221,052 all pass with zero witnesses.
Isolation negatives: `mut-stb-no-hart` fails `RES0=0x5` with `h0_pp`=213 (ping-pong
witness fires), `mut-ctrl-switch-degrades` fails on `t6b3_switch_keeps_commit_flush`
@193,987; `mut-lsq-no-hart` re-ran at the leaf (`g6lc_lsq.sv` changed post-T6b-3 —
`ooocoh-m2-lsq-leaf-r4`: `LSQ_HART_PASS`, `LSQ_XHART_STALL` inverted + mutant, synth
2,691 cells / 0 latches / 0 SCC); idstage/restart leaf negatives hash-gated (RTL,
bench and runner unchanged since T6b-3). Strict boots: mixed 10,556,456 strictDual
(`+smt_mixed_stats`: `both_resident_cycles`=60,914, `cross_hart_port1_commits`=4,851,
`hol_residual`=1,488); drained overlay exactly the final anchor — 10,702,679 cycles,
rvfi hart_00 sha256 `7e228d3acf599373`, 18,557,085 lines. Gates: smt2_ooo_int
28/0 + 2/0, defaults 8/54 + 32/5 at baseline; FO4 `sparse_smt_mixed_commit` ring 8
worst 31.0 ≤ 32 (scoreboard 30.5 / commit_stage 30.0 / store_buffer 31.0 / rob 8.0).
Legality now `SmtDrainedHandoff || NrCores == 1` define-free; multi-core mixed and
FP+mixed stay gated.

## T6b-3 exit: concurrent checked work, isolation negatives, first measurement (2026-09-23)

`smt_mixed_probe` (`verif/tests/custom/multicore/`, runner `run_smt_mixed_probe.py`): hart 1 runs
four integer kernels in S-mode under its own Sv39 root and folds a 64-bit checksum; hart 0 runs a
mispredict storm, a store-to-load replay storm, a timer-interrupt handler and a shared-page
ping-pong (a speculative peer store forwarded across harts would return the peer's id). Passes on
the mixed model (3,101,269 cycles), the drained model (3,013,247) and the in-order anchor package
(3,214,702) with the same checksum `0x2d9e464b9adce718`; hart 1's mixed commit stream equals the
solo run's for 64,998 records (0 mismatches) — value-exact and cycle-insensitive as the contract
requires. The probe found one more defect: the fine-grain switch override in `controller.sv`
degraded a same-cycle `mret` full flush to fetch/unissued-only, so a parked duplicate copy of the
`mret` (the frontend classifies xret as a jump-to-self and re-requests it) committed a second time
and cleared `mstatus.mpp` twice — fixed and caught by leaf `tb_g6lc_ctrl` (`CTRL_SWITCH_ERET`) and
assertion `t6b3_switch_keeps_commit_flush`. **Seven isolation mutations, 7/7 caught:**
`STB_NO_HART` (ping-pong mismatches 205), `BANK_ACTIVE_LSU_CTX` (hart 1 faults `mcause=15`),
`TLB_NO_HART_TAG` (512 TLB mismatches, checksum corrupt), `CTRL_SWITCH_DEGRADES` (assertion at
259,215), `LSQ_NO_HART` (leaf `tb_g6lc_lsq` `LSQ_XHART_STALL`), `DECODE_ACTIVE_IRQ` (leaf
`tb_g6lc_idstage`: peer lane takes M_TIMER), `NO_PEER_RESTART` (restart leaf `RESTART_PEER_MISP`).
Reachability boundary: the LSQ and decode-irq mutations are caught at leaf level only — at core
level the LSQ leak can only stall (`stl_data` is unconnected) and the irq collision never occurred
in 144 interrupts; `peer_restarts_caused=0` in every run. First measurement (T6b-4a): aggregate
IPC mixed 0.610 vs drained 0.569 (+7.2%), hart-1 kernel window 51,699 vs 57,161 cycles (solo
25,204), 652k both-resident cycles (21%), **390,763 head-of-line-blocked commit cycles (12.6%)** —
the T6b-4 target. Mixed OpenSBI profile 10,606,940 (the un-degraded flushes cost 4,114 cycles);
drained 10,696,498 and anchor 12,765,628 exact; lint 8/54, synth 32/5.

## Mixed-resident ownership completion and partial-flush peer restart (2026-09-23, T6b-3)

**First `SmtDrainedHandoff=0` pass of the protected dual-hart OpenSBI/HSM profile** on
`g6lc64_smt2_ooo_int` with `G6LC_OOO_SMT_MIXED_QUALIFY` (experimental provenance, never an anchor):
strictDual pass in **10,602,826 cycles** (drained: 10,696,498), `both_resident_cycles=60,711`,
`nonactive_commits=105,303`, retired 356,213 / 8,936,471, zero assertion hits. Before the fix the
same profile deadlocked at ~1.07M cycles: a hart-0 mispredict discarded hart 1's in-flight
`addi sp,sp,-16` (`0x80008c2e`), sp drifted +0x10, `ret` to PC 0, OpenSBI's console lock
self-deadlocked. Leaves: `csrbank` 12/12 (commit-hart perf/csr access, per-bank `_b` arrays),
`perf` 8/8 (two harts acking in one cycle → one increment per bank, per-bank inhibit, CSR read by
`csr_hart`), restart leaf `RESTART_PEER_MISP` (mispredict of hart 0 → hart 1's bank gets its decode
PC; mutation `mut_no_peer` fails) and `RESTART_PEER_DEEP` (peer entries only deep in the queue →
bank gets the deep PC; `mut_no_deep` falls back to the cursor and fails), fetch-queue cell 5/5 with
`IQ_OLDEST_H1` negatives; hold proof carries the fetch-frontier contract (PASS), token FTQD 0/4 and
redirect PASS, `g6lc_fetch_iq` bmc PASS (its cover mode is a pre-existing z3 timeout). Regressions
exact: integer probes ×10 + s11, FP suite 13 + 10 negatives, drained dual-hart 10,696,498, anchor
12,765,628; lint 8/54, synth 32/5; FO4 `sparse_ooo_issue` unchanged (no frontend source in that
fileset). Coverage boundary: the deep-queue interleaving never materialised in the spin-loop
profile — the leaf oracles carry it; the mixed profile is a firmware pass, not a Spike-compared
dual-hart trace.

## Per-access translation/privilege/PMP context (2026-09-23, T6b-2b)

`csrbank` leaf (`REVIEW_RTL_CSRBANK`, drained + mixed): LSU outputs follow `lsu_hart_i`, PMP pair
`lsu_chk_hart_i`, fetch outputs `active_hart_i`; drained WFI halts commit, mixed WFI parks only its
hart — 8/8, negatives `CSRBANK_LSU_ENTR`/`CSRBANK_WFI_HALT`. `tlb`/`stlb` leaves: same VPN+ASID
filled by both harts → each hart reads its own PPN under mixed, first-match sharing under drained
— 6/6 each with negatives. `mmuctx` leaf on `cva6_mmu` with a PTW memory model (gigapage leaves,
two roots): per-hart walks/hits, check-stage skew (hart 0 S-mode SUM=0 request followed one cycle
later by hart 1 U-mode → hart 0 still faults, hart 1 clean; mirror; translation-enable skew) — 8/8;
mutations `G6LC_MUT_TLB_NO_HART_TAG` (fails at `MMUCTX_WALK_H1`) and `G6LC_MUT_MMU_LIVE_CTX` (fails
at `MMUCTX_SKEW_H0_FAULT`). Regressions exact: integer probes ×10 + s11, FP suite 13 + 10 negatives,
dual-hart drained 10,696,498 (8,792,612 / 465,543), anchor 12,765,628; lint 8/54, synth 32/5; FO4
screens unchanged (single-hart profile — the mixed-mode PMP mux is one 2:1 level with a registered
select, not screened: no SMT2 param-map exists). First `SmtDrainedHandoff=0` probe stops at cycle
280 on the planted `perf_counters` attribution check (commit hart ≠ active hart) — T6b-3 start.

## Per-hart recovery plumbing (2026-09-23, T6b-2a)

`sbhead` leaf (`REVIEW_RTL_SBHEAD`): interleaved two-hart allocation/commit heads, ring wrap at
the commit pointer, hart with no entry → invalid; negatives fatal (6/6). Restart-bank leaf
(`tb_g6lc_restart`, `run_restart_bank.py`): a redirect for the inactive hart lands in its bank and
leaves the active restore unchanged; negative `RESTART_ARCH_PC`; fixture synth 0 latches.
`g6lc_fetch_hold` gains the `SRC_PEER` legs (peer restart fetched when no higher source; commit
wins the same cycle) — PASS; token and redirect proofs PASS. All firmware and anchor records
reproduce exactly (dual-hart 10,696,498; anchor 12,765,628 on `6b06ac40…`).

## Hart-owned memory ordering (2026-09-23, T6b-1)

LSQ fixture `HARTS=2` (`lsq/nh2`): scenarios 19–24 — a peer hart's unresolved older store neither
stalls nor forwards to this hart's load (19) while the same-hart one stalls (20); a resolved peer
store does not forward but forwards to its own hart (21); an older peer store resolving after this
hart's load read is no violation (22) while the same-hart one is, with the load's id (23); the
per-hart masks partition the unresolved mask (24) — each with an inverted negative arm, 88 records
matched (single-hart suite repeated at `HARTS=2` on hart 0). Dispatch `legal-smt` 30/31: a peer
hart's unresolved store does not block this hart's load, the same-hart one does. Store-recovery
`nh2-ooo1` 6/7: peer speculative store not forwarded, own store forwarded. Age formal PASS (5).
Unchanged: frozen int ELFs, s11, FP suite (cycle-identical), dual-hart profile 10,696,498, anchor
exact (`b08f9211…`), lint/synth baseline, FO4 within budget (`g6lc_lsq` 26→28).

## Integer multi-hart OoO legal (2026-09-23, T6a closure)

With the guard gone: rename nh2 10/10, dispatch `legal-smt` (no define) 14/14, `illegal-smt` now
the FP multi-hart refusal ('more than one hart is unqualified') and `illegal-fp` both refused; the
define-free `g6lc64_smt2_ooo_int` build (`1974a1aa…`) passes the protected dual-hart profile
strictDual in 10,696,498 cycles (8,792,612 / 465,543) — identical to the qualification build; lint
8/54 and synth 32/5 at baseline.

## Control-flow hold armed only by a pushed target (2026-09-23, SB=16 finding)

`g6lc_fetch_token_props.sv` gains, for `FTQD != 0`, the pin "a prediction that could not push its
target, with the hold down, does not raise the hold": FTQD=4 PASS with 5 asserts
(`t6a-token-ftqd4-hold-v2`), the pre-fix arming fails it at frame 5 (`…-mut-v2`), FTQD=0 unchanged at
4. Firmware: `ooo_fp_cancel_tid_reuse` on the `NrScoreboardEntries=16` qualification variant, which
timed out at 2M cycles with the frontend silent after the predicted back-edge at `0x80000380`
(`+fetch_win_trace`: last event `bpf=1 iqr=0`, then nothing), now passes Spike-compared in 5,279
cycles; stages 1/10/11 unchanged there; the ten frozen integer probes, s11 and the FP suite are
cycle-identical on rebuilt `FtqDepth=4` models; the `FtqDepth=0` anchor and `g6lc64_smt2_ooo_int`
models rebuild byte-identical (`f10a5a60…`, `3ffa73b7…`), so their results stand.

## Outranked branch resolution (2026-09-23, T6a finding)

`g6lc_fetch_hold` (bmc, live frontend, g6lc64_smt2 geometry) gains: a valid mispredict for the
active hart in a cycle with `ex_valid_i`, `eret_i`, or `set_pc_commit_i` for that hart, and no
same-cycle prediction, leaves `bp_tgt_q` unchanged the next cycle. PASS with 8 asserts
(`t6a-hold-outranked-v3`); the gate removed from `frontend.sv` gives a counterexample at frame 3
(`t6a-hold-outranked-mut-v3`). The originating evidence is the 14M-cycle flow trace of the dual-hart
profile: at cycle 10,584,078 `retire … pc=0x8000a10e drop=1 replay=1` and
`control flush=1 … mispredict=1 target=0x8000a124` in the same cycle, followed by retirements from
`0x8000a124` — the seven instructions from the replayed load to the branch were never re-executed;
139 earlier writebacks onto dead slots (`wb … pc=0x8000a116 issued=0`) were the same replay's
in-flight load returning late, harmless, and the in-order twin shows none.

## Non-idempotent load gate under OoO (2026-09-23, T6a finding)

`tb_g6lc_review_load_cancel` gains `NI=1` (the fixture's page declared non-idempotent) and scenarios
14/15 (`FAULT_REVIEW_NI=1`): a device load at the commit head with a non-empty store buffer requests
(unkilled tag phase) under OoO only when the committed queue is drained, never while committed stores
are pending, and never in order while the buffer is non-empty; negatives invert each expectation.
8/8 records on `ooo{1,0}-loads4-mmu1`; the 60-record load leaf is unchanged. The mechanism was read
off the 14M-cycle flow trace of the dual-hart profile (`t6a-flow14m-ooo-int-v1`): last real
retirement of hart0 at cycle 10,584,092, PC `0x8000a130` in `prints`, then no retirement and no drop
for 3.4M cycles, hart1 asleep in `sbi_hsm_hart_wait` since cycle 1,282,010.

## OoO under the drained SMT2 handoff (2026-09-22, T6a)

Two-hart leaf cells (`REVIEW_RTL_RENAME_SMT`, `REVIEW_RTL_RENAME_FP_SMT`, dispatch `legal-smt` with
`-DG6LC_OOO_SMT_QUALIFY` incl. the negative battery, `illegal-smt`/`illegal-fp` refusals) pass. The
protected dual-hart OpenSBI/HSM profile runs on the qualification-only `g6lc64_smt2_ooo_int` package
through `run_opensbi_source_review.py` as an EXPERIMENTAL model (`EXPERIMENTAL_TARGETS`,
`modelTarget` recorded, never an anchor): **timeout** at 14M cycles (8,728,674 / 458,082) versus
**pass** on the `OoOEn=0` overlay of the same package (333,402 / 8,931,687). A 700k-cycle
`SOURCE_REVIEW_FLOW=1` run counted 9,163 drained handoffs with the `ooo_switch_drained` witness
silent. The in-order anchor model built from this tree is byte-identical to the last exact anchor.

## FP OoO suite and the FTQ replay finding (2026-09-21, T5)

`verif/tests/custom/ooo/ooo_fp_ooo.S` stages 1–11 (`testlist_ooo_l3.yaml` `ooo_fp_*`,
`ooo_fetch_head_reuse_int`): cancelled fdiv/fsqrt under mispredicts (1, 9, 10), commit-order
fflags (2), FMA rs3 on a late producer (3), late-address and late-data FP stores with a younger fld
(4, 8), FS=Off precise trap (5), cross-class moves (6), NV on convert (7), and the integer twin of
stage 10 (11). `-DFP_NEGATIVE` inverts each final check. On the qualification build all FP stages
pass Spike-identically and every negative reports its id; the LSQ alias mutation is caught by
stage 4; the FPU owner mutation is inert at core level (leaf fixture catches it). Stage 10 exposed
the FTQ replay defect (tohost=10, one window per iteration lost); stage 11 reproduced it on
integer-only and in-order FtqDepth=4 models (livelock in order) and passes on FtqDepth=0 overlays.
After the fix: stage 10 passes, the livelock is gone, frozen integer ELFs are Spike-identical
(stage 20 −1 cycle), anchor exact, fetch cells and proofs (token also at FTQD=4) pass. The
remaining two-window loss in stage 11 was traced by a negedge-sampled VCD to prefetch responses
consumed as supply; after the `want_pf_q` fix stage 11 passes Spike-identically on in-order,
integer-OoO and FP FtqDepth=4 models, the ten frozen ELFs are cycle-identical, the FP suite and
its negatives are unchanged, `+fetch_kill_check` is silent, and the anchor is exact.

## OoO issue queue without compaction; fetch proofs repaired (2026-09-21, T4)

`tb_g6lc_review_iq` 10 scenarios × 4 geometries with negatives (the random scenario compares against
the age-ordered reference model), dispatch cells n2/mdp1, ten frozen `g6lc64_ooo_int` ELFs
cycle-identical to T3, protected anchor exact, lint/synth unchanged; FO4 before/after on the new
`sparse_ooo_issue` soak profile (`verif/sv-timing-tests/flists/sparse_ooo_issue.f`).
`core/fetch_B/formal/g6lc_fetch_hold.sby` passes again (7 asserts) after the harness took stimulus
through ports, connected the SMT ports under an explicit `no restore while redirect_pend_q`
assumption, exempted the same-cycle architectural supersede from the held-target check and added
`redirect_accept` as a release leg with a re-acceptance-keeps-pend assert. `g6lc_fetch_iq.sby` bmc
passes (9 asserts) with the payloads constrained to agree per slot on the CF class; its cover task
still times out under z3 (pre-existing).

## Fetch token and precise misalignment (2026-09-21, T3)

`core/fetch_B/formal/g6lc_fetch_token.sby` (abc bmc3, depth 10, 4 asserts) proves against the live
frontend, with an independent I$ ledger in the properties, that every taken response is the
outstanding, unkilled request's; `run_fetch_formal.py REVIEW_FORMAL_TASK=g6lc_fetch_token` runs it
and `REVIEW_FORMAL_TOKEN_MUTATE=1` removes the take gate and must yield a counterexample. The
frozen stage-32 layout pair and stages 32/33/34 pass Spike-compared on `g6lc64_ooo_int`.
`tb_g6lc_review_load_cancel` scenario 13 (`FAULT_REVIEW_LEAF=1`, OoO and in-order, MMU on, TvalEn
on) drives a misaligned LW, models the data cache's dummy rvalid on kill, and checks a single
exception completion with cause 4 and the faulting tval; `FAULT_REVIEW_MUTATE_MISALIGN=kill|ex`
must be caught (by the `misaligned_entry_excepts` property and by the fixture respectively).
Fetch queue/synth cells unchanged. Open, pre-existing: `g6lc_fetch_hold.sby` and `g6lc_fetch_iq.sby`
(bmc) fail on HEAD before T3.

## CSR table, store reservation and load bypass (2026-09-21, T2)

`tb_g6lc_review_csrbuf` (`REVIEW_RTL_CSRBUF=1`): younger-first CSR issue with in-order address
lookup, ready as table credit, cancel drop, flush, and the in-order depth-1 identity; positives and
negatives. `tb_g6lc_review_iq` scenarios 5–9: unresolved-store gate, dispatch-time bypass, resolved
store passes, younger store issues before an older not-ready store, CSR issues off-head while
SFENCE waits. `tb_g6lc_review_lsq` 0 and 18: store entry held to commit, unresolved mask. Dispatch
3/6/8/19 rewritten to the new contract (store made unresolvable through a busy base register;
`MDP` flips the expected verdict). Firmware (`testlist_ooo_l3.yaml`): `ooo_mem_bypass_late_store_addr`
(stage 35, replay observed as `drop=1 replay=1` then retirement), `ooo_mem_bypass_disjoint` (36),
`ooo_csr_no_flu_freeze` (37); `MEM_ORDER_NEGATIVE` builds fail with exit 3/3/1. Frozen stages
4–31, ILP and memdep remain Spike-identical; 32/33 still abort on the reverted misalignment
assertion (T3).

## Age key and alias validation (2026-09-21, T1)

`tb_g6lc_review_lsq` scenarios 12–17 (`REVIEW_RTL_LSQ=1`, 18 positives + 18 negatives): violation
reported for a load resolved before an older overlapping store, none for a younger store, wrap
across the tid window, oldest of two offending loads, byte-disjoint same word, and same-cycle
store/load address arrival. `core/ooo/formal/g6lc_ooo_age.sby` (abc bmc3, depth 14, 74 asserts)
proves the age key equals allocation order under the scoreboard window model, the scan is complete
and sound and reports the oldest load; `run_ooo_fault_review.py FAULT_REVIEW_AGE_FORMAL=1` repeats
that with yosys-sat (prove, reachable-violation cover, `AGE_FORMAL_MUTATE=1` removed-scan
counterexample). Formal runs must show a nonzero assert count: the first runs, and the pre-existing
ROB task, had elaborated zero assertions because `-DFORMAL` was missing. Full-core controls:
integer-OoO frozen ELFs match Spike rows exactly, protected in-order anchor unchanged.

## FP result ownership after transaction-ID reuse (2026-09-21)

`tb_g6lc_review_fp_lifetime` in `verif/tb/core/tb_g6lc_rtl_review.sv` drives the real `fpu_wrap`,
`controller` and `scoreboard` with decoded allocation and single-cycle ALU/commit stimulus. Run it
through `run_ooo_fault_review.py` with `FAULT_REVIEW_FP_LIFETIME=1`, `FP_LIFETIME_NSB={8,16,32}`,
`FP_LIFETIME_STANDARD_RECIPE=1` (the Makefile full-model warning recipe; `unoptflatGate: open`),
`FP_LIFETIME_EXPECT_CANCEL=1` for the repaired contract, `FP_LIFETIME_MUTATE_CANCEL=1` for the
restored-defect control, `FP_LIFETIME_OOO=0` for the in-order control and `FP_LIFETIME_DIVIDER=1`
to drive the real `mult`/`serdiv` path (DIVU `2^62/2^38`, replacement `2^63/2^38`). Before the
repair the selective-cancel scenario returned the cancelled FDIV/DIVU result under a reused ID at8
and16 slots;32 slots drained before reuse and therefore does not exercise overlap. After the repair:
normal, full-flush, selective-cancel, same-ID replacement, full-flush-then-replacement and
older-survivor scenarios match with negatives detected, and both mutations reproduce the stale
completion. The replacement scenarios wait for `ready` like the issue stage does, so a request
pulsed into a busy divider is not covered. Strict
`-Werror-UNOPTFLAT` builds remain blocked by existing scoreboard and vendored FPnew loops; that
structural gate is open, not waived. No full-core reachability or FP+OoO guard promotion follows.

## FP on the OoO path — owner proof and four-hart residency (2026-09-29, T9g/M4)

The owner-retention protection that was inert at core level is now proven at the writeback
seam: `core/ooo/formal/g6lc_ooo_fp_owner.sby` binds `fpu_wrap` + a dispatch-side stimulus —
bmc depth 24 (≥ the S2 reuse window) PASS, cover witnesses PASS, and the
`G6LC_MUT_FP_NO_OWNER_LIVE` mutation (owner-live compare dropped) fails at step 2
(`mut_owner`). The simulation witness is the S2 leaf `tb_g6lc_review_fp_lifetime` rerun on
the M4 tree: all positive/negative scenarios match, and `FP_LIFETIME_MUTATE_CANCEL=1` is
detected (`FP_OWNER_CANCELLED_RESPONSE`). The four-hart directed test
`verif/tests/custom/multicore/mc_fp_smt.S` runs on the FP-enabled `g6lc64_ooo_int2_l3` model:
each hart fills f0–f31 with a hart-unique pattern and a unique `fcsr`, forces drained
sibling handoffs with an in-flight `fdiv.d`/`fsqrt.d`, issues FP loads on a line the peer
core is writing (COH_OOO replay), then re-verifies registers/fcsr/`mstatus.FS` per hart;
the negative arm mutates the expected pattern and is detected (anchor **3,831 cycles** since
the FP-3 `ooo_drained` conjunct, was 3,777). `-DMC_FP_SMT_NHARTS=8` releases harts 4–7 and
parks them so the all-cores-retired verdict is reachable on `g6lc64_ooo_server` (pass 7,062
cycles, negative detected); the default image is byte-identical. The Spike-ordered FP suite
(`ooo_fp_rename` incl. recovery/status arms, `ooo_fp_ooo` stages 1–11 positives and
negatives) runs retirement-exact on the same model in single-active-hart mode
(`FP_REVIEW_ACTIVE_TRACE`/`FP_REVIEW_HELD_OK`/`FP_REVIEW_PARK_FILTER` — the parked sibling's
compressed/32-bit mixed park loop is filtered from the comparison and the `mc_verdict`
held-secondary fold code 125 is decoded via the `program exit code` line). On the
`g6lc64_ooo` SB=16 overlay the historical stage-9 hang does **not** reproduce:
`ooo_fp_cancel_tid_reuse` completes in 5,279 cycles Spike-exact.

## FP on the mixed-residency path — per-hart frm/fflags/FS (FP-2)

The two-hart directed test `verif/tests/custom/multicore/mc_fp_mixed.S` runs on the
qualification-only FP variant of `g6lc64_smt2_ooo_int` (one physical core, two
co-resident SMT harts, `SmtDrainedHandoff=0`, built with
`+define+G6LC_OOO_FP_QUALIFY`). Phase A: hart 0 sets `frm=RTZ`, hart 1 `frm=RUP`, and
both loop `fadd.d(1.0, 2^-60, DYN)` so the peer's ops issue inside each other's active
windows — hart 0 must get `0x3FF0000000000000`, hart 1 `0x3FF0000000000001` every
round. Phase B keeps hart 0 accruing NX while hart 1 clears `fflags` and runs exact
ops (reads back 0). Phase C has hart 1 set `mstatus.FS=Off`, take exactly one
illegal-instruction trap (`mcause=2`, handler advances `mepc`), restore FS=Initial,
then read FS=Clean with no further FP op while hart 0's concurrent FP stream ends
FS=Dirty and takes no trap. Distinct raw tohost codes identify each hart-specific
failure (5/7 frm, 9/11 fflags, 13/15 trap count, 17/19 FS readback, 21 barrier);
`ORACLE_NEGATIVE` flips hart 1's expected rounding result (code 3). The review
mutation `G6LC_MUT_FPU_ACTIVE_FRM` (scalar active-hart frm restored) fails with
hart 1's code — the detection doubles as the co-residency witness. Runs via
`REVIEW_MC_DIRECTED_SRC=mc_fp_mixed.S` on `run_mc_int2_review.py`
(`REVIEW_MC_MARCH=rv64imafdc_zicsr`, `REVIEW_MC_MABI=lp64d`, mask `11`).

## I$ refill survives a killed stream — SMT switch storm after fence.i (T17)

`verif/tests/custom/multicore/mc_icache_switch_storm.S` is the witness for the
`g6lc_icache` rule that a refilled cacheable line is installed even when the
requesting stream was killed (`MISS`/`KILL_MISS` → `cache_wren = ~nc & ~flush_d`; only
a pending I$ flush, i.e. fence.i semantics, forbids it). Spec anchors: Zifencei
(`#ext:zifencei`, `#zifencei-ff` — fence.i synchronizes the instruction stream with
prior stores; it does not forbid caching the current memory image) and the WFI/CLINT
hart-release conventions already used by `mc_fp_smt`. `MC_ICS_NHARTS` participating harts (default 2 = both SMT threads of core
0; hart 0 writes `msip[1..N-1]` so the siblings are seen by the selector at once and
the secondary cores leave their boot gate; harts `>= N` park in WFI) rendezvous on an
`amoadd` barrier, execute `fence.i`, then each walks a straight-line region of 96
64-byte-aligned blocks (6 KiB = 384 distinct 16 B I$ lines, 16 instructions each,
`.option norvc`) folding an order-sensitive checksum (`s0 = 3*s0+n+H; s1++; s0 ^= s1;
s0 ^= s0>>7; s0 += s0<<13`), then compares checksum and block count with the
assembly-time constants; the fence.i + walk repeats 4 times. Even harts walk `region0`,
odd harts `region1` (16 KiB further); `-DMC_ICS_SHARED` sends every hart through
`region0` (the OpenSBI `_reset_regs` shape). Raw tohost codes: 1 pass, 3
`ORACLE_NEGATIVE` (odd harts' expectation flipped), 5/7 region0/region1 checksum, 9/11
block count, 13 barrier timeout, 15 unexpected trap. Discrimination on the pre-fix
server model (`ooocoh-t16fix-build`, `3ee0184c…`): the two-hart arms complete (an
L2-hit refill returns inside the switch cadence), while `-DMC_ICS_NHARTS=8` (all four
cores contending through the hub, mask `1111`) stops every core at the first region
line after the fence.i — `[mc_verdict] FAIL: a core ran and then stopped retiring`,
exit 126, the I4dp boot's shape; the fixed model passes both. Runs via
`REVIEW_MC_DIRECTED_SRC=mc_icache_switch_storm.S` with
`REVIEW_MC_MARCH=rv64imafdc_zicsr_zifencei`, `REVIEW_MC_MABI=lp64d` and
`REVIEW_MC_DIRECTED_TOHOST_ADDR=auto` (the regions push `tohost` past `0x80001000`);
masks `01` (2 harts), `11` (int2_l3, `-DMC_ICS_NHARTS=4`), `1111` (server, 8 harts).

## Store-to-load forwarding: lane granularity and translation (2026-10-14, T31/T32)

`ooo_mem_min.S` stages 47 and 48 are registered as `ooo_wide_load_over_narrow_stores` and
`ooo_store_forward_through_translation` (`testlist_ooo_l3.yaml`). Spec anchors: Part I
`#sec:rvwmo` / `#sec:memory-model` (a load returns the value of the latest store to each byte
in program order — "load value axiom"), Part II `#sec:sv39` (data accesses are translated once
`satp.MODE != Bare` or `mstatus.MPRV = 1`). Stage 47: a doubleword load over eight in-flight byte
stores, then over a halfword and a word at +2/+4 of the same lane, then an older late-data `sd`
under younger `sb`/`sh` — every byte must come from its youngest older store (pre-fix: byte-exact
STQ matching missed the +2/+4 stores, exit 3, RTL 58 vs Spike 101; post-fix 101/101). Stage 48:
`MPRV` data translation at an Sv39 alias with VA ≠ PA, a late-address head load, a younger store to
a stack slot and a youngest load of the slot — the load must forward from the speculative store
(pre-fix: the virtual STQ key never matched the physical store key, the load parked in
`WAIT_PAGE_OFFSET` behind a store that could not commit, 2 M-cycle deadlock; post-fix 82/82 in
1,100 cycles). Both shapes came straight from the Linux boot (`printf_spec` bitfields,
`sched_clock_noinstr`'s prologue/epilogue pair).

## Load-unit liveness under a speculative store match (2026-10-14, T33)

`ooo_mem_min.S` stage 49 is registered as `ooo_partial_forward_no_lu_hold`
(`testlist_ooo_l3.yaml`). Spec anchor: Part I `#sec:rvwmo` (progress — every instruction
eventually retires; the memory model allows a load to be re-executed as long as the value it
retires with respects the load value axiom). Shape: a late-address head load, a younger word
store into the low half of a stack slot, and a youngest doubleword load of that slot; the last
load cannot be forwarded (partial coverage) and parks on a store that cannot commit before
the head retires. Pre-fix the load unit was held and the core deadlocked (2 M-cycle cap, exit
126); post-fix the load unit hands the parked load back after a 64-cycle dwell and the
scoreboard refetches it at commit — pass Spike-exact 53/53 in 1,007 cycles. Stage 48 (full
coverage, translation) must still pass by forwarding, not by replay.

## A store cancelled during its translation must be dropped, not pushed (2026-10-15, T35)

`verif/tb/core/run-stq-cancel-ptw.sh` → `tb_g6lc_stq_cancel_ptw.sv`: `lsu_bypass` + `store_unit`
(with its `store_buffer`/`amo_buffer`) in the OoO shape, the MMU replaced by `dtlb_hit_i`/`paddr_i`
driven from the bench. Spec anchor: Part I `#sec:rvwmo` (a store that does not retire must not
become visible — not to forwarding, not to memory). The mechanism is the `+stq_trace` window of
the server1 boot: the scoreboard's cancelled mask names a tid only until the cancelled entry is
commit-dropped, while a store in `WAIT_TRANSLATION` outlives that window behind a PTW; the store
unit then pushed it when the walk completed, under a tid whose slot was free (the
`ooo_spec_entry_live` stop) or re-allocated (a ghost store that would commit with the new
occupant, plus a writeback into it). S1: store tid 3 misses the DTLB, is cancelled for three
cycles, the mask clears, the translation completes 8 cycles later → **no push, no writeback,
request consumed** (`STQ_CANCELLED_NOT_PUSHED`, `STQ_CANCELLED_NO_WB`, `STQ_CANCELLED_POPPED`);
S2: the same shape uncancelled → pushed and written back once (`STQ_LIVE_PUSHED`, `STQ_LIVE_WB`);
S3: a store queued behind a waiting one in the bypass and cancelled meanwhile is dropped when it
reaches the head (`STQ_QUEUED_CANCEL_DROPPED`). Positive 9 checks; `+oracle_negative` must fail;
`+define+G6LC_MUT_STQ_NO_STICKY_CANCEL` (mask consulted at push time only, the pre-fix shape)
fails `STQ_CANCELLED_NOT_PUSHED` with `pushes=1 (tid 3) wbs=1 (tid 3)` — the ghost. The system
witness is the server1 Linux L1 past cycle 76,935,847 on `ooocoh-t38-server1-pgo-build`.

## A store fault pops the LSU bypass once (2026-10-16, T40)

Same leaf, scenarios S4/S5 (`tb_g6lc_stq_cancel_ptw.sv`): a store accepted with a DTLB hit whose
translation exception lands in `VALID_STORE` must not pop the bypass again — the counter stays 0,
`ready_o` returns, the store is written back with the exception and not pushed, and the LSU takes
the next store (`STQ_EX_VALID_STORE_NO_DOUBLE_POP`, `STQ_EX_WB_NOT_PUSHED`, `STQ_EX_LSU_ALIVE`);
the same exception while the request waits in `WAIT_TRANSLATION` pops exactly once
(`STQ_EX_WAIT_POPPED_ONCE`). Spec anchor: Part II `#sec:sstatus`/exception precision — a faulting
store traps once and leaves no architectural side effect; the implementation invariant under
test is the LSU request queue's occupancy. 15 checks pass; `+define+G6LC_MUT_SU_EX_POP_ALWAYS`
(the upstream unconditional pop) fails `STQ_EX_VALID_STORE_NO_DOUBLE_POP` with `byp_cnt=3` —
the state the `+hang_dump` probe printed on the boot (`bypass cnt=3`, both entries invalid, the
head load `ready=1 issue_ack=0`, `lsu_ready=0`). System witness: the ooo L1 past `uname -a` to
`G6LC_LINUX_SHELL` on `ooocoh-t42-ooo-pgo-build` (owed).

## WT dcache fixup queue: a pass finishes on the entry it started on (2026-10-16, T37)

No leaf yet (owed): the witness is the `+smt_mem_watch` window on the L3 boot — the `sw` of
`0x5be0cd19` to `0x818cb608` (be `f0`) allocated at 428,672,409, a false-miss tag check at 414,
the ACK at 415 pushing it to the fixup queue's bypass slot while the FIFO head was mid-pass,
`wt_inval idx=60 ways=40` at 418 (the head's way, the bypass word's index), the `lw` at 425
hitting way 3 with `raw 0x000000001f83d9ab` and `forward=0` — and the live oracle over the
repeated L3 run on `ooocoh-t42-ooo-pgo-build`: the two blake2s `lw`s (retire ≈ 330.35 M) must
read `0x5be0cd19` / `0x0` and the run must pass 701 M cycles with 0 stored mismatches. Stage 53
of `ooo_mem_min.S` (the blake2s copy-loop shape, bare mode) is the negative: 153/153 Spike-exact
on t38/t41/t42 — the shape alone does not fill the queue and time the push into the head's pass.
`G6LC_MUT_FIXUP_SEL_DRIFT` restores the pre-fix shape for a future leaf. **Verdicts landed:** the
L3 live oracle on t42 passed the blake2s point (retire 330.35 M) and ran to procd's preinit with
0 stored mismatches of this class; the invariant `fixup_pass_entry_stable` (a fixup write or
invalidation acts on the entry whose tag check produced `fixup_hit_oh_q`) now lives in
`gen_fixup_queue`, and the model built with the mutation (`ooocoh-t43m-ooo-pgo-build`) fires it
at cycle 97,365,899 of the same boot — the pre-fix drift is frequent, the blake2s instance is
the one whose dropped word was read back.

## Page-fault tval and the dead walk (2026-10-17, T42)

Stage 55 of `ooo_mem_min.S` (`ooo_pagefault_tval`): with data translation on (MPRV, Sv39
identity gigapage) four loads fault — an unmapped VPN2, a pointer chain to an invalid leaf,
MPP = U against a supervisor-only page, MPP = U through the invalid leaf — and the handler
requires `mcause == 13` and **`mtval == the faulting VA`** each time (106/106 Spike-exact on the
pre-fix and fixed models: tval is right whenever the walk is the requester's own). Spec anchor:
Part II `#sec:mtval`/`#sec:stval` — on a page fault the trap value register holds the faulting
virtual address. Stage 56 (`ooo_dead_walk_no_foreign_fault`): a wrong-path load through an
invalid leaf, cancelled the cycle its walk starts, then a live load behind it on a cold DTLB; the
handler fails on any trap (165/165 Spike-exact — the leaf does not yet time the live request
into the dead walk's fault; the `+mmu_trace` window on the pre-fix L1 boot does:
c=477,251,244 a wrong-path **store to VA 0** starts the walk, c=477,251,281 the live user `ld`
(`vaddr_q=0x3f95f16f90`) is the registered requester when it faults, `cause=13 tval=0
ex_ptw=1`). The fix (`cva6_mmu.sv`: a PTW fault is reported only when `update_vaddr` and
`lsu_vaddr_q` share a page) is verified by the L1 `/init` on `ooocoh-t46-ooo-pgo-build`
running `cat /proc/cpuinfo`, `/proc/loadavg`, `/proc/stat`, `free` and the shell with no
signal, where the pre-fix model killed `cat` with `SIGSEGV at 0x0`. `G6LC_MUT_MMU_PTW_FOREIGN`
restores the pre-fix branch for a future leaf that lands the timing.

## Two AMOs to one word — the valid-bit write of an invalidation (2026-10-16/17, T43)

Stage 54 of `ooo_mem_min.S` (`ooo_amo_or_then_swap`): `amoor.d.aq` (0x800 → 0x801), the
boot's ~50-cycle gap, a second AMO (→ 0x800), then `ld` must read 0x800, plus the pair back to
back; 48/48 Spike-exact on t42/t46/t47b — the bare shape does not create the coincidence. Spec
anchor: Part I `#sec:amo` — AMOs are atomic read-modify-writes and a later AMO's value is what
subsequent loads observe. The system witness is the `+smt_mem_watch` window `l3watch3` (t45):
`wt_amo_req op=AND` at 713,884,690, then at 693 the missunit's all-ways invalidation
(`wr_cl_we=ff`) coinciding with an unacked fixup `inv_req` printed `wt_inval … ways=ff
valid=f7 explicit=1 ack=0` — seven ways validated with the line's tag — and the `c.ld` at
713,885,561 hit them all (`hit=f7`, `raw 0x801`). The invariant `missunit_vld_write_own_bits`
(`wt_dcache_mem.sv`: a missunit line write writes its own valid bits, at most one way) is the
leaf-level check; `G6LC_MUT_VLD_WDATA_INV_PRIO` restores the pre-fix mux. **Leaf
`verif/tb/uncore/tb_g6lc_wt_mem_vld.sv` (`run-wt-mem-vld.sh`, `wt_dcache_mem` alone, g6lc64_ooo
config):** S1 two ways refilled at one index hit one way each; S2 the missunit's all-ways
invalidation with the fixup `inv_req` for way 3 pending in the same cycle — `inv_ack` low, then
tag-only lookups of both tags miss and `rd_vld_bits == 0`; S3 the explicit inval alone is acked
and clears exactly its way. Positive passes; `+oracle_negative` fails `WT_MEM_VLD_S2_FOREIGN_VALID`;
the mutation build fires `missunit_vld_write_own_bits` with "would validate ways f7 (own bits 00,
inv_req=1)" — the boot's vector. The same leaf's S4 (T46) presents one word in a fixup entry
(8 bytes) and a younger wbuffer entry (2 bytes): the readout must merge byte-wise
(`rd_data_o == 0x80190016`, `wbuffer_fwd_hit_o`); `G6LC_MUT_WBUF_FWD_ONE_HOT` returns
`a5a5a5a5a5a50016` (`WT_MEM_VLD_S4_PARTIAL_FORWARD`). Verdict on
`ooocoh-t47b-ooo-pgo-build` (`l3watch4`): the same workqueue loop refills 0x800 after every
`amoand` (eight rounds at 713,869,135–713,875,857), no foreign valid write, the invariant silent
through 713.9 M cycles; the live oracle on the L3 (`l3orc5`) past retire 365 M with 0 stored
mismatches. The pre-fix L3 on t46 (`l3orc4`) reproduced the mismatch at retire 489,004,871
with T42 fixed, so the two are independent.

## A covered load completes from the forward, never from the cache (2026-10-17, T39/T44)

Load-cancel leaf scenario 25 (`tb_g6lc_review_load_cancel`, `run_ooo_fault_review.py`
`FAULT_REVIEW_LEAF=1`, OoO with and without MMU): two older loads are in flight; their D$
responses arrive back to back on the IDLE and WAIT_PAGE_OFFSET decision cycles of a load the
STQ forward fully covers (`page_offset_matches_i`, `st_fwd_valid_i`, `be ff`). Checks:
`req.data_req` stays low on both cycles and the one after (`LOAD_FWD_FALLTHROUGH`), the two
older loads complete in order (`LOAD_FWD_BURST_OLDER`), and once the port is free the covered
load writes back the forwarded word with `pop` (`LOAD_FWD_COMPLETE`). Spec anchor: Part I
`#sec:memorymodel` (RVWMO) — a load must return the value of the latest store to its bytes in
program order from the same hart; here that store is still in the queue, so only the forward
can satisfy it. `+oracle_negative` and `FAULT_REVIEW_MUTATE_FWD_FALLTHROUGH=1`
(`G6LC_MUT_LU_FWD_RVALID_FALLTHROUGH`, the pre-fix `else → WAIT_GNT`) fail with
`LOAD_FWD_FALLTHROUGH req=1 wb=0`; the 64-record leaf stays green. System witness: the 2-hart
server1's `insert_header` (`sd` offered at c=102,399,002, forward valid 012–015, the load in
WAIT_GNT at 014 while the LU wrote back other loads on 012–014, retired 0 at 072) — `l1s1x`
`+mmu_trace` window. Stage 57 of `ooo_mem_min.S` (two back-to-back hits before each
store/covered-load pair, filler swept 0..7) is Spike-exact on the WT model before and after:
the WT shape does not land two responses on the decision cycles. Verdicts owed on
`ooocoh-t49-server1-pgo-build`: the 2-hart L1 past 1.267 s to the shell (T39) and the
single-hart L1 past `Run /init` to the shell with the oracle (T44).

**Hyp8 RVWMO load value (`#sec:memorymodel`), overlapping stores.**
`verif/tests/custom/hyp8_pointer_merge.S` exercises older 32-bit stores
overwritten by a 64-bit pointer, then a dependent load before and after
`fence rw,rw`. The scalar IPC smoke uses the integration-built ELF.
Proxy `hyp8-pointer-1798672293698627700`: Spike and part8d pass; r132
returns the older low word on iteration two. This is a single-hart
regression, not a Linux boot or multicore ordering verdict.

`run_hyp8_memory.py` with `HYP8_LEAF=dcache` and
`HYP8_EXTRA_DEFINES=G6LC_HYP8_WBUF_PIPE` stalls a word drain across a
full pointer overwrite, then a doubleword drain across two byte stores.
It checks stable offers, the memory-side bytes and transferred byte counts.
Add `G6LC_HYP8_DCHX0` for live reads. `+oracle_negative` must fail
`MERGE_SENT_BYTES`; `G6LC_MUT_WBUF_CLEAN_REWRITE` must fail `MERGE_MEMORY_BYTE_0`.

`tb_g6lc_hyp8_memory.sv` queries T10 from younger T11 at S2 and during
the committed handoff under `StoreFwdCycles=1`. This tests the STQ pins,
not permission for OoO to retire an untagged forward. The two-slot load
fixture checks precise fault publication, cancellation, delayed dummy
responses and a denied grant across the pending exception.

## The fixup queue's deferred write never supersedes a younger store (2026-10-18, T47)

No leaf yet (owed; the shape needs an ACK-before-check word followed by a second store to the
same word, which the bare stages do not time): the witnesses are the two identical L3 deaths at
36.3137 s on t47b and t49 (`list_add corruption … (ffffffff8015cd62) … ffffffc80023bbd0` in
`release_pages` ← `exit_mmap` of `S10boot`), the oracle mismatch that names them (retire
1,084,991,457: `ret_from_exception`'s `c.ldsp s7,184(sp)` returning the previous frame's s7),
and the invariant `fixup_write_not_superseded` in `wt_dcache_wbuffer.sv` (a fixup array write
carries no byte a younger wbuffer entry holds for the word), which is active on every WT build
from `ooocoh-t52` on. Spec anchor: Part I `#sec:memorymodel` — a later store to a byte is the
value every later load of that byte returns; the implementation invariant under test is the
order of two cache-array writes to one word. `G6LC_MUT_FIXUP_KEEP_SUPERSEDED` restores the
pre-fix behaviour. Verdict: the t52 L3 past 36.3 s with the live oracle (owed). **Verdict
(2026-10-19):** `l3h52` on `ooocoh-t52-ooo-pgo-build` reaches the OpenWrt login prompt, finishes
`kmodloader` and idles to the 2.5 G-cycle cap (1.41 G retired) with no oops; the live oracle's two
remaining stored mismatches are the T48 lost-store shape, not a superseded fixup write. **Leaf
(2026-10-19):** `verif/tb/uncore/run-wt-wbuf-fixup.sh` → `tb_g6lc_wt_wbuf_fixup.sv` — the wbuffer
alone, memory ACKs after a scripted delay, the tag check hits way 0 one cycle after its ack, and
the TB gates the wbuffer's and the fixup queue's checks separately (`dut.fixup_rd_req`): store A
VOID-ACKed into the queue, store B (low half) accepted, checked, ACKed and written, the queue
released afterwards. Checks: the last array write of B's bytes carries B's data
(`WT_WBUF_FIXUP_YOUNG_BYTES_KEPT`), the fixup write carries A's upper bytes
(`WT_WBUF_FIXUP_OLD_BYTES_WRITTEN`) and no byte of A's over B's (`…_NO_SUPERSEDED_BYTE`), the
queue drains. Finding: `G6LC_MUT_FIXUP_KEEP_SUPERSEDED` **survives** this shape — B's checked
ACK matches the pending entry and is coalesced into it (`fixup_match` → `merge_fixup`), so the
pre-fix deferred write already carried B's bytes. The T47 clearing is a second guard; the arm is
kept informational, and the 36.3 s attribution moves to "T46 and/or T47" (T46's leaf mutation
reproduces the boot's value, T47's does not). The same bench carries **S4/S5** (T48 probes: a
checked-miss word whose line is refilled before / after its ACK reaches the array — both hold) and
**S6, the owed T37 leaf**: the FIFO full with `WtDcacheFixupDepth` VOID-ACKed words, the head's
pass released with its retire write held (`wr_ack` gated), a ninth VOID ACK landing in the bypass
slot `off` cycles into the pass (swept 0..9) — every FIFO word written exactly once in its own way,
every fallback invalidation in its line's own way (`way_of_idx` folds the index so the eight-apart
words do not share the head's way), the ninth written or invalidated, the queue drained.
`G6LC_MUT_FIXUP_SEL_DRIFT` trips the RTL's own `fixup pass acting on an entry other than the one
it tag-checked (bypass=1 sel=0 idx=88 way=01)` on the shape; the fix restarts the pass.

## T50 — the multiplier's product owns its FLU writeback cycle (2026-10-21)

Stage 59 of `verif/tests/custom/ooo/ooo_mem_min.S` (`FP_REVIEW_STAGE=59`, Spike compare): eight
waves of `mul` + k independent `addi` (k = 0..7) + a consumer of the product, then six waves that
also put a `csrr mhartid` and a never-taken branch in the window — one one-cycle FLU op per issue
slot, so one of them is decided exactly `MultStages` cycles after the MUL. The product writes back
`MultStages` cycles after the multiplier's input on the FLU port that ALU / branch / CSR / AES
results also use, and `ex_stage`'s mux prefers the one-cycle class: without a reservation of that
cycle the product is dropped and the consumer parks (the HEAD boot's `issued=1 valid=0` scoreboard
head at c = 5.88 M). Spec anchor: Part I `#sec:m-ext` — every `mul*` writes its destination;
the implementation invariant is "one result per FLU cycle, and the multiplier's cycle is reserved
at issue" (`issue_read_operands` `mult_wb_block`, `MultStages - 1` cycles behind the issue pulse;
`ex_stage` property `flu_wb_no_collision`). Verdicts: `ooocoh-t54` (HEAD, `MultStages = 4`,
pre-fix) stops after 321 retirements — the k = 3 wave of the second group — against the 2 M-cycle
budget; `ooocoh-t59` (one-register multiplier) Spike-exact in 1,016 cycles; `ooocoh-t60` (HEAD +
fix) is the verdict for M = 4, with the negative (`-DMEM_ORDER_NEGATIVE`) failing as required.

## T48 — no false miss under a valid-bit write; no acknowledged store dropped (2026-10-20)

Two leaves, one defect: `tb_g6lc_wt_mem_vld` **S5** — ways 0/2 hold TAG_A; a tag-only lookup of
TAG_A is requested in the same cycle as a fixup `inv_req` for way 5 of the index. The lookup must
not be acknowledged in that cycle (the valid-bit write clears `cmp_en`); acked the next cycle it
returns `hit=05 vld=05`. `G6LC_MUT_RD_ACK_DURING_INV` (the pre-fix grant) acks it under the write
and returns **`hit=00 vld=05`** — the boot's `wt_check 967 hit=00` for a resident line
(`WT_MEM_VLD_S5_FALSE_MISS`). `tb_g6lc_wt_wbuf_fixup` **S7** — the fixup FIFO and its bypass slot
full (`WtDcacheFixupDepth` + 1 VOID-ACKed words), a tenth word tag-checked as a genuine miss and
ACKed: it leaves the write buffer at once (`WT_WBUF_FIXUP_S7_CHECKED_MISS_NOT_HELD`), nothing is
written for it, the queue drains. Holding it instead (the first cut, `ooocoh-t55`/`t57`) deadlocked
every stage of the battery on its first stack store: the held store kept the buffer non-empty while
the loads that would refill the queue's lines waited on the buffer. Spec anchor: Part I
`#sec:memorymodel` — every later load of a byte returns the last store to it; the implementation
invariant under test is "a resident line never answers a lookup as absent", which is what makes the
drop of a checked miss safe. Verdicts: t59 battery Spike-exact (m4 895 cycles, s11 unchanged); the
t59 L3 with the live oracle (the t52 pair at retire 933 M / 1.287 G must be gone).

## `cbo.zero` zeroes the advertised 64-byte block (2026-10-19, T44)

Stage 58 of `verif/tests/custom/ooo/ooo_mem_min.S` (`FP_REVIEW_STAGE=58`, Spike with
`FP_REVIEW_SPIKE_ISA=RV64IMAFDC_ZICSR_ZIFENCEI_ZICBOZ`): three lines pre-filled with a pattern,
two back-to-back `cbo.zero` on the first two, every dword of both read back (must be 0), the third
line read back (must keep the pattern), then one `cbo.zero` on a line the core never touched (its
pattern comes from the image) with the neighbouring line checked. `-DCZ_FENCE` puts a fence
between the `cbo.zero`s and the loads so a stale read is a lost beat rather than an ordering miss;
`MEM_ORDER_NEGATIVE` is the oracle-negative. Spec anchor: Zicboz — `cbo.zero` writes zeros to the
whole cache block of the implementation-defined block size, which the platform publishes as
`riscv,cboz-block-size` (64 in every `corev_apu/bootrom/*.dts`). Pre-fix the stage fails at
`+0x10` (`fail_t2`, exit 3) on both the WT `ooocoh-t52` and the HPDCACHE `ooocoh-t49-server1`
models (`m58`, `m58f`) — the shape Linux's `clear_page` produced — because `store_unit`/
`store_buffer` derived the block from `DCACHE_LINE_WIDTH / 8` with the width in bits (16 B, two
beats). The fix is `config_pkg::CBO_BLOCK_BYTES`; `G6LC_MUT_CBOZ_LINE_BYTES` restores the pre-fix
derivation. The memory oracle (`rvfi_memcheck.py`) now models `cbo.zero` as a 64-byte zero store
and reports the pre-fix trace's `+0x10` load as a stored mismatch (it had skipped the opcode,
which is why T44 ran with "0 stored mismatches"). Leaf `verif/tb/core/run-stq-cboz.sh` →
`tb_g6lc_stq_cboz.sv` (lsu_bypass + store_unit + store_buffer, `RVZiCboz`, a D$ model that
grants every beat and answers a CBO_ZERO beat with one rvalid the cycle after — the WT
`zero_rvalid_q` shape): a committed `cbo.zero` on an address 0x38 into a block drains exactly
`CBO_BLOCK_BYTES/8` CBO_ZERO beats at the block's eight words from the block base, full byte
enables, zero data, one commit-queue entry, and an ordinary `sd` afterwards is one beat
(`STQ_CBOZ_BEATS`, `STQ_CBOZ_BLOCK_COVERED`, `STQ_CBOZ_ZERO_FULL_BE`, `STQ_CBOZ_ONE_COMMIT`,
`STQ_SD_ONE_BEAT`); the mutation drains `beats=2 covered=0xc0` — words 6–7 only (the 16-byte
line holding the base), the boot's shape. Verdicts: stage 58 Spike-exact on `ooocoh-t53-ooo`
(`m58`, `m58f`; `m58n` fails as required) and the full battery Spike-exact there (s11 10,965
cycles — unchanged from t52, so the fix touches no ordinary store); `ooocoh-t53-server1` stage
58 + battery and its L1 (single and 2-hart) past the first `exec` (owed).

## Register-level oracle over an RVFI trace (2026-10-19, tooling)

`verif/regress/rvfi_alucheck.py`: shadows the integer register file from the trace's rd writes,
recomputes every RV64IMC register-only result (arithmetic, logic, shifts, `lui`/`auipc`, `jal`/
`jalr` link, mul/div/rem and the `*w` forms, all compressed forms) from the pre-instruction state
and compares it with the value the core wrote; and checks every retirement's pc against the pc the
previous instruction predicts (fall-through, `jal`/`jalr` target, branch outcome from the shadow
registers; a trap or interrupt line suspends the check, `sret`/`mret`/`ecall`/`ebreak`/`wfi`
predict nothing). `--start-retire=N` starts late (a register is checked once written inside the
window). Validated on the Spike-exact s11/m46/m55/m57 traces (0/0); on the T44 trace (70 M
results, 267 M control-flow checks) and the whole t52 L3 trace (537 M results) it is clean, which
is what moved the T44 search to the sources no oracle covered (CMOs).

## Speculative store queue: flush coinciding with a commit (2026-10-15, T35 hardening)

`verif/tb/core/run-stq-flush-ptr.sh` → `tb_g6lc_stq_flush_ptr.sv`, a `store_buffer` unit leaf in
the OoO shape (`OoOEn`, `SpeculativeSb`, 1 hart; `cbo_t`/dcache request types rebuilt from
`cva6.sv`'s). Spec anchor: Part I `#sec:rvwmo` (every store that commits reaches memory exactly
once; a store that never committed must not). S1: two stores queued, then `commit_i` of the head
and `flush_i` in the same cycle — the committed store must be in the commit queue, the
speculative queue empty **with its pointers agreeing with the count** (`STQ_PTR_AGREE`, the
RTL's `spec_ptr_consistent` invariant); S2: the next arrival must be the head, carrying its own
tid and address (`STQ_HEAD_IS_ARRIVAL`, `STQ_NO_GHOST` — the `ooo_spec_entry_live` condition);
S3: committing it hands its own address to the commit queue. Positive 9 checks;
`+oracle_negative` must fail; `+define+G6LC_MUT_STQ_FLUSH_WP_Q` (the pre-fix
`write_pointer_n = read_pointer_q`) fails `STQ_PTR_AGREE` right after the flush cycle
(`cnt=0 rp=1 wp=0`). The system witness is the server1 Linux L1 past cycle 76,935,847
(`+stq_trace` window on `ooocoh-t35i-server1-pgo-build`). A testbench note: with Verilator 5.020
`--timing` the DUT state must be sampled once per tick into TB copies — reading it only through
hierarchical references inside the checks changed the commit-queue pop's evaluation order
(entry popped without a grant); the leaf does so in `tick`.

## Predicted-taken branch with a virtual target (2026-10-14, T29)

`ooo_mem_min.S` stage46 is registered as `ooo_jal_predicted_taken_virtual_target`
(`testlist_ooo_l3.yaml`). Spec anchors: Part II `#sec:sv39` (the fetch address is a
virtual address once `satp.MODE != Bare` below M-mode) and `#sec:pma` (PMA checks
apply to **physical** addresses). The fetch_B frontend filtered predictions with the
physical execute-region test (`predict_fetchable`), so a first-encounter
predicted-taken `jal` whose target is a kernel virtual address never redirected fetch
while the IQ carried the prediction; the branch resolved as predicted and the callee was
skipped (Linux: `jal .Lsetup_trap_vector` right after `relocate_enable_mmu`). The test
builds an Sv39 level-2 table (identity gigapage for `0x80000000` and the same gigapage at
`0xffffffffc0000000`), opens a TOR PMP entry, `mret`s into S-mode at the high alias, runs a
straddling `jal` (offset 6 of its window) and returns to M-mode by `ecall`; it checks the
callee ran and the instruction after the `jal` ran exactly once. Pre-fix: exit 2, RTL 63
vs Spike 73 retirements; post-fix: pass, 342/342 PCs identical. Stages 43–45 (the same
`jal` reached sequentially, after a mispredicted `ret`, after `sfence.vma; ret`) pass on
both and bound the shape. Filter now applies to bare fetch only (`fetch_translation_en_i`).

## Misaligned load under translation with a cold DTLB (2026-10-14, T27)

`ooo_mem_min.S` stage38 is registered as `ooo_load_misaligned_vm_cold_dtlb`
(`testlist_ooo_l3.yaml`). It switches Sv39 on for data accesses only
(`mstatus.MPRV` with `MPP=S`, one identity gigapage leaf, a TOR PMP entry over the
whole space so S-mode accesses and the walk are permitted) and makes the misaligned `lw`
the first touch of its page, which is what the Linux kernel's unaligned-access probe does
right after `satp` is written (spec: Part II `#sec:sv39`, `#sec:translation`, exception
priority `#sec:exception-priority`; the misaligned check precedes the walk's result). The
contract is stage32's — `mcause=4`, `mepc` on the load, `mtval` when reported, exactly one
trap, destination unwritten — with the load unit's own grant-abort-walk-reissue sequence
underneath. Witness: on the pre-fix model (`ooocoh-t25-ooo-hpgo-build`) the stage dies at
cycle 886 on the sim-only `load_unit.sv` property `misaligned_entry_excepts`, the same
`$stop` that ended the first RTL Linux boot at 33.6 M cycles
(`linux-boot-l1-ooocoh-t27-server-default-mt4-build3`); the property is relaxed to accept
the translation abort (a kill with no completion in `ABORT_TRANSACTION`/`_NI`/`WAIT_FLUSH`)
and `misaligned_entry_no_data` keeps the data-retirement half. `MEM_ORDER_NEGATIVE` flips the
expected trap count. On the fixed model (`ooocoh-t27-ooo-ldfix-pgo-build`, `453031b66`
+ PGO, runtime qualified): positive **pass**, 55 retirements, Spike-exact; negative
**fail** as required (52 retirements, Spike-exact — the RTL takes exactly the one trap
Spike takes). Runs `ooocoh-t27-m38-fixed` / `…-neg`; the pre-fix witness is
`ooocoh-t27-m38-oldassert`.

## Historical misaligned-load tests (2026-09-20)

`ooo_mem_min.S` stages32/33 are registered as `ooo_load_misaligned_trap` and
`ooo_load_misaligned_not_taken`. Stage32 takes a misaligned `lw` architecturally and
checks `mcause=4`, `mepc`, that the destination is unwritten, and that exactly one trap
is taken; `mtval` is checked only when the target reports one, since `TvalEn` is not
required by the envelope. Stage33 puts the same load on the **not-taken** side of a
`divu`-delayed branch, so a wrong-path misaligned access must leave no architectural
trace. Each clause has its own exit code (4=cause,5=tval,6=mepc,7=trap count,
8=destination written) per the L4 one-fail-code-per-phase rule.

Both aborted before the instrument repair (OoO796, in-order1582 cycles), which is how
the oracle was shown invalid in both execution modes. Stage33 now passes at915 cycles
with Spike-matched retirements and a failing negative. Stage32 currently discriminates a
**wrong exception-redirect target** between two frozen ELFs that differ only in branch
immediates; both are deterministic across replays, and the failing ELF is retained as
the reproducer. Do not register stage32 as a passing gate until that finding is resolved.

The in-order control for that finding is built with `SOFT_LADDER_OVERLAY=OoOEn=0` on
`g6lc64_ooo_int` (`verif/regress/isolated-config-overlay.py` allowlists the field, anchored
so it cannot match `SliceOoOEn`). Both arms therefore come from one recorded source state.
The control reproduces the failure with out-of-order execution disabled — as a timeout after
the exception rather than a wrong restart — which is what exonerates the OoO path. Its cap
banner is again classified `timeout`, so keep the positive-completion requirement.

## Pre-grant load cancellation and TID reuse (2026-09-20)

`tb_g6lc_review_load_cancel` in `verif/tb/core/tb_g6lc_rtl_review.sv` instantiates
the real LSU bypass and load unit. Run through the build-platform proxy with
`verif/regress/remote/run_ooo_fault_review.py`, `FAULT_REVIEW_LEAF=1`, and data
`core/lsu_bypass.sv`, `core/load_unit.sv`, `verif/tb/core/tb_g6lc_rtl_review.sv`.
It checks head/tail cancellation before grant, simultaneous cancel/grant, TID reuse
with delayed old responses, preservation of an older SEND_TAG/response, full flush
and an unrelated branch resolution. Two/four response slots and OoO-off controls
produce42 matched positive/negative records. The expanded translation/forwarding/
concurrent-response matrix produces54 matched records. A final correct-prediction
release discriminator fails on the first candidate and raises the passing final
matrix to56 records after refinement. The old RTL fails the pre-grant case;
`FAULT_REVIEW_MUTATE_QUEUED_CANCEL=1` independently removes sticky cancellation in
a copied source and must fail the tail-retention case. Strict latch/UNOPTFLAT
checks retain the previously qualified lzc split-variable compiler control.
`FAULT_REVIEW_FORMAL=1` extracts `tb_g6lc_review_load_cancel_props` for an eight-step
check against an independent shift queue, plus cancellation/mask-release/drain
reachability and a copied-source mutation counterexample. Scope is the live
2-entry bypass with4 TIDs, not full LSU liveness or all geometries.

The same runner extracts bounded contexts from frozen `SOURCE_REVIEW_FLOW` runs,
checks retirement counts and log/model/firmware identities, and can compare an
observer-on retirement prefix exactly with its observer-off record. Firmware is
an integration witness, not an ISA reference or a substitute for these controls.
`test_testharness_proxy.py` also tests experimental/default model provenance,
conflicting/missing hashes and explicit cap-timeout classification.

## OoO memory-ordering directed tests (2026-09-20)

`ooo_mem_min.S` gains STAGE17/18/19, registered in `testlist_ooo_l3.yaml` as
`ooo_mem_order_younger_store`, `ooo_mem_order_store_store` and
`ooo_mem_order_partial_overlap`. Each uses a `divu` to delay one operand so the
intended overtaking actually happens, and each is self-checking. A
`MEM_ORDER_NEGATIVE` define flips the expected value to give a wrong-expectation
control. On the OoO model they went FAIL929 / FAIL949 / TIMEOUT before the repair
and PASS915 / 940 / 952 after, matching Spike's ordered retirements; the negatives
fail at 928/943/938. The same frozen ELFs pass on the in-order model throughout,
which is what attributes the defects to the OoO path. Note the in-order model's
retirement comparison is not usable as evidence here (dual-hart scope reports 51
rows against Spike's 20); its self-checking verdict is.

Stages20/21/22 extend the same file and are registered as
`ooo_mem_order_delayed_older`, `ooo_mem_order_reorder_depth` and
`ooo_mem_order_queue_capacity`. Stage20 is the converse of17 — an older store whose
DATA is late must still be waited for — and catches an age filter that excludes too
much. Stage21 confirms via `+smt_flow_trace` that the reordering really happens
rather than the test passing vacuously. Stage22 exceeds the eight-deep speculative
queue and previously deadlocked on both OoO models while the in-order control
passed; it now passes at933.

Stages23/24 (`ooo_amo_order`, `ooo_amo_memory_readback`) cover AMO ordering against
out-of-order neighbours. Stage24's second `amoadd.d rd, x0, (addr)` is the
authoritative probe: an AMO reads memory at commit and cannot be forwarded. They
first exposed an RVFI mis-capture rather than a core fault; after that repair both
are trace-compared and match Spike.

Stage25 (`ooo_lrsc_speculative_store`) covers LR/SC against a still-speculative
older store, and likewise first exposed an instrument fault rather than a core one:
load-reserved was reported as writing memory because AMOs share the STORE path.

Stages26/27/28 (`ooo_sc_fail_no_write`, `ooo_store_after_lr`,
`ooo_store_after_lr_nofence`) cover a store that follows a load-reserved, which
previously deadlocked under OoO on every model generation. Stage27 aims the store
at an unrelated address and stage28 removes the fence and the SC, which together
show the hang is neither reservation logic, nor same-address ordering, nor the
flush. Stage26 is **self-checking only and not trace-compared**: a same-hart store
between LR and SC makes the sequence unconstrained, so the SC may legally succeed
or fail, and CVA6 and Spike legitimately differ. It asserts only that the SC's
reported result and the resulting memory agree — which is how the failed-SC write
mask defect was caught.

Stages29/30/31 (`ooo_store_after_amo`, `ooo_csr_flu_order`,
`ooo_admission_interaction`) cover the AMO/CSR issue seams. Stage31 exists as a
self-critique: the program-order store rule and the CSR commit-head rule are
independent gates on the same selection loop. Stage31 exercises their interaction
with five stores; it does not reach the eight-entry speculative-store capacity,
nor does its pass prove that every required gate overlap occurred. Stage22 remains
the separate capacity-boundary test.

`tb_g6lc_rtl_review.sv` store-recovery scenarios4 and5 add leaf coverage: a younger
store must not be forwarded to an older load, and the program-order-oldest store
must be the one handed to memory when arrival order is reversed. Both run on the
OoO configurations only, since the age filter is disabled in-order; the fixture
reports 32 matched records including negatives.

## FP lifetime / coarse SMT2+OoO qualification (2026-09-19)

`ooo_fp_recovery` and `ooo_fp_status_alu` in `testlist_ooo_l3.yaml` extend
`ooo_fp_rename.S`. Frozen before/after FP recovery and CSR->ALU binaries change
from explicit failures to1471/1251-cycle passes. `run_ooo_fp_review.py` compares
ordered main-to-exit retirements against pinned remote Spike:199/200 rows including
PC/opcode/privilege, GPR/FPR writes and stores; a frozen wrong-FMA control fails with
25 identical failing rows. This is a directed ROI comparison, not a full ISA suite.
The parser's loss/order/value/boundary controls are in `test_testharness_proxy.py`.

`tb_g6lc_rtl_review.sv` adds dispatch24/25/27 (FP commit/full-flush/physical zero),
26 (hart namespaces),28/29 (CSR/AMO commit-time wakeup), rename14/15 (owner transfer)
and24/25 (FP hart flush). FP commit and zero-rule restored-defect controls operate
only on copied RTL. The WFI commit/controller fixture covers OoO0/1 x RVA0/1 with
seven acceptance/refusal conditions and checker negatives (56 records). The store
fixture covers full flush, cancel after forward, committed preservation and replay
on NH1 and guarded NH2 (24 records). Initial fixture/tool failures remain recorded:
FADD operand A was not an FP input, and a missing local CBO typedef prevented a
build; neither was silently counted as an RTL result.

The guarded NH2 integer model passes `smt_dual_active.S` reset rendezvous at664
cycles (47/73 retirements), rejects the frozen negative at630, and matches observer
off/on. LR/SC RS1/RS2 pass586, ALU582; negative fails475. These use the existing
coarse handoff and do not qualify mixed residency, OoO OpenSBI/Linux, or FP across
harts. The source copies, private guard scope, runtime/model/ELF hashes and remaining
structural gates are recorded in `architecture/out-of-order/README.md`. The final
integer S4/S5/S15/memdep/ILP regions additionally match Spike24/121/35/173/244 rows.
The final leaf sweep has122 matched records; the protected in-order SMT2 firmware
boot reproduces12,765,628 cycles and333,635/8,932,406 retirements. It does not qualify
OoO firmware.

## OoO issue/recovery conservation checks (2026-09-19)

`tb_g6lc_review_dispatch` scenarios20–23 in `verif/tb/core/tb_g6lc_rtl_review.sv`
cover surviving work across redirect, simultaneous load writeback waking an older
branch, full flush and selective cancellation. The external ack stays high during
suppression to test actual IQ retention, not merely the presented valid. The
existing `run_rtl_audit_review.py` default dispatch suite includes these cases and
checker negatives. Before RTL fails scenario20 at `DISPATCH_RECOVERY_ISSUE`.

`testlist_ooo_l3.yaml` registers `ooo_recovery_loop_4` and
`ooo_recovery_loop_16`, compiling unchanged `ooo_mem_min.S` stages15/5. Exact ELF
replays via `run_ooo_fp_review.py` compare the old and repaired two-issue models:
timeout becomes PASS883/974 cycles; ooo_mem_dep becomes PASS1057. All16 staged
memory probes pass; stage4 and ILP retain878/1109 cycles. The runner retains
ELF/model hashes and disassembly, rejects cap banners as completion and classifies
instrument errors separately. Host classifier/transport suite:42 tests pass.

The stage15 after-trace binds allocation/issue/WB/retirement to tid4/gen11 and
matches the observer-off883-cycle result. The completed regate has128 matched
fixture/negative/guard records. `run_ooo_validation_review.py` with
`OOO_RECOVERY_FORMAL=1` proves four-step live dispatch/IQ retention and reaches a
nonempty recovery cover; `OOO_RECOVERY_FAULT=1` restores raw ack in an isolated copy
and must produce a counterexample. Scope: NH1/NP2/IQ8/ROB8/PRF40/SB16. Existing
rename12-step BMC and the four-step checker negative also pass their contracts.
Live-port fixture synthesis is latch/SCC/check clean; full-core lint passes its
10-warning/baseline11 check, while standalone strict elaboration remains skipped.

`spec_mispredict_chain.S` had a separate oracle defect: nested calls overwrote main's
return address. Its original ELF hangs on in-order too. An aligned ra-save frame
restores correct return semantics without changing its branch/call workload.
Corrected OoO/in-order tests pass1258/1291 cycles, while `SPEC_CHAIN_EXPECTED=19`
wrong-result controls fail1260/1291. Both arms replay identical ELF per variant.
These checks do not qualify full RISC-V/FP/SMT compliance or unbounded progress.
Full-core structural results remain separately scoped in the architecture record.

## Issue-group order qualification (2026-09-18)

`tb_g6lc_review_issue_order` in `verif/tb/core/tb_g6lc_rtl_review.sv`, driven through
proxy `py` by `run_issue_order_review.py`, tests lane age independently of PC
ordering. Cases cover younger low-PC producers, older high-PC producers,
cross-hart isolation, pending/committed SP writes, invalid lanes and older CSRs.
Two/four issue ports and one/two harts produce 18 positive passes and 18
checker-negative detections. The pre-fix rule fails both inverted-PC cases;
`ISSUE_ORDER_FAULT=1` restores that rule privately and matches all 18 expected
outcomes. `ISSUE_ORDER_SYNTH=1` adds a two-port/two-hart live-port synthesis smoke:
163 generic cells, zero latches, `check -assert` clean. These are leaf contracts,
not full-ISA or multi-hart firmware qualification. Artifacts:
`issue-order-before-20260918`, `issue-order-relocated-after-20260918`,
`issue-order-relocated-fault-20260918`, `issue-order-quality-20260918`.

## WT response-tag ownership checks (2026-09-18)

`run_wt_tag_review.py` defaults to Yosys bounded checks over the live write-buffer
RTL and a 12-cycle directed driver derived from `tb_g6lc_review_wt_tag` in
`tb_g6lc_rtl_review.sv`. Fixup depths 0, 2 and 4 pass the repaired rule; all three
checker mutations fail and all three covers reach the final normal response after
the normal request disappears. Restoring the old selector privately fails all
three depths. These are directed bounded checks, not an unbounded cache proof or
all fixup/normal concurrency cases. Use `WT_TAG_FAULT=1` for the RTL control.

The first reference wrongly assigned the normal tag to empty-fixup reads; its
nonzero-depth conclusions are superseded by `wt-tag-formal-{after,fault}-v2-20260918`.
The corrected reference distinguishes request indices and the cover requires the
normal tag. Isolated timed Verilator tests remain blocked by the vendored lzc
UNOPTFLAT diagnostic; no waiver was added and no timed-leaf pass is claimed.
Full-core off/on traces locate correct store-queue handoff followed by corrupted
WT tag metadata. `smt2-wttag-cookie-20260918` (200k) and `smt2-wttag-long-20260918`
(1M) show prefix progress; `smt2-progress-cookie-20260918` reaches the unchanged
ELF's completion cookie at 1,693,696 cycles. Typed counters report 1,301,234/0
retirements, so this is not dual-active SMT2 completion. The same model passes
`mini_ipi_hart1_sp.S` with counts 256/16; removing only the two IPI stores in a
private test copy gives no termination and 4024/0. `SMT2_REVIEW_ACTIVATION=1` runs
these controls through the source/runtime-bound runner. They are separate from
the OpenSBI cookie gate and do not change its firmware or acceptance conditions.
The cookie repeats at the identical cycle/final pins on the earlier model without
the progress-counter instrumentation (`smt2-wttag-cookie-repeat-20260918`).

## Reset-time SMT rendezvous and handoff (2026-09-19)

`SMT_BOOT_RENDEZVOUS` in `verif/tests/custom/smt/smt_dual_active.S` checks unique hart
IDs, atomic election and shared-memory release/acquire without an IPI. The old model
runs hart0 alone to the 250k cap. Removing boot masks alone exposes a foreign AMO
flush deleting hart1 work in the uncompressed case. The quiescent handoff plus halt
admission repair passes mixed C/I at642 cycles and norvc at643, counts47/53; the
same-sized wrong-result control fails. Artifacts: `smt2-startup-before-20260919`,
`smt2-startup-norvc-flow-20260919`, `smt2-drain-wfi-flow-v2-20260919`,
`smt2-startup-quiescent-v2-20260919`.

`run_smt_drain_review.py` exercises 1/2/4 harts, cancellation, delayed drain,
trap/flush holds, and the production hybrid quantum128/starve64 tuple. Quality run:
8 positives +8 checker negatives; gate-removal fault controls fail for multihart
while single-hart stays unchanged. Live-port synthesis:215 generic cells, no latches,
no combinational SCCs, check -assert clean (`smt-drain-quality-20260919`).

The frozen soft-ladder image reaches its cookie with both harts retiring, but hart1
correctly rejects its zero-filled hart-ID table. Its forced count2 and NULL FDT
property stubs are not natural enumeration evidence. User approved a separate
source-built OpenSBI profile; `run_opensbi_source_review.py` preserves upstream
startup/FDT/HSM logic and uses `G6LC_STRICT_DUAL` in the existing S-mode payload.
Strict completion requires real HSM peer startup, checked per-hart seen flags and
an explicit successful payload store, not banner text or the old soft cookie.

### Bounded drain — force timeout, WFI immediate, no-force-while-ready (2026-09-30, N1c)

`core/smt/formal/` binds SymbiYosys on `g6lc_thread_select` with a small drain-interface
model (`g6lc_thread_select_props.sv`, `g6lc_thread_select.sby`): `prove` shows a pending
drain completes a switch within `SmtDrainForceCycles + K` (K = flush latency bound) and
`drain_force_o` never fires while `drain_ready`; `cover` reaches a WFI-forced drain;
mutation `g6lc_thread_select_mut_noforce` (force path removed) times the bounded-switch
property out as designed. `tb_g6lc_rtl_review.sv` leaf scenario: a resident hart that
never commits is force-drained and the peer switch completes. Boot-level identity:
`+smt_stats` reports `smt_drain_force`/`smt_drain_force_wfi` per core and expects zero
on the ring-16 profiles (ring-16 `int2_l3`, `smt2_ooo_int` mixed, and the `smt2` anchor
boots are byte-identical with `force=0`). Full-core caveat: the ring-32 24 M boot timed
out with a ~6.07 M-cycle pending drain and `force=0` — the proof envelope
(`commit_i=0` / `killable` / classifiable head) does not cover a masked-invalid or
orphaned commit head, so the integration-level bound is still open; the discriminating
gate-field instrumentation + gate relaxation are recorded in the plan.
Evidence/tags: `core/ooo/AGENTS-ooo-plan.md` T10f.

### Ring-32 wedge leaves + absolute drain bound (2026-09-30/10-01, N1d/T10g)

`verif/tb/core/tb_g6lc_rtl_review.sv`: load-cancel scenario 20 restored to the
own-fault form (kill + one exception writeback + no phys publish), 22 = foreign
PTW fault (`ex_ptw=1`: tag delivered, PA published, no exception attached;
`G6LC_MUT_LSU_EXKILL` → `LOAD_EXKILL_TAG`), 23 = foreign fault coincident with an
older load's rvalid (`LOAD_EXKILL_FOREIGN_ATTACH`), 24 = misaligned FLW (FP sibling
of 13); IQ scenario 11 `IQ_CSR_ORDER` (younger ready CSRs held behind an older
waiting CSR, released in age order; `REVIEW_RTL_CSR_ORDER_FAULT=1`); store-recovery
scenario 9 `STB_HEAD_GATE` (phys-pending head releases the speculative stall,
committed stall stays; `REVIEW_RTL_MUT=stb_headgate`); LSQ scenario 36 (store PA on
phys channel 1, aliasing load publication → `phys_replay`; negative `LSQ_PHYSICAL`).
`core/smt/formal/g6lc_thread_select.sby` gains `abs`/`abs_cover`/`abs_noforce`:
with `commit_i` free a pending drain on a plain head is forced within
`16·SmtDrainForceCycles + K`; the noforce mutation fails both bounded properties.
`run_smt_drain_review.py` compiles `g6lc_ooo_pkg`/`g6lc_iq` for the shared tb.
Stall-anatomy dumps `[smt-stall]`/`[coh-stall]`/`[l2-stall]` (`+smt_stats`) are
diagnostic, bounded, and not oracles. Evidence: `core/ooo/AGENTS-ooo-plan.md` T10g.

## Architectural resume and source-profile residual (2026-09-19)

`tb_g6lc_restart.sv` / `run_restart_bank.py` now test retirement-owned PC banking:
per-hart independence, two-port ordering, concurrent distinct-hart writes, redirects
over retirement, address zero, speculative cursor rejection and NH1 identity. The
old transport-owned bank fails `RESTART_ARCH_PC`; `RESTART_BANK_FAULT=1` reintroduces
that overwrite privately. Positive and checker-negative directions pass. Live-port
synthesis reports27 generic cells, no latches or SCCs. Artifacts:
`smt-retired-pc-{before,after,quality,fault}-20260919`. These checks supersede the old
bank test's transport-snapshot contract for fetch_B's drained handoff.

**Mixed-residency arm (2026-10-02, T13).** `tb_g6lc_restart.sv` gains `SmtDrainedHandoff=0`
scenarios: the switch-out frontier is banked and an inactive hart's later retirements leave it
alone; an inactive-hart redirect (port 2) replaces it; a same-cycle primary redirect wins over
the frontier; the drained configuration keeps retirement authority. `G6LC_MUT_PCBANK_RETIRE_MIXED`
(retire-fed bank under mixed, the pre-T13 behaviour) fails the first scenario and, at core level,
fails `ooo_fp_ooo` stage 11 on `g6lc64_smt2_ooo_int` with `tohost=11` (double retirement of the
`remu`/`c.addi` tail behind a 64-cycle `divu`) while the fixed tree is retirement-exact at
18,444 cycles. Full frozen integer set + FP suite 22/22 + mixed strict boot cycle-exact; the
fetch ownership rule (token + requester hart + window) emits zero `[fetch-own]` drops on every
run and leaves the drained anchors byte-identical. Formal `g6lc_fetch_{restore,hold,smt}` PASS.

The exact natural ELF6b2bad99... on model3b4fec56... reaches both initialized stacks
and records325,919/5,447,462 retirements at8M cycles, but strictDualPassed remains
false (`opensbi-architectural-pc-dual-20260919`). No supervisor payload completion.
The retained trace contains a 0x80 store to shared init_count_offset followed later
by a zero read from that word by the waiting peer. That visibility boundary still
needs a directed reproduction and ownership localization. The source-profile oracle
has independent unit refusals for timeout SUCCESS text, missing peer execution or
publication, non-S-mode stores and failure values. No firmware barrier is weakened.

## WT retained-copy freshness checks (2026-09-19)

`run_wt_fixup_review.py` drives live WT-wbuffer ports through reset, accepted stores,
legal transaction responses, tag lookups and delayed refills. Yosys lowered-RTL
simulation (not an unbounded proof) checks depths2/4: full-queue refresh, partial-byte
preservation, cache-hit ACK refresh, unrelated-copy preservation, and simultaneous
coalescing/retirement. Eight positives and eight checker negatives pass with reached
checkpoints. Four private mutations (capacity, byte mask, retirement, export) fail.
No vendor warning waiver was changed; the older timed Verilator leaf blocker remains
separate. Artifacts: wt-fixup-before-20260919, wt-fixup-export-before-20260919,
wt-fixup-quality-20260919, wt-fixup-fault-{capacity,bytes,retire,export}-20260919.

The opt-in +smt_mem_watch=HEX observer follows a physical word without controlling
DUT behavior. The pre-fix replay matches2,458,292 retirement lines against the frozen
natural-firmware run. It records correct STQ/data handoff, suppression of the full
fixup queue's same-word refresh at ACK, then a stale retained-copy load. See
opensbi-init-word-watch-20260919. End-to-end HSM and broad compliance stay separate.

## AMO result-dependency reproduction (2026-09-19)

`SMT_LRSC_DEP` in `smt_dual_active.S`, selected by `SMT2_REVIEW_LRSC=1` with startup
mode in `run_smt2_soak_review.py`, gives each hart a separate initialized word and
checks LR/SC data and its immediate consumers. Before repair, RVC/norvc fail at
410/420 cycles. Typed trace: LR placeholder WB0 atcycle324, dependent BNE consumes
0 versus2 at325, real LR retires2 at330. After the readiness repair, the branch
issues at331 with2/2 from RF. RVC/norvc pass597/594 cycles; result-corruption control
fails. RS2 and ALU-consumer variants also pass both encodings and reject the negative.
Artifacts: smt2-lrsc-dependency-{before,after}-20260919,
smt2-lrsc-{rs2,alu}-after-20260919. Source/ELF/model identities and explicit tohost
stores are retained. These are directed checks, not an LR/SC eventuality proof.

## PMP compiler scheduling and strict HSM completion (2026-09-19)

`run_pmp_transition_review.py` retains all PMP assertions and treats LATCH/UNOPTFLAT
as errors. The baseline isolated build stops on the vendored lzc packed-array
feedback warning. A private split_var control for lzc index_nodes/sel_nodes builds
and passes valid NAPOT transitions; both the independent checker-negative and
corrupted-size controls fail. Independent combinational matching proofs pass for
PLEN32/56 with all NAPOT address/configuration inputs; size mutation fails both.
These prove address matching, not all PMP permission modes or physical timing.
Artifacts: pmp-transition-split-{quality,fault}-20260919,
pmp-napot-match-{positive,fault}-20260919.

With that same control and unchanged RTL/ELF, the full-core source profile extends
all18,502,243 lines of the prior assertion-stopped retirement trace and reaches
strictDualPassed=true at12,765,628 cycles; counts333,635/8,932,406. Both supervisor
seen stores and successful tohost store are mandatory. No check or waiver was
removed. Artifact: opensbi-counter-split-dual-20260919. This closes the directed
source-profile HSM completion gate, not broader formal or ISA qualification.

The compiler control also unblocks the timed WT-tag leaf. Its fixture now identifies
A/B requests by distinct word offsets in the same cache index, fixing the prior
ambiguous reference tag. Five positives, five checker negatives and five restored-
selector failures pass at depths0/2/4: wt-tag-timed-split-{after,fault}-20260919.
Use WT_TAG_COMPILER_CONTROL with the retained split-counter.vlt; default toolchain
settings are unchanged. This supersedes the earlier timed-leaf build blocker only
for this pinned, explicitly controlled recipe.

## OoO ownership continuation (2026-09-19)

`tb_g6lc_review_dispatch` cases11–14 exercise reused-PRF cancellation, retained/new
waiters, bypass after real WB and exception data availability. Cases15–17 exercise
cancelled-retirement map poisoning, incorrect physical frees and release of a new
checkpoint through an old cancelled tag. The latter run with cancellation in port0
and with an older live retirement in port0 plus a cancelled slot in port1. Six
positives, six checker negatives and six single-mechanism faults match. No direct
DUT state is forced. Whole-vector timed input drives avoid the recorded Verilator
packed-part propagation artifact; PRF RTL is unchanged.

Artifacts: ooo-qualification-{owner,fault,regression,rename,lsq,smt,fp}-20260919;
ooo-drop-{before,after,map,free,checkpoint,regression,wb}-20260919 and corresponding
ooo-drop-dual-{after,map,free,checkpoint}-20260919. Dispatch16/rename22/LSQ24 and
both illegality controls pass at their fixture scope. `run_ooo_validation_review.py`
retains live-port generic synthesis; final86,824 cells/state6,250, zero latches/SCCs.
The fresh SMT2 drop-regate model is byte-identical to the passing c421aedc... model.

Rename formal now uses current count/head state and passes the existing12-step BMC.
The false-x0 checker has a four-step SAT counterexample (`ooo-rename-checker-sat-20260919`).
The broad follow-up has11 formal task passes; fetch-IQ remains failed/unresolved:
its engine counterexample was retained and prolonged witness/cover processing was
interrupted, not declared PASS. Default lint8/54 and synthesis32/5 warnings remain;
strict standalone slang still skips. No full OoO, ISA compliance, per-hart fairness
or physical sign-off follows from these component results.

## Dual-runnable fixed-work service measurement (2026-09-19)

`SMT_BALANCE` and SMT2_REVIEW_BALANCE=1 add a separate M-mode microbenchmark, not a
firmware edit. The paired RVC/solo binaries have identical text; data chooses active
workers. Each hart checks sum/XOR values and publishes its sum after512 iterations. Typed ROI
markers and an exact ordered body-PC oracle reject missing, duplicate, reordered or
wrong-hart events. RVC/norvc and both solo modes pass; result corruption fails and
observer-off replay matches. Nineteen tooling tests pass, including parser negatives.
Artifact: smt2-balance-ordered-20260919. RVC common-window shares49.9264%/50.0736%;
weighted speedup0.90234, worst slowdown2.21795x versus matched solo runs. These are
retirement-service observations, not per-cycle readiness, bounded fairness, proven
saturation, cache-RTT attribution or Linux qualification. No adaptive RTL is enabled.
The existing reset-rendezvous and LR/SC modes re-pass both encodings and their
negative controls: smt2-balance-{startup,lrsc}-regression-20260919.

Attribution observers (2026-09-19): `smt_sched_trace` in g6lc_thread_select.sv and
`smt_rtt_trace` in cva6.sv, both read-only inside translate_off; SMT2_REVIEW_ATTRIBUTION=1
enables them and computes sched/RTT metrics over the measured common window. Parsers
reject non-monotonic state, a switch without its decision, a mis-counted drain wait,
overlapping decisions, a reissued load tag and a dead observer; a window that performs
no load is reported, not rejected. 27 tooling tests pass. smt2-balance-attr-final-20260919:
served 2834/2831 cycles, ready-denied 2831/2834, longest denial 68, quiesce 332, 83
starvation handoffs with zero quantum/miss/abort, drain wait exactly 3 cycles each.
Cache RTT is NOT measured by this workload (register-only body, zero in-window samples).
Boot preservation on the instrumented model: opensbi-attribution-dual-v3-20260919,
strictDualPassed=true, 12,765,628 cycles, 333,635/8,932,406 retirements.

## Shared-core capacity measurement refinement (2026-09-19)

SMT_ASYM in smt_dual_active.S now elects the last publisher atomically to check all
active result/done words; early finishers park regardless of hart index. The previous
fixed-hart polling reporter contaminated the swapped compute tail. The existing
run_smt2_soak_review.py adds solo controls for each role on each hart, separate common/
per-hart/core windows, observer-off replay for both shared arms, and exact64/0 per-role
load counts. It compares a shared-core batch against matched solo work, not equal
thread counts. Simulation-selected cycles are labelled as such, not useful service.

smt2-core-capacity{-norvc,}-20260919:12 positive cases,2 failing-capable result controls,
4 observer-off equivalence replays. RVC shared/solo-time ratios0.92859/0.92649;
uncompressed0.92574/0.92733. No throughput win, saturation, PMU ABI or Linux claim.
The model remains2ce91d..., preserving the independently recorded HSM baseline.
36 unit tests include reproduced refusal of foreign-role work outside the expected
span and RTT window-end accounting (later completion cannot erase an outstanding
request at the measurement boundary). Cache-level attribution remains absent;
7-cycle RTT is not a hit predicate. Existing tier-T headers retained; no new link set,
RTL, ISA/DTS, timing, area or DFT change in this increment.
Symmetric, startup and LR/SC modes re-pass with negatives on the same model in
smt2-capacity-{balance,startup,lrsc}-regression-20260919. Default remote lint/synth
passes at8/54 and32/5 warnings; SMT2 at1/31 (lint has no configured remote baseline).
Both aggregate gates remain incomplete because standalone-slang checks are skipped
on the builder; no --allow-skips promotion or verification-policy change.

## SMT counter-ownership probe (2026-09-19)

`SMT_PMU` in smt_dual_active.S, selected by SMT2_REVIEW_PMU=1, writes distinct
mhpmevent3 selectors from each hart in a handshaked order and reports the peer-visible
readback, with mscratch as the architecturally per-hart control. Three arms: the shared
hypothesis passes, and both the banked hypothesis and a control-value corruption fail,
so the probe discriminates the two designs rather than only confirming one.
smt2-pmu-ownership-20260919 (pre-repair, SMT2_REVIEW_PMU_SHARED=1): hart1 observed1,
hart0 observed2, mscratch0x100/0x101 — shared selector, banked mscratch.
smt2-pmu-banked-v2-20260919 (post-repair, model80ad8af0...): hart0 observed1 and
hart1 observed0, countersArePerHart=true, with the shared signature now the failing
control. The banked signature is (1,0) rather than (0,0) because hart0 legitimately
reads back its own earlier write; the run corrected that expectation. The default
polarity expects per-hart banks, and SMT2_REVIEW_PMU_SHARED=1 reproduces the old one.
Boot preserved on the repaired model: opensbi-pmubank-dual-20260919 strictDualPassed=
true,12,765,628 cycles,333,635/8,932,406. Asym/balance/startup/LRSC regressions pass;
36 tooling tests. A separate RV32 user-mode `hpmcounterNh` read defect (wrong
comparison and wrong base constant, giving an out-of-bounds counter index) was fixed
by inspection; it is live in `cv32a6_imac_sv32`, which now lints clean remotely, but
no directed RV32 counter test exists because the SMT2 flow has no RV32+Zihpm profile.
`SMT_PMUEVT` (SMT2_REVIEW_PMUEVT=1) then checks that the counts themselves are per-hart:
both harts select "load accesses" and run quotas of 256/768 loads across many handoffs,
reading their own mhpmcounter3 either side. smt2-pmuevt-attrib-20260919 measures exactly
256 and 768, with the ~1024 shared/cross-attributed arm and a corruption arm both
failing. Bounds are asserted rather than an exact count because the event ORs the commit
ports. `SMT_PMUMISS` (SMT2_REVIEW_PMUMISS=1) closes the cross-switch case that commit-derived
loads cannot reach: hart0 strides 64 times past the 32 KiB D$ while hart1 issues no
memory access but stays schedulable throughout. smt2-pmumiss-isolation-20260919 measures
hart0 = 64 misses and hart1 = exactly 0, with a leak-accepting arm and a corruption arm
both failing. Still unqualified: SBI PMU mapping, counter save/restore across context
switches, and an RV32+Zihpm profile for the RV32 hpmcounterNh read fix. mcycle is conformant by the spec's own wording ("clock cycles executed
by the processor core on which the hart is running") and is not a per-hart service
metric; minstret is per-hart and gated by commit hart id.

## OoO commit-produced results never reach the PRF (2026-09-19)

`tb_g6lc_review_dispatch` scenario 19 (`REVIEW_RTL_LATERESULT=1`) models CSR and LR,
whose architectural results `commit_stage` substitutes at commit
(`wdata_o=csr_rdata_i` / `amo_resp_i.result`) and which therefore never appear on the
execute writeback bus. The producer writes back only placeholder 0x0BAD, commit
supplies 0x1234, and a consumer renamed against that destination is checked.
ooo-lateresult-confirmed-20260919 records matched=true against the expected failure
`DISPATCH_LATERESULT`: **the consumer read 0x0BAD**. Now REPAIRED — dispatch mirrors the
architectural commit write into the PRF keyed by `commit_prd`, scenario 19 passes, and
`REVIEW_RTL_LATERESULT_FAULT=1` restores the missing mirror so it fails again.
Reachability was verified in source
— `g6lc_ooo_dispatch` writes the PRF only from `wb_data_i`, every dispatched
instruction is renamed, `flush_commit_o` is asserted for SC/RMW but explicitly not for
LR and not for CSR, and `issue_read_operands` prefers the PRF operand over the regfile
read when renamed. Scenario 19 is now the positive gate with
`REVIEW_RTL_LATERESULT_FAULT=1` as its failing control. `OoOEn=0` remains the default,
and `g6lc64_smt2` rebuilds byte-identical, so no configured target changed.

## OoO late writeback after trans_id reuse (2026-09-19)

`tb_g6lc_review_dispatch` scenario 18 (`REVIEW_RTL_TIDREUSE=1`) reaches the case
scenarios 11-14 cannot: it cancels a victim holding trans_id 2, retires the branch,
drops the victim so the id and its physical register are freed, reallocates id 2 to a
live instruction, adds a consumer of that instruction, and only then delivers the
victim's late result. ooo-tidreuse-confirmed-20260919 records matched=true against the
expected failure `DISPATCH_TIDREUSE`: the stale 0xDEAD woke the new owner's consumer and
became its operand.

**Interpretation corrected after an FU survey:** this is a latent contract dependency,
not a live defect. No current writeback source can produce the stimulus — `load_unit`
uses a sticky per-slot flushed flag and frees a slot only when its response returns,
`mult`/`serdiv` gate on `~flush_i`, ALU/branch/CSR hold no in-flight state, and
CvxifEn=0. Scenario 18 is therefore retained as a **contract probe**, recorded as an
expected failure rather than a passing gate: it documents what dispatch would do if a
future writeback source stopped suppressing flushed results, and is the regression that
would catch it. No repair is implemented, and `OoOEn=0` remains the default.

## SMT memory-service sweep (2026-09-19)

`SMT2_REVIEW_MEM_DEPTH` retargets the asymmetric memory role (`ASYM_MEM_ITERS` /
`ASYM_MEM_SUM`, stride 1024 over a 256 KiB buffer) so miss depth sweeps with everything
else fixed; the expected checksum is recomputed per depth, so a wrong depth fails the
oracle rather than silently measuring less work. smt2-memsweep-d{16,64,256}-20260919
give ratios 0.9557/0.9551, 0.9286/0.9265 and 0.9028/0.9057 — monotonically worse with
memory pressure. The -rtt- variants add the load observer: median and max latency are
7 cycles in every configuration, so the degradation is serialisation, not interference.
Depth 64 reproduces the previously recorded 0.929/0.926, so the sweep is consistent
with the earlier fixed-depth result. No RTL changed; no policy qualified.

## SMT idle sibling and per-hart IPI wake (2026-09-19)

`SMT_IPI` (SMT2_REVIEW_IPI=1) parks hart1 in WFI with MSIE set and mstatus.MIE clear,
runs hart0's fixed 512-iteration body beside it, then wakes the peer through its own
CLINT MSIP slot; hart0 asserts its own mip.MSIP stays clear, checking per-hart IPI
routing. Arms: wfi-sibling, solo0 baseline, and a result-corruption negative. The
oracle refuses any run where the halted peer retires measured work, with a unit test
supplying exactly that case. smt2-ipi-wake-20260919: 2082 vs 2061 cycles (1.0102x),
peer retired zero, IPI woke only its target. Covers idle-sibling cost and MSIP routing
only — no Linux IPI path, no timer/PLIC wake, no adaptive policy. 40 tooling tests.

## SMT Zihintpause yield hint (2026-09-19)

`SMT2_REVIEW_LOCK_PAUSE=1` adds a PAUSE (emitted as the raw 0x0100000F word, so the test
does not depend on the assembler advertising zihintpause) to the waiter's spin loop in
`SMT_LOCK`; everything else is identical, making the hint the single variable.
smt2-pausehint-lock-nohint-20260919 vs -hint-v2-: holder section 4462 -> 2837 cycles
(2.1618x -> 1.3719x) with mutual exclusion still asserted by the same oracle.
smt2-pausehint-inert-oldmodel-20260919 is the no-op control: the pre-change model on the
identical source reproduces 4462/2148/2064/2066 exactly, proving the RTL is inert when
software never hints. Boot preserved (opensbi-pausehint-dual-20260919, 12,765,628
cycles). The `[smt-sched]` reason field is now 4 bits with `yield` as MSB; the parser and
its fixtures were updated, and the existing reason-accounting tests still pass.
Not covered: WFI-based yield, Linux/firmware use, and the residual 1.37x is untuned.

## SMT dependency-limited pairing (2026-09-19)

`SMT_DEP` (SMT2_REVIEW_DEP=1) reuses `asym_metrics`/`asym_capacity` with roles `dep`
(three multiplies chained through one register) and `ind` (same instruction count,
independent destinations), 512 iterations, six arms plus a corruption negative. The
body-PC map now keys on roles present in the binary, so an unassigned role compiled
into the same image is still detected — a unit test pins that. smt2-dep-ceiling-v5-20260919:
solo dep=4123 vs ind=3108 cycles (0.62 vs 0.82 IPC), shared batch ratio 0.8985 in both
role orders. Measures forfeited issue slack only; qualifies no policy and changed no RTL.

## SMT lock holder / spinning waiter (2026-09-19)

`SMT_LOCK` (SMT2_REVIEW_LOCK=1) has both harts contend for one AMO lock with identical
512-iteration critical sections, plus same-hart solo controls and a result-corruption
negative. The oracle asserts the mutual-exclusion property — the sections must be
disjoint in time — before measuring them, and a unit test feeds it overlapping sections
to show it refuses them. smt2-lock-holder-v2-20260919: exclusion holds; the holder's
section is 4846 cycles contended vs 2066 solo (2.3456x) while the waiter spins and
retires only spin instructions, and the second holder runs at 1.0397x once the peer has
finished. This measures wasted shared-core capacity under contention; it qualifies no
scheduling policy, spin hint or Linux behaviour, and no RTL changed. 38 tooling tests.

## P0–P2 continuation qualification boundary

Predictor recovery is microarchitectural and indirectly constrained by base-ISA
control flow: `tb_g6lc_review_ckpt` in `verif/tb/core/tb_g6lc_rtl_review.sv` adds
cases 5/6 for dropped-snapshot ownership after stored entries drain, and recovery
while empty. Proxy `run_rtl_audit_review.py` with `REVIEW_RTL_CKPT=1` reproduces
old-RTL failures and passes seven positives/five expected-failure controls after
the desync clear repair (`review-ckpt-after-20260916`). One-hart leaf synthesis
is check/latch clean. This does not qualify full predictor/SMT2 or OoO recovery.

`run_rtl_audit_integrations.py` now fault-tests its preservation comparator and
requires ordered nonempty retirement identity with only cycle stamps removed,
plus exact captured operand traces. The weaker overlap-v8 multiset/duplicate
normalization could hide reordering/loss. Its raw runs remain diagnostic; their
stronger preservation claim is withdrawn pending independent validation. No old
architectural analysis is inherited merely because normalized traces match.
Reclassification reads captured artifacts; it is not a new RTL execution.

The concurrent L2 HUM bench now models multiple outstanding read jobs and adds
cases 8–11 for MLP engagement, collector/issue versus retirement collisions, and
blocked data installation. `review-l2-hum-clean-v1` passes 22 records after the
counter/tag and elaboration/control-block repairs. Three isolated old-assignment
mutations are detected by the corresponding contract checks. RR0/RR1 512 B/two-way/
two-MSHR/two-bank synthesis reports zero check problems/no latches; SRAM model
warnings remain. The runner's optional `REVIEW_L2_HUM_SYNTH=1` runs that smoke,
and `REVIEW_L2_HUM_FAULT=collect|issue|install` reproduces the controls in copied
sources. This does not qualify same-ID reorder, concurrent writes/atomics,
invalidations, L3/prefetch integration or the still-serial main leaf bench.

### Read ownership and atomic transport continuation

`tb_g6lc_l2_hum.sv` now scores accepted requests per AXI ID and holds offered ARs
until handshake. Cases 12–19 exercise same-ID hit/bypass/waiter ordering,
nonadjacent merges, held AR, different-ID hit-under-miss and same-ID MLP. Cases
20–27 add independent B/R delay/backpressure and no-R write controls. Before RTL
repairs, five read/channel cases and three atomic-lifetime cases fail as predicted.
After repairs, `review-l2-atop-after-v1` passes 28 positives and 26 data-oracle
negatives, with small RR0/RR1 synthesis checks. The atomic model checks transport
only; it does not perform arithmetic or update memory.

The default-direct stack fixture repeats 54 records successfully with both RR0/RR1
synthesis checks (`review-l2-stack-direct-v2`); the existing MSHR-only suite passes
18 records (`review-mshr-id-query-regress-v1`). `CHAIN_L3=1` places a vendor
`axi_cut` between L2 and a two-MSHR L3 and passes 34 records
(`review-l2-stack-chain-v4`). Direct abutment still fails Verilator's UNOPTFLAT
gate, which is not waived; `review-l2-stack-scc-v1` separately finds zero SCCs in
the matching lowered two-cache fixture.

`verif/tb/l2/tb_g6lc_pf.sv` with `run_pf_review.py` covers server-prefetch response
ownership: reserved-ID demand bursts, non-aliasing demand progress under an
outstanding prefetch, and no injection while upstream owns the reserved ID. The
pre-change RTL fails all four scenarios with three distinct tokens plus a latch
error; the repair passes 8 records and fixture synthesis with zero SCCs. Prefetch
accuracy and bandwidth are not covered, and no broader cache, coherence or ISA
coverage promotion follows.

Invalidation-source ownership adds two scenarios: invalidation during an active fill
(serve the attached requester, install nothing, force a refill) and a write
self-invalidation displaced by a same-cycle external snoop. Refills are counted at
the L2 master boundary so the checks stay valid when an outer cache absorbs them.

`tb_g6lc_review_rename` gains checkpoint-retirement scenarios (retired slot reuse,
recovery preserved across a retirement) and `tb_g6lc_review_dispatch` gains an LSQ
group-credit scenario. Both have fault controls that restore the defective behaviour
(`REVIEW_RTL_RENAME_FAULT=release`, `REVIEW_RTL_CREDIT_FAULT=1`) and must fail.
Scenario 30 covers replacement-metadata port scheduling under `RR_EN=1`, measuring the
read/install collision and any lost read structurally at the RAM interface, sweeping
the phase to reach the collision and failing as inconclusive when none occurs;
`REVIEW_L2_HUM_RR_FAULT=1` restores the original schedule and must fail.

`tb_g6lc_review_dispatch` gains a `MDP` parameter so `MemDepPredEn=1` can be
elaborated; `REVIEW_RTL_MEMDEP=1` promotes feedback to an error and `REVIEW_RTL_LATCH=1`
promotes latch inference to an error.

Final re-gate: `review-l2-rr-regate-v3` 60 cache records with synthesis and
`review-core-final-regate-v1` 66 records across the core suites (the earlier
`review-l2-final-regate-v1` 58-record gate predates scenario 30).

## Instruction-supply review tests (2026-09-15)

| Contract | Test / execution | Scope and result |
|---|---|---|
| Accepted instruction order, bytes, hart and predicted target | `verif/tb/core/tb_g6lc_fetch_queue.sv`; proxy `py verif/regress/remote/run_fetch_queue.py` with explicit source files | Independent accepted-stream scoreboard. Before: sparse input skips an older entry at t=35 for 4/8 slots, dual issue. After compaction: 2-slot/I1/H1, 4-slot/I2/H2 and 8-slot/I2/H2 PASS, including stalls, flushes, backward packet PCs and CF target accounting. Leaf diagnostic, not two-active-core execution. |
| Address admission independent of checkpoint payload (C0) | `tb_g6lc_fetch_queue.sv` `-GCHECKPOINT_FEEDBACK=1`, `+checkpoint_negative`; isolated `build-platform/workspace/build/storamic-cpu-36/verify.py` | Checkpoint index allocated from `consumed_o` and checked at retirement. Original rejects strict UNOPTFLAT. Candidate passes 2/I1/H1 (RVC on/off), 2/I2/H2, 4/I2/H2, 8/I2/H2 with PGO models; checkpoint and PC oracles reject. Six-geometry formal projection is equivalent and mutants reject. Synthesis has 56,651 cells unchanged, with 0 latches/SCCs. Full-core diagnostics drop by 2 in both origins. Selected evidence, not C0 qualification. |
| Implementation cost / synthesizability | Proxy `py verif/regress/remote/run_fetch_queue_synth.py` with the same copied sources | Four-slot/I2/H2 live-port generic fixture, exceptions tied off. 25,618→22,354 cells; sequential count unchanged; no latches/check errors. Not physical area, full-core synthesis or STA. |
| Live fetch assertions and non-vacuity | `g6lc_fetch_{iq,realign}.sby` now have separate `bmc` and `cover` tasks; proxy `py verif/regress/remote/run_fetch_formal.py` | Fixed impossible NH=2 bound and made free stimulus explicit top-level ports. Covers/assertions must pass independently; prior vacuous PASS withdrawn. IQ raw-opcode non-interference and reduced formal envelopes remain review gates, not program-order proof. |
| SMT2 checked-work witness | Proxy `py verif/regress/remote/run_checked_work_review.py`, model path+SHA and compiler prefix explicit | Rebuild source, record ELF/recipe/disassembly, verify zero compressed opcodes in norvc cases, VT1/model-bound cookie verdicts. With queue compaction alone, RVC N1 PASS and norvc N1 FAIL. After same-cycle expected-PC repair, both N1 variants PASS (131,072 / 137,216 cycles); both N2 still no verdict by 500k. `mini_fetch_target_prefix.S` is a short warmed same-window jump control, not a replacement for the full regression. No dual-active SMT2 qualification. |

Follow-up regressions: `mini_fetch_redirect_chain.S` is a byte-identical
no-verdict→PASS witness for an architectural redirect whose target is another
taken branch. Existing `mini_ipi_hart1_sp.S` passes; IPI-started checked-work
still fails and the original no-IPI N2 case remains a negative activation
control. Final SMT2 lint/elaboration and full-core synthesis pass. The
realigner's eight-frame BMC and five covers pass after an equivalent bounded
index rewrite; its assumptions still restrict input alignment and geometry.
`g6lc_fetch_iq_order_props.sv` now exposes free inputs, accepts sparse/arbitrary
PC packets and checks a watched accepted entry against independent occupancy
and output progress; it is not replaced by IQ self-composition. Both its cover
and ten-frame BMC timed out at 120 seconds; no final safety verdict is claimed.

Typed restart follow-up: `g6lc_operand_trace.svh`, `run_operand_trace.py` and
`run_operand_analysis.py` add allocation-generation/hart correlation, actual
execution/LSU events, observer-off/on fingerprints and an independent integer
retirement model with an injected-operand negative control. They expose missing
unissued instructions at switch and then a foreign-hart redirect despite a
cookie PASS. `tb_g6lc_restart.sv` / `run_restart_bank.py` exercise bank ownership,
valid-zero/invalid-source handling and redirect collisions. Selector/routing
proofs and covers in the already-listed `g6lc_fetch_smt.sby` pass. None of these
supersedes full SMT qualification or the still-open IQ proof.

Source/build/run snapshots are under `remote-runs/review-*20260915/` and
`remote-runs/review-20260915/`; these diagnostics do not emit strict
`G6LC_EVIDENCE`. No architectural coverage status is promoted.

### Circular IQ verification follow-up (2026-09-16)

`tb_g6lc_fetch_queue.sv` now independently predicts acceptance from logical
occupancy as well as checking emitted PC/bytes/hart/exception/prediction. Both
the timestamp baseline and circular-head candidate pass five C/no-C leaf
configurations, including carry-only partial acceptance, target FIFO pressure,
arbitrary ready, flush, concurrent pop/push and 70,000 accepted no-flush
iterations per configuration. Each rejects `+oracle_negative`. The runner
validates the private runtime header and compiler dependencies. Matched generic
synthesis is 22,354 to 20,085 cells and 5,954 to 5,426 sequential cells; the
fixture still ties exception/carry inputs off, unlike the simulation checker.

`run_restart_review.py` with `REVIEW_IQ_RING=1` builds one fresh observer-capable
SMT2 model from the validated snapshot plus candidate IQ, directly against the
corrected runtime. All thirteen run records pass: two encodings with off/on
positive and witness controls plus witness repeat, redirect-chain, and both
48 KiB/hart workloads. The independent reference checks 13,696 RVI / 14,202
mixed C/I retirements and 25,774 operands each; one peer-flag read per witness
is not covered by the local load-value oracle. Both injected-operand controls
are detected. Off/on fingerprints and repeated enabled traces match; witness
trace hashes also match the preceding corrected-runtime references. This is
not a newly built observer-absent control or a throughput benchmark.

The rewritten `g6lc_fetch_iq_order` checks watched accepted metadata and logical
bank occupancy without DUT age stamps. Both modes initially time out at 120
seconds. With `REVIEW_FORMAL_TIMEOUT=600`, unchanged twelve-frame BMC passes
(ABC: no asserted output through twelve frames); twenty-frame cover still
expires. Additional partial-carry reachability is logged, but its final witness
dump is interrupted. `review-iq-ring-order600-20260916` preserves separate mode
statuses and the task-file hash; the all-PASS runner correctly returns nonzero.
Partial reached covers are not a complete PASS, and BMC is not an unbounded proof.
Yices is absent remotely; no solver installed or assumption weakened. SMT2
lint/strict elaboration passes; physical/full-SMT qualification and raw-opcode
non-interference remain open. Artifacts: approved C: `review-iq-ring-*20260916`
with remote originals retained. No whole-ISA coverage status is promoted.

### Invalidation leaf and bounded fetch-supply observation (2026-09-16)

`tb_g6lc_inval_bus.sv` uses independent per-target queues to check global
admission, output order/flags and blocked/coalesced status. The original N3/D2
passes a basic control and fails mixed-target admission plus coalesce/sole-pop
preservation. The candidate passes N/D 1/1, 2/1, 3/2, 4/3 and 4/4 with directed,
wrap and 600-cycle deterministic streams; all ready-observation mutations fail.
`run_inval_review.py` runs through the credential-cache proxy with the pinned
corrected Verilator runtime. Its quality mode checks eight-step N3/D2 local
admission/status/departure safety, both covers and a checker negative; original
RTL fails. This is not unbounded full-FIFO/coherence qualification.

Artifacts: `review-inval-before-20260916`, `review-inval-after-20260916`,
`review-inval-quality-20260916`; `review-inval-clean-tb-20260916` repeats all
five positives/negatives warning-free after test-only width/loop cleanup.
Paired generic synthesis has 1900→1860 cells at
N3/D2 (372 state cells), 6528→6623 at N4/D4 (988), and zero at N1/D1. No new state
or physical claim. Full platform verify was dry-run only; its SKIPs and missing
remote build-platform CLI do not qualify the gate. Hub/inclusive integration
remains open; the protected one-core SMT2 path and core RTL are unchanged.

`REVIEW_FETCH_SUPPLY=1` in `run_checked_work_review.py` analyzes already captured
traces with source/model/ELF/observer identity checks. In [5182,29986), 24,804
complete clock rows contain 1,378 loop intervals and 12,402 requests/responses,
IQ transfers, decoded allocations and retirements. Request interval is two
cycles; response latency after acceptance is one. No misses or mispredictions
occur in that interval. Missing-row and wrong-PC negatives are rejected.
`review-fetch-supply-analysis-20260916` is bounded core-0 analysis, not a new
model run, full-ROI measurement or multicore speedup. IQ-empty and backend-stall
cycle counts are not observed and remain explicitly unavailable.

### Hub transaction-lifetime baseline (2026-09-16)

`tb_g6lc_coherence_hub.sv` and `REVIEW_HUB_BASELINE=1` reuse the exact L2 bench
AXI types and private runtime. The N2/OT4/invalidation-depth2 broadcast fixture
passes its basic response-owner/ID/data control and catches an observed-data
mutation. Five separate scenarios fail: held AR payload, held AW payload, held
AR ID after an old response frees a lower slot, AW eligibility with a single
free slot/no AR, and accepted-write invalidation retention (3 accepted/completed,
2 delivered). The memory responder completes AW+W before B; consumer readiness
resumes at cycle 32, with a 128-cycle delivery bound.

`review-hub-before-20260916` records these as expected baseline failures, never
hardware qualification. Hub RTL is unchanged. Existing LR width/block-local latch
warnings are recorded; no mapped hub synthesis or full coherence claim follows.
See `architecture/multi-core/README.md` for the transaction-reservation boundary
and why the current `aw_fire`-activated invalidation ready cannot be fed directly
back into AW grant.

### Hub held-address reservation follow-up (2026-09-16)

`REVIEW_HUB_RESERVATIONS=1` checks the retained owner/slot hold repair. Twelve
positives pass across N2 with OT4 and OT1: prior address/ID/credit failures,
simultaneous held channels, filling other slots without stealing a reservation,
stalled B/R response ownership, one-slot operation and reset while held. Both
response-data oracle negatives are caught. The separate invalidation retention
case remains failed (3 accepted/completed writes, 2 deliveries).

`REVIEW_HUB_QUALITY=1` passes eight-step binary hold/routing/ID-exclusion/credit
checks at N2/OT4, N2/OT1 and N1 identity. It assumes only the relevant AXI producer
contract for AR/AW stability while not accepted; it does not prove full response,
ATOP or coherence ordering. Both covers are reached; old RTL and a checker
address mutation fail. Paired generic synthesis has zero latches/check problems;
N2/OT4 cells 2760→2808, state cells 326→342; N4/OT4 5981→6238, 607→625; N1 zero.
The old OT1 write path was disabled by phantom AR reservation, so its much smaller
netlist is not equal-capability area evidence. Physical and platform gates remain
open. Artifacts: `review-hub-reservations-20260916` and
`review-hub-reservation-quality-20260916`; `review-hub-hold-starve-20260916`
repeats the matrix with 20-cycle held-request checks. No protected SMT2 core/config change.

### L2 MSHR sizing comparison (2026-09-16)

`run_l2_size_review.py` snapshots the existing full L2 leaf and uses the corrected
private Verilator runtime. The bench adds opt-in live-MSHR accounting and full
accepted-port tracing; static fixture MSHR_DEPTH defaults to4 as before. Depths
16/8/4/2 have identical17 phase reports and timestamped transactions in service
profiles(6,0)/(24,3), totaling31108/61659 cycles. All have peak one,1348 allocations
and completions;24 positive observer controls and8 occupancy-error negatives
are checked. Existing data/ID/length, policy, bypass/ATOP and AMO checks remain.

`review-l2-size-20260916` stores the raw runs/synthesis;
`review-l2-size-assessment-20260916` excludes scope metadata and separately reports
fixed data macros. Depth16→2 removes874 sequential cells in both fixtures;
512 B/two-way generic23953→18913,4 KiB/four-way logic33647→28840 outside data RAM.
No physical/production-cache area or throughput gain is claimed.

`review-l2-occupancy-v2-20260916` proves one-live/slot-zero/no-waiter invariants
at depths16 and2 using a four-frame base and two-step binary induction, with no
input assumptions, live/completion covers within16 and a failing index mutation.
An earlier hierarchical-enum frontend error is retained; the workaround validates
source encodings. This is not all-geometry bus-data equivalence. Production
configuration, named SMT2 behavior and full platform/physical/coherence gates
are not promoted by these reduced leaf checks.

### Depth-two production-shaped integration and promotion (2026-09-16)

The real 256 KiB/eight-way/four-bank leaf passes depths 16/8/2 with identical
17-phase and timestamped-port results: 31,704 reads, 591 writes, 30,822 completed
miss allocations and 668,512 cycles. Nine positives and three occupancy negatives
are checked. The initial frontend unroll-limit failure occurs only in synthesis;
`review-l2-production-area-20260916` reuses the completed simulations and raises
the frontend limit. Its mapped controller/MSHR/bank portion excludes one tag
module and four unchanged data macros: 15,539/12,727/10,844 cells and 1,625/1,127/751
state cells for depths 16/8/2. This is not total-cache or physical area.

`review-l2-occupancy-production-v2-20260916` proves occupancy by two-step induction
at those dimensions with tag-hit/bank-conflict as arbitrary formal cutpoints.
Live/completion and checker controls pass. It proves control for arbitrary cache
outcomes, not correctness of the cut tag/data circuitry.

`review-l2-size-integrations-20260916` builds matched SMT2 16/2 and stream8 8/2
models with current IQ/predictor/hub/invalidation RTL on both sides. Elaboration
checks effective geometry/depth. SMT2 passes all 13 records per model with equal
cookies, retirement/operand traces and independent analyses; stream8 matches ten
positive records plus its expected negative, including ROI and retirement data.
Only the package depth and private observer/geometry-probe text differ, with
those exact differences normalized and checked. Child evidence is captured under
`review-l2-integration-evidence-20260916` without rerunning workloads.

The two named packages now explicitly select depth 2 and match the tested package
hashes exactly (`b61109d7…` SMT2, `f2c564c9…` stream8). Generic inference and other
packages remain unchanged. No new throughput, full-platform, physical, broad
ISA/FP or coherence sign-off follows; the hub's notification-loss case remains
open. Prior unchanged-default result flags are kept as historical run records.

### Broad RTL review component and preservation gates (2026-09-16)

`tb_g6lc_rtl_review.sv` and `run_rtl_audit_review.py` cover OoO IQ availability,
dispatch/WB coincidence and exact-capacity admission; MSHR merge capacity and
concurrent pop/complete; TAGE decay; and source-selected inclusive acknowledgments.
The repaired component matrix has54 positive/negative records. Baseline basic
controls pass while the authored defect scenarios fail. Earlier checker-container
initialization and indexed stimulus issues are retained as testbench attempts,
not hardware defect evidence. The L3 seam is extracted from live cluster source
and uses the real inclusive leaf, not a full-cluster simulation.

Quality evidence is separated: `review-rtl-audit-iq-proof-v5` has reset base plus
two-step watched-readiness/capacity induction, stable symbolic witness inputs,
live-TID uniqueness assumptions and wait/drain covers; rest-v3 has ten-step MSHR
admission/count/uniqueness plus three covers; tail-v7 has TAGE prediction-output
induction and the inclusive ready equation, with checker negatives. Earlier
watcher/lowering/induction/internal-equivalence attempts are not promoted as passes.
The TAGE miter asserts useful-state zero instead of assuming it or equating the
intentionally changed internal counter.

`review-rtl-audit-integrations-v1` builds fresh four-file-overlay candidates and
matches all24 prior depth-two SMT2/stream8 records byte-for-byte where applicable:
cookies/cycles, retirement/operand traces and ROI reports. Prior independent SMT2
reference analyses therefore remain bound to identical new traces. OoO is off in
these packages. `review-rtl-dispatch-contract-v1` separately reproduces an accepted
store that does not issue in eight cycles while ALU control passes; it remains
known-red. Full OoO/L3/nonblocking, broad ISA/FP/physical and platform claims are open.
See `architecture/remaining-upgrade-sequence.md` for the reviewed paths and costs.

### IQ induction and complete cover set (2026-09-16)

The later `g6lc_fetch_iq_order_props.sv` keeps all original safety assertions and
input assumptions, adding asserted bank/pointer and watched-storage invariants.
Live predicted-CF counts relate the instruction banks to the two-entry target
FIFO; the watched target is checked at its prefix-CF rank. The helper counts
fit 0..32 exactly in six bits. No production RTL changes are made by this pass.

`review-iq-sat-binary-20260916` passes a four-frame reset base check and temporal
induction at length two. This is unbounded safety for the existing reduced
four-slot/two-hart/two-issue/32-bit/ASIC/non-hypervisor envelope, not all product
geometries. `review-iq-sat-binary-negative-20260916` detects a copied-RTL one-bit
instruction-output error. `review-iq-cover-binary-20260916` reaches all 12 cover
predicates within 28 steps, with a constant-false negative kept unreachable.
The no-flush drain witness is full (count 32, all banks full) at step 11 and
empty at step 27 with no intervening flush. Existing full-to-empty coverage
alone could have used a flush, so both predicates remain explicit.

Runner flags: select `g6lc_fetch_iq_order` and `REVIEW_FORMAL_TIMEOUT=600`;
`REVIEW_FORMAL_MODES=prove` plus `REVIEW_FORMAL_SAT_PROVE=1` selects safety
(add `REVIEW_FORMAL_NEGATIVE=1` for the bit fault), while mode `cover` plus
`REVIEW_FORMAL_SAT_COVER=1` selects reachability. SAT preprocessing/geometry
validation rejects unsupported overrides. Default mode order, timeout limits,
source/task hashing and incremental results are preserved. Binary-state SAT
matches the SBY bit-state domain; the discarded X-state induction experiment
is not evidence of a reachable hardware failure. The prior BMC and timeout
records remain historical evidence, not relabeled passes. Wider/FPGA/RVH and
whole-SMT qualification remain separate obligations.

### Executable-data cacheability diagnostics (2026-09-16)

`run_checked_work_review.py` with `REVIEW_CACHEABILITY=1` builds an isolated
stream8 pair differing only in the HPDCACHE load adapter's executable-region
uncached exemption. The circular IQ, configuration and private runtime are
matched; production RTL is not changed. `mini_hpd_2jr.S`, its data/pad/fence.i
controls and observer off/on/repeat checks all pass (eighteen run records).
The original witness's second table load is a genuine candidate D-cache hit,
returns the linked table's sign-extended -10 and dispatches to the expected
second target. The baseline serves that read uncached. This is a scoped trace
and functional result, not full RVC/CSR reference-model validation or a speedup.
The short candidate's cold reads and PASS-store boundary are later despite the
warm-hit improvement. `REVIEW_CACHEABILITY_WORK=1` reuses these models for larger controls:
eight repeated run records pass, with matching per-case fingerprints. The
hot-scan reported warm+scan cycles rise 275,593 to 374,177 (+35.77%); L2/L1D
miss events are 4/0 versus 18,788/19,370. Reports exclude initial fill; neither
cookie polling nor event counts imply physical memory timing. This is a measured
regression, not a production-performance promotion. Artifacts:
`review-cacheability-pair-20260916` and `review-cacheability-work-20260916`.
No ISA or production cacheability coverage status is promoted. Broader
store/fence/error/invalidation/atomic and natural-firmware gates remain open.

### Checked locality and instruction-refill investigation (2026-09-16)

`mini_l2_hot_scan.S` has an optional `G6LC_LOCALITY_PROBE` path with power-of-two
`LOCAL_NODES`, a fully checked pointer ring and exactly 8,192 measured loads
following warm-up. The default hot-scan `.text` is byte-identical to HEAD under
the same local compiler/linker. `REVIEW_CACHEABILITY_LOCALITY=1` in
`run_checked_work_review.py` reuses the existing cacheability pair; twelve
positive trials pass across 1/8/64 KiB working sets and both negative controls
produce expected cookie 3. PMU endpoints are captured before report stores;
every positive report has 8,192 loads and zero stores. ROI times match between
policies (213,009 / 213,009 / 213,006 by working set), with roughly one I-cache
miss event per loop. This does not establish a data-cache speedup or a pure
load-latency result: validation arithmetic can hide short data latency.

Artifacts: `review-cache-locality-v2-20260916`; the first run's linker overlap is
retained as a tooling failure. `REVIEW_LOCALITY_ICACHE=1` adds observation-only
I-cache request/tag/refill/kill/install tracing in a copied model to distinguish
real refills from an event/measurement error. Its first control check falsely
failed on list-versus-tuple cookie comparison despite identical cookie and
byte-identical retirement traces; comparison normalization is corrected and
`REVIEW_ICACHE_MODEL` reuses the already-built model rather than rebuilding it.
The normalized observer check passes in `review-locality-icache-trace-v2-20260916`:
real misses target a wrong-path FAIL line that is killed and not installed after
correct not-taken resolution. Production I-cache/data-cache RTL stays unchanged.

`review-predictor-response-pc-20260916` tests ASIC response-aligned BHT/BTB lookup
without changing FPGA phase or storage: execution checks pass, but 213,012 ROI
cycles / 8,195 I-cache events show no steady-state gain. Adding an absolute
interpretation of the absolute-trained statistical-corrector counter in
`review-predictor-absolute-sc-20260916` gives 147,470 cycles / 3 I-cache events
on the same checked ELF, versus 213,009 / 8,195 baseline. The candidate passes
three observer controls, 8,192 checked loads, zero ROI stores and a baseline
instruction-prefix comparison with timestamps excluded. The prefix ends at the
workload exit routine; trailing polling spins are not compared. These are
initial isolated candidate results, not full-ISA or SMT2 release closure.

The maintained independent corrector test is
`verif/tb/core/tb_g6lc_bp_statcor.sv`, run through `REVIEW_PREDICTOR_LEAF=1` in
`verif/regress/remote/run_checked_work_review.py`. The retained-source rerun
`review-statcor-retained-20260916` also passes; the diagnostic runner preserves
its hashed legacy source when current RTL already contains the repair.

The fixes are now retained after `review-statcor-contract-v2-20260916` (original
inversion fails; six candidate geometries pass with negative controls and
learning/alias/reset/flush/concurrent-update coverage),
`review-predictor-pc-proof-20260916` (extracted ASIC/FPGA selector contract and
wrong-PC negative), `review-predictor-smt2-20260916` (13 passing execution records,
independent RVI/mixed-C references and negative checks), and
`review-predictor-work-20260916` (eight positives plus the expected failure).
The SMT2 references check 13,699/14,203 retirements and 25,774 operands each;
one peer-flag value remains unchecked. The broader hot-scan ROI is 262,740 versus
275,593 baseline, with unchanged cache policy; 8/64 KiB locality gives
147,470/147,467 cycles. Corrector leaf synthesis grows 1,261→1,360 generic cells,
with 192 state bits unchanged; full SMT2/stream8 synthesis smoke has zero check
problems. Retained-source identity and minimal/SMT2/stream8 lint/elaboration are
checked. These gates do not qualify mapped timing/power, PH_BHT's separate
registered port, full FPGA behavior, full ISA or natural firmware.

## Independent BIOS software verification

`g6lc_bios` B50–B52 tests are package-local, not ISA compliance suites:
`python tools/g6b.py check` runs independence, Bun UI tests/build, Rust fmt,
Clippy and workspace tests; `python tools/g6b.py regress` runs the separate
BIOS transport/boot regression. Coverage includes the Goja-shaped AOT subset,
lirx-style local DOM mutations, shared HolyC/browser menu rows and feature
gates, native browser WASM imports, malformed WASM rejection and differential
RV32/RV64 numeric JIT machine-word execution. Sources:
`g6lc_bios/crates/g6b-{js,dom,html,kernel,spec,wasm}/src`,
`g6lc_bios/browser-ui/compiler/compile.test.ts`.
These are host-model checks, not Variane, silicon timing or RISC-V architectural
conformance evidence; no ISA coverage status is changed in the derived map.

APU P0 adds seventeen `g6b-asm` `p0_` wire/model tests in
`g6lc_bios/crates/g6b-asm/src/{virgl,exec}.rs`: virtio feature bits, virgl bind
masks/color clear, TGSI-text termination/stage binding, state-object ordering,
capset-v1 layout/response capacity and ID/version rejection, 64-bit fence handling,
response bounds/cyclic descriptors, fragmented/truncated submissions, first-error
termination, RV32/RV64 u16 queue wrap and Y_0_TOP orientation. A separate
`cli.rs::picker_is_armed_only_after_initial_draw` test protects publication order. Run
`cargo test -p g6b-asm p0_` from `g6lc_bios`. References are pinned in its
`pins.toml [graphics_wire]`. External virglrenderer execution is a separate
reference diagnostic; none of these tests proves APU RTL or adds ISA coverage.

## Standalone APU transport verification (non-ISA)

`run-apu-vgctl.sh` (default and `VGCTL_SCANOUTS=1`) exercises
GET_DISPLAY_INFO after a capset reply, including the 63/64 word boundary,
all 16 mode slots, used length and the untouched following word.
`run-apu-vgsys.sh` covers `ue_gpos_{gpushbloffpc2,drawindxib2,triwithcnt,trivb2}_1`
against independently generated pixels. `neg_reset` with the observer
checks a restarted cold directory clear. Directed `neg_*` queue faults may
have zero tape cases, never zero checks or cycles.
`test_g6lc_epoch.py` checks straight-line barriers, feedback, conditional
exclusion, line attribution and, with a compiler argument, matched edges,
an invalidation mutant and a valid empty candidate report.
It also rejects overlapping packed drivers and shared or truncated
intermediate sums. `test_g6lc_hyp8_tuning.py` checks mask-bank ordering,
sharing and the opt-in base-two helper against the replay runtime with
UBSan. These are simulator checks only; no new subsystem coverage.
`test_g6lc_carry.py` checks modular operand dependencies, range routing,
fan-out, storage barriers and direct versus neighboring sample attribution.
It also checks dynamic shifts, sign fill, boundary selects and huge counts.
`test_g6lc_epoch.py` distinguishes inherited routes, overlapping markers
and dynamic windows; `test_g6lc_sentinel_compiler.py` checks level-2
generated-source neutrality at one and two threads.
`test_g6lc_align_payload.py` compares both compiler modes to an independent
bit oracle over five payload shapes and sticky reductions, detects a
one-bit displacement mutant and rejects unsupported input shapes.
`test_g6lc_priority_scan.py` checks linear and balanced priorities,
simultaneous requests, nonzero fallback, 64-bit scan boundaries and
clocked consumption; malformed guards and result codes must not fold.
`test_g6lc_jit_lzc.py` checks a pinned single-thread model against a
runtime-compiled LZC kernel, forces a stale-key failure, and compares
six replay arms with byte-identical stdout. No ISA coverage change.
Its FMA modes compare original and LLVM outputs per invocation. The
arithmetic session must reject a stale key; constant-output graphics
lanes are an idle control. `test_g6lc_jit_fma.py` compares 19 destination
words/fields after clobbers, tests projected control equivalence, and
detects omission of the partial-write carry input. Simulator-only checks.
`test_g6lc_jit_resident.py` checks producer and consumer destinations
after randomized transfers, holds, reset, owner changes and cold writes
in native and ORC variants. Removing cold invalidation must fail.
This verifies simulator execution, not additional RISC-V ISA coverage.
`test_g6lc_owners.py` checks single-receiver joins, shared/ambiguous
writers, FMA dependency mutations, unchanged generated code and
multitask exclusion. Reassessment leaves ISA coverage statuses unchanged.
`test_g6lc_fp_regions.py` compares generated cast and noncomp stages
under changing operands, resets and holds, including transfer and cold
writer mutants. The combined replay adds comparison and GLSL math
sessions; these simulator checks do not change RISC-V chapter coverage.
`test_g6lc_scheduled_groups.py` compares the grouped FP and optional
divider combinational paths against original archive calls under mixed
lane masks, resets, receiver changes and output interference. Negative
controls cover split schedules, dropped lanes, lost cold invalidation
and missing divider state comparisons. Simulator-only; no ISA status delta.
`test_g6lc_jit_expr.py` compares read-only root expression ORC results
against the original RHS before each scheduled store. The vector-trained
fixture exercises both 16-bit input domains and randomized dynamic word
selection with tag and guard mutations. No RISC-V coverage status change.
`test_g6lc_islands.py` checks scalar read-before-write versioning, split
sequences, omitted inputs and output restoration, plus an independent
17x16 shift/add oracle against the trained ORC kernel. The expression
runner also compares grouped control, ORC and AOT island replays.
Simulator-only; derived chapter coverage unchanged.
`test_apu_dev.py`, `test_apu_sim_pgo.py` and `test_g6lc_hyp8_tuning.py`
cover the development companion Lua default, override, cache identity and
ABI gating. `test_g6lc_islands.py` also checks local-output projection,
including references before and after a region. No ISA coverage change.
`test_g6lc_max_groups.py` and `g6lc_pgo_max.py` verify producer-epoch
divider settling, two-step post-write SRAM read-hold synchronization,
raster FMA reuse, four invalidation/sync mutations, split-schedule
rejection, and matched PGO+LTO holdout equivalence (including sustained
transfer `ue_cpos_xfer_big_1`). Simulator-only; no ISA coverage delta.

VGSYS fixture separation: `verif/tb/apu/run-apu-vgsys.sh` retains dual
elaboration by default; `VGSYS_SPLIT=1` isolates the WorkSink refusal arm.
`apu_replay_pair.py` checks balanced runs, tape identity, simulated cycles,
and observed event ordering. `run-apu-priority.sh` is a simulation-only
incremental-mask oracle with a missed-invalidation mutation. Remote Sentinel
and short-shift tests check host scheduling and code generation, not ISA
coverage. Cold runs remain mandatory; warm initialization is diagnostic.
`verif/regress/remote/test_g6lc_family_plan.py` checks holdout isolation,
single charging of repeated call sites and mixed overlays, stale receipts,
and independent DFG phase counts. `test_apu_replay_pair.py` checks both
ABBA and BAAB without exchanging baseline/candidate identities.
`apu_replay_transfer.py` rechecks retained pairs; `test_apu_replay_pair.py`
covers cross-order work/input drift and a counter reversal masked by an average.
`test_g6lc_sentinel_compiler.py` checks serial observer neutrality at one
and two threads; `test_g6lc_sentinel_index.py` rejects broken move orders.
`test_g6lc_sentinel_execution.py` and `test_g6lc_family_plan.py` cover
shared ELF entries and ambiguous object ownership. `test_apu_sim_pgo.py`
rejects stale overlay rules and checks fallback reporting.
`test_g6lc_repeat_probe.py` checks observation omissions, early returns,
folded entry accounting and separate instruction/cycle target denominators.
This diagnostic never changes the execution decision.

**2026-10-10 harness/profile continuation (no ISA promotion):**
`verif/regress/remote/test_testharness_proxy.py::{ApuRegressionGateTests,ApuProfileAuditTests}`
adds 22 host-only tests using temporary shell fixtures and independent profile rules.
They reproduce then reject invalid/empty stages, overwritten output, zero checked work,
failure/skip/timeout false greens, source drift, missing synthesis geometries and failed
bridge dependencies. No Verilator is run by these tests. Run under WSL on Windows:
`python3 -B -m unittest test_testharness_proxy.ApuRegressionGateTests test_testharness_proxy.ApuProfileAuditTests`
from `verif/regress/remote`.

`gen_vn_tables.py --audit-profile` is read-only and returns nonzero on the checked
normative minimum/format/timestamp gaps; the current profile has 19 findings/29 rules.
The optional build-platform `apu-profile-audit` suite invokes the same audit through
`run-apu-regress.sh --stages profile`, not through a hardware qualification profile.
`build-platform/test/qualification.test.ts` checks suite registration and typed argv.
Aggregate source inventories/log hashes and selected-stage PASS records do not replace
an elaborated build manifest, complete Vulkan CTS, full-SoC coherence or physical evidence.

2026-10-11: the whole launcher runs remotely through `testharness_proxy.py apu-leaf <repo>
--stages …` / `apu-leaf-collect <tag>`. The git-visible closure of the APU surfaces plus the
generated oracle inputs under `verif/tb/apu/{sh_vectors,vn_vectors}` is pushed to an isolated
`/opt/testharness/runs/apu-leaf-<tag>/source`, sha256-checked on arrival, run detached with
the pinned Verilator 5.008 / Yosys 0.68 / xpack gcc 14.2.0, and pulled as hashed evidence
(`remote-runs/<tag>/leaf-result.json`, `output/summary.json`). `verif/tb/apu/apu_source_manifest.py`
(`APU_SOURCE_FILES`) makes the local and remote identities comparable; the verdict is
`incomplete` whenever they differ, before any pass/fail is read. `ApuSourceManifestTests`
and `ApuLeafTests` (9 host tests) cover list/walk inventories, drift, stage validation, the
git-visible source set and verdict precedence; `build-platform/test/config.test.ts` checks the
optional `apu-remote-leaf` suite (`execution: remote-proxy`, outside `defaultSuites`). The
run `apu-leaf-20261011T035154-cac68fd2335a` (identity `3cecae55…` equal locally, before and
after) passed all 25 suites of `unit,top,soc,bridge,synth` on the pinned toolchain. Its
predecessor `…T010751…` failed `tb_g6lc_apu_vgpages` case 8 and `bridge_selftest`; both were
test-side: Verilator 5.008 mis-reads a `ref` unpacked-array argument in the vgpages TB model
(hoisted to module scope; DUT identical on both versions), and the bridge self-test now
replays the two-session `ue_probe_bufcopy_1` oracle instead of the fresh-device
`ue_cpos_bufcopy_1` one. Three further TB/script surfaces were made 5.008-clean without RTL
change. Oracle freshness versus `shader_vectors.py`/`vn_golden.py` is not checked by the leaf,
and the guest stage requires a remote QEMU carrying the `g6lc-g6lc64_stream8` machine.

2026-10-14: the **Khronos Vulkan CTS is the test source of record for the APU's Vulkan
behaviour** from here on — `specs/VK-GL-CTS` (lazy, shallow, `update = none`) pinned to
`vulkan-cts-1.4.6.2` = `f6a29701220f34dd1407513bfe80d74ca7b392ce`. Spec-to-test mapping
for the device therefore reads: Vulkan 1.4 spec clause → must-pass group
`external/vulkancts/mustpass/main/vk-default/<group>.txt` → test module
`external/vulkancts/modules/vulkan/<module>/` → engine (`architecture/uncore/apu-vulkan-engine.md`
§13.2). Runs use the README's mandatory flags (`--deqp-caselist-file`, `--deqp-log-images=disable`,
`--deqp-log-shader-sources=disable`, `--deqp-vk-device-id`, optional `--deqp-fraction=I,N` with
the mandatory per-fraction list) and retain `TestResults.qpa`; results are rendered into the
generated `architecture/uncore/apu-cts-ledger.md` by `corev_apu/apu/tools/cts_ledger.py`.
`Pass`/`NotSupported` (truthfully unadvertised) are acceptable, `QualityWarning` is tracked,
anything else is a classified defect. The self-authored `vktri.c`/`vkcmp.c` llvmpipe oracles
remain forensics, and the generated vector suites remain the engine-level gates for fault
paths, device limits and transport that the CTS cannot reach. No CTS result exists yet for
this device (gate CTS-0 open).

`verif/tb/apu/run-virtio-mmio.sh` consumes `corev_apu/apu/Flist.apu` and runs
`tb_g6lc_apu_virtio_mmio.sv` through the remote testharness proxy. Virtio 1.3 CSD01
sections 2.1/2.6/4.2.2 are the register/status/split-queue references. The test first
reproduced 25 failing checks, then passed **4,240 checks / 636 clock cycles**, rc 0,
on remote Verilator 5.008 with assertions enabled. Coverage: discovery, unsupported
feature rejection, status-bit retention, queue stop/reset/re-enable, delayed backend
reset/stop acknowledgements, synchronized QueueReady reads, inactive/failed queue
completion refusal, notification/IRQ set-over-clear, 64-bit ring/fence and 32-bit
context retention, malformed MMIO accesses, 2,048 queue-size helper cases, 2,049
configured-depth cases and continuous ApuOff output checks. Configuration-helper
AI/issue-width independence is not a full SoC or real-DMA configuration matrix.

Strict RTL lint covers enabled AddrWidth=12/16/64 and disabled top. `APU_SYNTH=1`
adds remote Yosys/slang generic synthesis, structural checks, no-latch assertions
and a zero-cell assertion for the disabled top; enabled transport is 13,964 generic
cells / 819 sequential bits. No STA, formal proof, DMA, renderer or unchanged-driver
RTL evidence follows. This is a standalone runner, not yet a registered default
build-platform suite; the full SoC/formal gate remains open. Runtime sideband and
verification commands are recorded in `AGENTS-todo.md` under P1 transport review.

`APU_AXI=1` adds `Flist.apu_axi` and `tb_g6lc_apu_axi_lite.sv`: **318 checks /
1,601 clocks**, remote rc 0. Both real PULP AXI-Lite/register bridges are exercised:
private/public aperture separation, accepted-request authorization retention, stale
control epochs, snapshot consistency, 64 authorization/strobe/AW-W-skew cases,
R/B stability under stalls, hardware reset with pending responses, and control
progress while guest QueueReady reads wait for backend drain. Firmware ACK alone
cannot finish reset. Packed BFM bus arrays resolve the observed coroutine request
propagation skew; the stability assertions remain enabled. The fixture describes
only core geometry for admission checks, not an instantiated CPU/domain system.

With `APU_SYNTH=1`, enabled/disabled wrapper lint and flattened generic synthesis
pass: **19,944 cells / 2,287 sequential bits enabled; 522 / 162 disabled**, no
latches or structural errors. Disabled AXI retains response bookkeeping, not APU
state. File/rule-specific warnings in unchanged upstream dependencies are scoped
by `apu_axi.vlt`; first-party RTL width warnings are not waived. No actual DMA,
firmware-domain routing, epoch-exhaustion proof or renderer is covered.

`APU_DMA=1` adds `tb_g6lc_apu_dma_read.sv` and the actual standalone read master
against a backpressured AXI memory responder. Three remote profiles pass:

| Window base / burst cap | Cases | Checks | Clocks | Generic synthesis cells |
|---|---:|---:|---:|---:|
| 0x80000000 / 16 | 295 | 159,208 | 33,000 | 5,698 |
| 0x280000000 / 1 | 293 | 227,649 | 47,460 | 5,678 |
| 0x280000000 / 256 | 295 | 156,424 | 33,576 | 5,687 |

All report zero errors and exit 0. Checks include per-cycle invariants, byte-exact
stream comparisons, one outstanding burst, no AR extent outside the request,
4 KiB boundaries, every alignment with lengths 1..33, 64 KiB transfers, invalid
resource/context/permission/epoch/offset/length/mapping/root configurations,
request snapshots, cancellation under AR/R/data/completion stalls, SLVERR/DECERR
including an exact delivered prefix, runtime disable, and wrong-ID/early-or-missing
RLAST/unsolicited-response quarantine. The one-beat profile omits inapplicable
early-last and mid-burst-pause cases. SVA checks AR/data/completion stability and
successful completion counts. There is no time-out-to-success behavior.

`APU_SYNTH=1` adds strict first-party width lint plus flattened synthesis for all
three enabled profiles and the disabled leaf: 751 sequential bits enabled; zero
cells disabled (asserted); no latches or structural errors. Prior transport and
AXI suites still pass in the same invocation. These are AXI memory-model tests,
not protected-table lifecycle, SG/write DMA, cache coherence, SoC integration,
formal proof or graphics execution evidence. Handoff/cancellation obligations
are recorded in `AGENTS-todo.md` under P1 resource-checked DMA read leaf.

`APU_DMA_WRITE=1` adds `tb_g6lc_apu_dma_write.sv` and the actual standalone
writer against an independently backpressured AW/W/B memory model. Both profiles
pass 298 cases: window 0x80000000 with 8-byte input chunks (456,689 checks / 80,169
clocks) and 0x280000000 with 3-byte chunks (1,246,216 / 283,317). Checks include
per-cycle invariants, byte-exact memory/guard comparisons and every AW extent/WSTRB,
all alignments with lengths 1..33, 64 KiB, invalid mappings/permissions/epochs and
stream keep/offset/last, source starvation, independent AW-first/W-first progress,
WVALID-dependent AWREADY, cancellation and runtime disable under stalls, delayed B,
partial-error writes, and early/wrong-ID/unsolicited B quarantine. AW/W/completion
stability and success-byte accounting assertions remain active. No timeout implies
successful retirement, and errors do not imply rollback of written bytes.

Strict first-party width lint and flattened synthesis pass: enabled low/high
profiles 5,712/5,708 generic cells, 766 sequential bits; disabled zero cells asserted,
no latches/structural errors. The shared read/write admission checker is also
rechecked by the prior three read profiles and transport/control suites, unchanged.
These are standalone leaf tests, not SG, protected-table lifecycle, combined-copy,
coherence, rendered output or strict core qualification. The write completion/lifetime
contract and exact runner flags are in `AGENTS-todo.md` under P1 DMA write leaf.

`APU_SG=1` adds `tb_g6lc_apu_sg.sv` (Entries=64 and 128) against the list-walker
plus child read/write DMA. `APU_MEM=1` adds `tb_g6lc_apu_storage.sv` (mapping
table, immutable command snapshot, `apu_xfer_check`), `tb_g6lc_apu_queue.sv`
(used-ring elem-then-idx publication, idx wrap, cancelled idx not published)
and `tb_g6lc_apu_mem.sv` (firmware backend: map insert/lookup, used-ring,
command-DMA fill/release, SG list load and SG read transfer through one AXI
master). `APU_SOC=1` adds grant/soc/attach/th/xbar/th_load/fwram/domain.
`tb_g6lc_apu_fwram.sv` covers idx 12, hex load, cookie, size-3, a CVA6 I$
2-beat INCR fill of crt0 `auipc`/`spin`, and WRAP/oversize/window-cross
SLVERR. `tb_g6lc_apu_th_load.sv` AXI-reads the preloaded reset vector
through the compositor. `run-cva6-fetch.sh` adds `tb_g6lc_apu_cva6_fetch.sv`
(one CVA6 `hart_id=1` I$ fill + commit at `0x90000000`).
`run-cva6-dual-fetch.sh` adds `tb_g6lc_apu_cva6_dual_fetch.sv` (core 0 ROM
`0x10000`, core 1 firmware RAM). `run-cva6-cluster-fetch.sh` adds
`tb_g6lc_apu_cluster_fetch.sv` (`g6lc_cluster` PerCoreBoot, shared mem).
`run-cva6-th-fetch.sh` adds `tb_g6lc_apu_th_fetch.sv` (compositor last-match-wins
DRAM hole + RAM-port I$ fill). `run-dma-init.sh` adds `tb_g6lc_apu_dma_init.sv`
(DMA read through DRAM lo; firmware RAM is not DMA backing). `run-th-osbi.sh`
adds `tb_g6lc_apu_th_osbi.sv` (testharness 14-rule OpenSBI-visible last-match
+ host `osbi_check` for opt-in `ariane-g6lc-apu.dts`). `run-cva6-cookie.sh`
adds `tb_g6lc_apu_cva6_cookie.sv` (CVA6 hart 1 mailbox run to cookie
`0x600D000A`). `run-cva6-th-cookie.sh` adds `tb_g6lc_apu_cva6_th_cookie.sv`
(same cookie through compositor `th_load` `gen_exec`). `run-cva6-tgsi.sh`
adds `tb_g6lc_apu_cva6_tgsi.sv` (pre-encoded MOV job cookie `0x600D000B`).
`run-cva6-tgsi-cc.sh` reuses that TB with `apu_tgsi_cc.hex` (compiler +
job linked on CVA6; TEX fail then MOV; cookie `0x600D000B`). Directed
`tb_g6lc_apu_fwram.sv` case 6 covers size-0/1. Sign-extended and bit-32 aliases are SLVERR (49/5710/5389, 2026-09-22), not accepted as the window.
`run-cva6-osbi-boot.sh` adds `tb_g6lc_apu_cva6_osbi_boot.sv` (hart 0
fetches DRAM lo `0x80000000`; hart 1 firmware RAM; not a real OpenSBI ELF).
`run-cva6-osbi-uart.sh` adds `tb_g6lc_apu_cva6_osbi_uart.sv` (DRAM-lo
payload stores `0x41` to UART `0x10000000` through compositor stub).
`run-cva6-osbi-clint.sh` adds `tb_g6lc_apu_cva6_osbi_clint.sv` (DRAM-lo
payload stores MSIP=1 to CLINT `0x02000000` through compositor stub).
`run-cva6-osbi-plic.sh` adds `tb_g6lc_apu_cva6_osbi_plic.sv` (DRAM-lo
payload stores priority=1 to PLIC `0x0C000004` through compositor stub).
`run-th-exec.sh` adds `tb_g6lc_apu_th_exec.sv` (compositor
AXI4 `ExecEn` bind, TID+IADD peek 10/11, shader MOV, shader `ST`+`DPEEK`
`1.0f`, scanline-fill DMEM[0..3], packed `size=3`). `APU_EXEC=1`
(`run-exec.sh`) adds native exec `LDC` plus host `tgsi_check` for `IMM[n]`/
`{0,0.5,1,2}`; TEX still fail-closed.
None of these tests is a full testharness OpenSBI firmware boot or a
stock-driver GLES2 proof.
Remote results are recorded in `AGENTS-todo.md` under P1 SG walker / storage /
used-ring and P2 testharness firmware RAM I$ fills. None of these tests is a stock-driver GLES2 or renderer proof.

2026-10-05: the live Venus hardware backend is covered by `verif/tb/apu/run-apu-vgsys.sh`
(32 sessions + 12 negative arms through real split virtqueues and a window-asserting
AXI4 slave) and `verif/tb/apu/run-apu-sys-venus.sh` (11 sessions + 5 arms through the
SoC seam, driver-model virtio_mmio/virtio_gpu register-for-register probe under
`ApuVenus`). Evidence: `architecture/uncore/apu-vulkan-engine.md` §11 rows 3c-i/3c-ii.

### APU completion review regression (2026-09-15)

Against `d74010111`, added tests first reproduce twelve source-tag failures,
26 native decode failures and six firmware-RAM read failures. After corrections:

| Test | Cases | Checks | Clocks | New contract evidence |
|---|---:|---:|---:|---|
| `tb_g6lc_apu_th` | 12 | 60 | 221 | AW/AR acceptance source retained across live tag changes; delayed W; denied writes have no effect |
| `tb_g6lc_apu_exec` | 29 | 61 | 2,646 | BR/NOP/HALT shader privilege; undefined opcode and high-register-index rejection; RF preserved; next valid job works |
| `tb_g6lc_apu_fwram` | 49 | 5,699 | 5,372 | Read-drain/alignment plus AWLEN+1 rejected-write drain on/off, AW metadata retention, B stalls, lane strobes/guard bytes, WLAST quarantine and fabric-reset recovery |

Write follow-through initially reproduced 170 failed checks; the expanded RAM
suite above passes via `run-fwram-only.sh`. Enabled/disabled 4-KiB leaf lint and
generic synthesis pass, with exactly one pre-map `$mem_v2` enabled and zero
disabled. Missing W cannot complete; malformed WLAST blocks all channels until
coordinated fabric reset. No full-PA/source/atomic or control-bridge fix is implied.
The same focused run revalidated `run-cva6-cookie.sh`: 14 checks / 1,835 clocks,
`0x600D000A`, retaining the five known core SELRANGE warnings. Remote shell
`cf49f2` exited 0. Local log: `%LOCALAPPDATA%/Temp/devin.exe-overflows/`
`shell-cf49f2-9d95ba4a2eb780c4/content.txt`; RAM synthesis logs on the builder:
`/tmp/g6lc-apu-virtio-mmio/fwram/write-synth-{0,1}.log`. Tested RAM/TB Git blob
IDs: `5335eff6f97185ae20cb3667efff534a0eff4dd7` /
`bffa420cd3b7951d69513a6bb7b3e2305671e09c` (not a commit or full-source manifest).

The earlier review ran all directed suites in `APU_EXEC=1 APU_SOC=1 APU_AXI=1 APU_DMA=1
APU_DMA_WRITE=1 APU_SG=1 APU_MEM=1 APU_SYNTH=1 bash
verif/tb/apu/run-virtio-mmio.sh` through the remote testharness proxy, passing
before this write follow-through. The focused rerun is not a fresh full-suite pass.
The initial combined run stopped in SoC lint on upstream FPnew width warnings.
File/rule-scoped `fpnew_pkg.sv` exceptions cover LITENDIAN/WIDTHEXPAND;
no new first-party width exception is added. Remote rerun `5a1d1f` exited 0:
compositor 64 cases / 513 checks / 3,071 clocks and CVA6 cookie 14 checks /
1,835 clocks pass. Native/compositor lint and generic synthesis screens
completed; exact counts and log location are in `AGENTS-todo.md`. Existing
runner waivers remain. Five CVA6 SELRANGE warnings and upstream unreset-SRAM
read-data warnings remain visible; this is not warning-free full-core lint.
Firmware cross-compile is skipped without RISC-V gcc; the checked-in images are
bring-up inputs, not fresh compiler-parity or reproducible-image evidence.

Review narrows prior claims: the target TGSI cookie uses an opcode stub and
frozen MOV output, not host-equivalent compilation. Direct CVA6 reset does not
establish S-mode isolation. Exec local arrays are not SRAM macro proof; MemEn
and ExecEn are not combined; table simulation initialization does not prove
reset validity. Remaining source/RAM protection, full-PA/write-drain, epoch/
lease/cancel, actual OpenSBI/Linux, noncoherent DMA, formal and graphics gates
are enumerated in the APU architecture notes. No Linux/Mesa, BIOS boot-health,
rendering or physical qualification is promoted by these unit tests.

Build-platform `verify --lint --formal --sim --synth --target g6lc64_stream8
--dry-run` executes no verification; its success exit is not gate evidence.
It currently chooses local tools/core suites rather than the required APU
remote path. No BIOS source, Linux helper or journal-format changes were made.

## HDMI scanout leaf (non-ISA, 2026-09-22)

`verif/tb/hdmi/run-hdmi-scanout.sh` runs `simplefb_model.py`, builds the
scanout, line-buffer, TMDS, and shift testbenches, then lints and
generic-synths each module at `HdmiEn=0` and `HdmiEn=1`. Remote rc=0.
Scanout: 8 checks / 307200 pixels. Line buffer: 4 checks / 307200 pixels,
one INCR burst of length 159, and the disabled block issues no AR. TMDS:
6 checks / 307200 pixels. Shift: 4 checks / 307200 pixels / 384044 words,
bit 0 first, and the disabled shifter stays at zero. `HdmiEn=0` is ports
only. `HdmiEn=1` scanout is 328 cells / 42 flip-flops; the line buffer is
67133 cells / 32846 flip-flops; TMDS is 1597 cells / 324 flip-flops; the
shifter is 60 cells / 30 flip-flops. No latches.
`simplefb_model.py` checks `g6lc-simplefb.dtsi`: 16 checks / 307200
pixels, and no board DTS includes the node. This is not a booted
simpledrm, a differential PHY, or a 3D surface. Counts are in
`architecture/uncore/hdmi-display.md`.

## Running the suites (single orchestrator)

```sh
cd build-platform
bun run src/cli/index.ts test --list            # every suite + group + runnable status
bun run src/cli/index.ts test <id>              # one suite (e.g. riscv-arch-test)
bun run src/cli/index.ts test --group arch      # a whole family
bun run src/cli/index.ts test --open-source     # everything runnable on the OSS toolchain
```

Suites whose tools / submodule (`riscv-dv`) / UVM simulator are missing are **skipped, not failed**.
Groups: `smoke`, `arch`, `directed`, `benchmark`, `uvm`, `generated`, `pk`, `linux`.

---

## Suite → spec area (forward map)

| Suite id | Group | Backing test list(s) | Spec area exercised |
|---|---|---|---|
| Trace DB (standalone) | host | `verif/regress/remote/hyp8/tracedb/test_ingest.py` | Non-ISA: MC8 core/hart attribution, RVFI boundaries and clock calibration, gap evidence, peer versus ELF verdicts and sampled counter intervals |
| `smoke-cv64a6` | smoke | compliance/tests/arch subset (`-cv64a6_imafdc_sv39`) | Part I base + M/A/F/D/C sanity on rv64 |
| `smoke-cv32a6` | smoke | subset (`-cv32a6_imac_sv32`) | Part I base + M/A/C sanity on rv32 |
| `smoke-cv32a65x` | smoke | hello-world | bring-up sanity (embedded target) |
| `riscv-tests` | arch | `testlist_riscv-tests-<target>-{p,v}.yaml` | Part I base RV32I/RV64I + M/A/F/D/C unit tests; `-v` = Sv paging (Part II 4.x) |
| `riscv-arch-test` | arch | `testlist_riscv-arch-test-<target>.yaml` | Part I architectural conformance (base + enabled extensions) |
| `riscv-compliance` | arch | `testlist_riscv-compliance-<target>.yaml` | Legacy ISA compliance (base + extensions) |
| `csr-access` | arch | `testlist_riscv-csr-access-test-<target>.yaml` | Zicsr + Part II ch2 CSR access/permissions |
| `mmu-sv32` | arch | `testlist_riscv-mmu-sv32-arch-test-cv32a6_imac_sv32.yaml` | Part II 4.3 Sv32 paging; PMA regions (3.6) |
| `iss-tests` | directed | ISS directed programs | Part I base semantics vs. Spike reference |
| `issue-tests` | directed | `testlist_issues.yaml` | regression for previously-filed ISA/pipeline bugs |
| `cv32a6-tests` / `cv64a6-tests` | directed | `cv32a6_tests.sh` / `cv64a6_imafdc_tests.sh` | per-target directed base/ext regressions |
| `ooo-l3-tests` | directed (optional/lengthy) | `testlist_ooo_l3.yaml` + `ooo-l3-tests.sh` | U5 4-issue OoO ILP/memdep + L2/L3 (`cv64a6_ooo_server`) |
| `mc-stream-tests` | directed (optional) | `testlist_mc_stream.yaml` + `mc-stream-tests.{sh,ps1}` | U6/p6 stream plane × multicore + Zacas/spo: multi-stream PF, thrash, inclusive L3→L2/L1, AMOCAS.W/D, store-fwd, fence drain, CAS lock handoff, CF×stream (`cv64a6_ooo_server` / `server_math`) |
| L2 RR-off equivalence | formal-equivalence diagnostic (small mapped fixtures + larger bbox) | `verif/tb/l2/run-l2-tb.sh` with `L2TB_MODE=equiv`; `L2TB_EQ_MEM=map\|collect\|bbox`; proxy `l2-equiv` | Pinned pre-RR Git blob plus only the bypass fix versus current RR-off. Mapped: 256 B/two-way 9,151; 512 B/four-way 11,675; 0 unproven. `bbox` keep-hierarchy blackboxes tag/data/mshr: 4 KiB 2054/0 (`run-ChPtb8Vc`); 16 KiB PASS; 256 KiB/8-way 2057/0 (`run-zisQrCl4`). Hit inversion leaves `hit_o` unproven. Mapped flop-tag: 1 KiB 16670/0, 2 KiB 26625/0, 4 KiB 46468/0 (300 s), 8 KiB 86023/0 (490 s). Collect 4 KiB 13828/0 (275 s). 1 KiB mapped hit-inversion leaves exactly `hit_o` unproven. Isolated proxy must point `YOSYS` at testharness formal/bin. Controller/port bbox is not a 256 KiB mapped tag-array netlist or ISA claim. |
| L2 replacement and bypass-R leaf diagnostic | directed (copied local/remote snapshots; not strict core qualification) | `verif/tb/l2/tb_g6lc_l2.sv`, `run-l2-tb.sh`; sim/config/synth modes; proxy `l2-leaf` | 17 phases + 3 synthetic ATOP schedules: independent data/traffic/completion and tag/next-victim model checks, including invalid-hole refill and every install/victim address. Four-way remote RR off/on check 1,484 lookups each with victim masks 1/f; eight-way stalled RR mask ff. Corrupted victim oracle fails. Earlier 16-phase records also cover held single/burst/error/exclusive R, ATOP R before/with/after B and short-last fill guard, invalid-first/reset/hits/WT masks/invalidation and opposing hot/scan traces. Baseline bypass R-hold fails; narrow handshake repair passes on four-way RR off/on locally and remote Verilator 5.008 (`l2-leaf-20260914T234313-4bd9099b1be4`, `...T234448-fec52bccce2d`), plus eight-way/stalled local fixture. Generic synth: 2/3 pre-map memories, no latches; correction adds 2 generic cells per policy. `+amo-arith` now computes ADD/SWAP/CAS.W and LR/SC reservation in the leaf memory model and checks WT self-inval readback; synthetic ATOP R/B forwarding remains. Cluster/SMT controls stay `qual-stream8-minis` and `qual-soft-ladder-osbi`. Isolated overlay + `mini_checked_work.S` are experimental N=1/N=2 envelopes, not Linux SKUs. Isolated RR-on candidate `iso-stream8-rr1` (exe `ec650f20…`) ran the same N=2 ELF to kernel `tohost=1` in 154,170 cycles — identical to the RR-off control, not a speedup. Cluster AMOCAS.W/D/Q + 512 B stream_plane also match RR-off cycle-for-cycle (550/704/998/2138). SMT2 I=2: uncompressed tohost RR-off PASS 129,455 cy; isolated `iso-smt2-rr1` RR-on livelocks in verify at 2M cy (fetch dual-issues the two loop addis, never the `bnez`) — not a pass. No RVWMO/CBO or physical qualification claimed. |
| L2 MSHR/bank-conflict units leaf | directed (copied remote snapshot; not core/SMT qualification) | `verif/tb/l2/tb_g6lc_l2_units.sv`; `L2TB_MODE=units`; proxy `l2-leaf --mode units` | Direct `g6lc_l2_mshr` (DEPTH=4, MAX_WAITERS=2) + `g6lc_l2_data` (2 banks). Remote Verilator 5.008 PASS `l2-leaf-20260915T020340-df5db8e21fd8`: merge, merge_full, MSHR full, waiter pop+complete, same-bank conflict and different-bank no-conflict. Serialized-top zero counts are still not passes. Top `merge_full_o` remains unconnected. |
| `l2-pf-leaf` | directed (local leaf; copied remote snapshot) | `verif/tb/l2/tb_g6lc_l2_pf.sv` via `run-l2-tb.sh` `L2TB_MODE=pf` | Real `g6lc_l2_top`+`g6lc_l2_pf` fixture: demand-miss training, next-line/stride issue, 4 KiB page boundary, `L2PfMshrReserve` reserve, drop-on-resident, drop-on-tracked-write, PF fill killed by a same-line write; `+oracle_negative` fails; `L2TB_PF_MUT=noreserve` mutation detected (`L2PF_RESERVE`/`L2PF_NO_FILL_AR`). T10b/N3 adds confidence>=2 (`earlyarm` mut → `L2PF_EARLY_CAND`), `L2PfQuiet` (`noquiet` → `L2PF_QUIET_BREAK`), `L2PfMaxOutstanding` (`maxcap` → `L2PF_EXTRA_CAND`) coverage. HUM pf-on adds scenarios 62-64 (useful-after-stream, kill-by-write, R1) — `ooocoh-m5-hum-pf1-wu1-ts1-r4` 114/114 matched; pf-off identity `ooocoh-m5-hum-p0-wu1-ts0-r2` 110/110 (sc30 excluded under PF: demand-only AR count). Fixture SCC 0 at PF0/PF1. System: directed kernels + strict boots on `g6lc64_ooo_int2_l3` overlays (plan T9h) — prefetcher ships default-off |
| in-order non-inclusive L3 packages (M6) | directed + gates | `g6lc64_stream8_l3` / `g6lc64_server_math_l3` via `qualify-stream8-minis.sh`; remote lint/synth `check -assert`; composed hub+L2+L3 bench; credits@4 | Remote lint 9w/0e + synth 46w/0e both targets. Composed stack-target bench all matched incl. HPDCACHE attribute-stream scenario 7 (`l2_wupd=3`, L3 stacked); credits at 4 matched. Directed lanes on both models (`ooocoh-m6-*-r2`, s8l3 `8a3a6abf4e3d`, sml3 `a09ea3fceee8`): `mini_amocas` W 543 / D 702 / Q 978 cy, `mini_stream_plane` 2026 cy, `mc_cbo_ewt` pos pass + neg arm detected — 10/10 lanes passed. First in-order two-core strict OpenSBI boots PASS on both: `ooocoh-m6-osbi-s8l3-r1` 11,691,278 cy, `ooocoh-m6-osbi-sml3-r1` 11,691,235 cy (`strictDualPassed`, profiles built from the `smt2_l3` mechanism, `rv64imafdc_zicsr_zifencei`, pinned OpenSBI `455de672`) |
| `mc-spo-soak` | directed (optional) | `mc-spo-soak.{sh,ps1}` + `testlist_mc_stream` artifacts | Assemble smoke + dual-target lint for stream×spo/CF/CAS narrow list (no full sim required) |
| `mc-spo-spike` | directed (optional) | `mc-spo-spike.sh` + `testlist_mc_stream` | Spike ISS soak of multicore spo/CF/Zacas narrow tests (`cv64a6_server_math`); **Spike has no zacas** — CAS paths may soft-skip; not a hard CAS golden |
| `mc-mini-veri` | directed (optional) | `mc-mini-veri.sh` + `verif/tests/custom/multicore/mini_*.S` | **Hard** Verilator bare-metal CAS golden: `mini_tohost` / `mini_jumps` / `mini_amocas_{w,d}` (+ Q via `zacas-policy`) on Variane (`cv64a6_imafdc_sv39`, `RVZacas`); no CRT |
| `zacas-policy` | directed (optional) | `verif/regress/zacas-policy.sh` + `software/zacas/` | §8: Q illegal trap; W/D hard mini; Spike ≠ golden |
| `mc-spo-veri` | directed (optional) | `mc-spo-veri.sh` + self-built CRT ELFs (`work-ver/mc_spo_elfs`) | CRT Variane smoke (**7/7** with `MC_SPO_VERI_FORCE_IMAFDC=1`, Verilator 5.008): AMOCAS.W/D, st-fwd, fence, cas_lock, cf/mispred stream. Residual hang/flake: `cas_stream`+`stream_plane` via `MC_SPO_VERI_FULL=1`. Prefer `mc-mini-veri` for hard bare CAS |
| `ara-vector-path` | directed (optional) | `ara-vector-path.{sh,ps1}` + `testlist_ara_vector.yaml` | U10ᵇ RVV (I ch9): Ara vendor + `Flist.ara` + `server_math_v` + DTS `v` + directed soft-skip/misa/LMUL memcpy + attach/lint gate (full RVV compliance cosim still open) |
| `ai-policy-codec` | directed (optional, remote) | `verif/regress/ai-policy-codec.{sh,py}`, `verif/tb/ai_island/tb_g6lc_ai_policy{,_steer,_resource}.sv`, `policy_main.cpp`, `policy_efficiency.cpp` | Eight-state control plus format-aware benefit steering: literal/randomized scoreboards, native zero/NaN/subnormal handling, format epochs, topology equivalence, 380 ticking scheduling-model fixtures per steering build, 28 matched-format workload pairs and native-trace replay; steering now uses full 16-bit `m/n/k` retention and a `(m+n)*rowbytes(active_k) >= read_bytes` benefit gate. Usage, signed improvements and fixed-code comparators are in `efficiency.json`; per-run synthesis/formal reports own their counts. Local `--synth-only --yosys <existing-yosys>` covers wrappers on/off + 12-step SAT safety/reachability (not induction). `g6lc_ai_island_top` now elaborates with `g6lc_ai_policy_steer` and observable PMU words, and the first safe downstream consumer (policy `prefetch_depth` -> `g6lc_ai_gemm_seq` `ar_max_i`) is wired and re-run through `ai-island-dma` and `ai-island-policy-walk`. `tb_g6lc_ai_gemm_backend` also checks consumer-off/consumer-on numerical equivalence by running the same INT8 GEMM with `ar_max=MaxAROut` and `ar_max=2` (policy `prefetch_depth=1`) and comparing C. No measured MAC/s or silicon throughput evidence. |
| `ai-gemm-reuse` / `gemm-concurrent` | directed (optional; remote runner + local sweep script) | `verif/regress/ai-gemm-reuse.py` (remote, source-hashed snapshot, `--assert`, preserved build/sim logs), `verif/tb/ai_island/run-gemm-concurrent.sh`, `verif/tb/ai_island/tb_g6lc_ai_gemm_concurrent.sv` | N `g6lc_ai_gemm_seq` engines through the real `axi_mux_intf` into ONE shared `g6lc_ai_dram_backend`, now also driving the real `va_turbo_select` recipe-16 consumer (mask `1<<16`, owner lease/epoch, exact-plan assertions). Every C element is checked against an independent integer reference, C is poisoned before each measured phase, and signed exactly-representable operands run in all seven formats alongside the original all-ones cases. Paired baseline (forced reload) versus resident reuse on the same physical engines, serial and concurrent, with cold priming reported separately and PMU read/write sums asserted. First signed run FAILED and caught a real harness bug (packed negative elements sign-extending across neighbours, `exp=0000000d got=ffffffff`); after the fix eng=1/nch=1/VA=1 PASSES (`ai-gemm-reuse-20260907T035117Z-6c1a1a1cf00c`): warm reuse 1.12x-1.18x with operand read beats exactly halved at m=n (INT8 378->328 cycles, r 64->32; FP32 1338->1192, r 256->128), and the 3-batch total including the cold prime still exceeds one baseline batch. 21 directed cases pass: cold/warm, epoch/pointer/stride/n/k/format mismatch, m-not-a-B-key, explicit invalidation, missing permission/lease, stale window, level 0, runtime disable, injected RRESP error recovery, INT4 odd n/k, and C/B alias refusal. Adds a `DECODE` residency experiment at m=1 alongside the square `DUAL` one so both appear in one run (remote `...T010220Z-bddf7872d7ad` PASS): FP32 158->85 resident-B = 1.859x and ->75 both = 2.107x against the square tile's 1.1225x/1.2792x, i.e. 1.53-1.66x larger, confirming a square tile is the least favourable shape for recipe 16. It corrected the model twice: the work terms must be CEIL'd (invisible on square tiles, where beta*beats is integral; at m=1 every fractional case landed on .125 and measured one cycle higher), and the decode gain SATURATES near 2x at 8 lanes with the cap being `steps + c` rather than traffic -- for INT4 the constant alone is 58% of resident-both, which is why INT4 has the worst decode ratio despite the same 8/9 B share. Reconciled in closed form by `1 + beta*(row_bytes/8)/ceil(row_bytes/lanes)`, which rises with lane provisioning. Asserts only invariants, never the speedup: bit-identical C across all four residency points, read beats equal to the per-lease expectation, both-resident reading zero operand beats, and the PMU hit flags. Also parameterises JOB_M/N/K, removes the m*n-even assumption, and guards a latent loader bug (INT4 at k=8 gets a 4-byte row stride the loader mis-reads; all-ones fixtures pass, the first signed tile fails). Adds a `LOSSLESS` paired measurement (harness consumer mask `1<<1`, recipe 1): each pair runs the same logical matrix twice on one engine, at the source format and at the target, with per-element exactness PROVEN on both tiles before either run, C poisoned between them and every C word compared. Remote `...T194820Z-3bf33be6b3dc` PASS: INT8->INT4 189->109 (1.733x), beats 32->16, max_diff=0 BIT-IDENTICAL in hardware; FP32->BF16 and FP32->FP16 669->349 (1.916x), beats 128->64, max_diff=0. The byte ratio is asserted rather than eyeballed. A second `wide_exponent` data class then WITNESSES the regrouping the first could not: `mantissa * 2^exponent` with positive exponents only is still integral (so no fractional operand path was needed), with the mantissa bounded by the target's explicit mantissa bits and `mantissa << max_exp` inside its finite range. Remote `...T202101Z-6f8842a4669a` PASS: FP32->BF16 32 ULP with 38/64 elements differing and FP32->FP16 5 ULP with 19/64, both `bit_identical=0`, while INT8->INT4 stays bit-identical at wide magnitudes (integer accumulation has no rounding site at any scale). 32 ULP is <= 3.8 ppm worst-element against the >= 16,384 ULP a single dropped BF16 mantissa bit would cost, so the 256 ULP bound separates regrouping from lost operand bits. Having no single golden (the two runs differ by design), that class asserts instead that neither run errored, that no C word is still the poison value, that the difference is bounded and that it is nonzero somewhere; the small-integer class is retained as the control with full golden checking. An assertion firing on the first run also corrected the selector model: equal-width refusal applies to the narrowing arm only, since recipe 1's integer repack arm still admits INT4->INT4 as an exact non-narrowing plan. Also asserts the operand-bank alias fix. eng={1,2,4} all PASS (`...T044438Z-6694e3e3bcc6`, `...T045844Z-2464ca922d94`) and show the two levers COMPOSE: reuse gain grows with contention (INT8 1.152x -> 1.255x -> 1.358x for 1/2/4 engines) and concurrency improves once reuse removes the weight traffic (4-engine INT8 2.077x -> 2.448x, FP16 2.374x -> 2.879x, FP32 2.433x -> 2.936x; efficiency 52-61% -> 61-73% of 4x), for a combined serial-cold to concurrent-warm 2.821x/3.262x/3.296x. Adds an OPPORTUNISTIC mixed-stream sweep: eight jobs where misses genuinely change B identity, asserting the hit count equals the intended count and re-checking C after every job. INT8 1.034x/1.070x/1.110x/1.130x at 2/4/6/7 hits of 8 with read beats falling exactly linearly (256 -> 144); FP32 1.028x -> 1.105x; measured speedup matches `1/(1-0.132h)` to three decimals, so the 1.36x headline needs both ~100% hits and multi-engine contention. Adds 32 directed resident-A cases (cold/warm, epoch/pointer/lda/m/k/format mismatch, `n` NOT part of the A key, explicit invalidation, missing lease, A/C alias, error and RRESP recovery) and a four-point `DUAL` experiment per format measuring none/A/B/both on the same engine with identical work: INT8 189/164/164/**139** cycles and 32/16/16/**0** read beats, FP32 669/596/596/**523** and 128/64/64/**0**, i.e. both resident issues NO operand reads. `VA_TURBO=0` reports 1.000x on all four points with no hits. Two RTL defects were caught here rather than in review: the A skip keyed off `cacheable_q` (still clear in ST_CHK where A decides, making the skip dead code while the PMU claimed a hit), and `pmu_reuse_b_hit_o` missing the ST_CHK -> ST_MAC both-resident path. Also refutes intra-engine lane grouping: INT8 k=16 at PE_LANES=16 and 32 is byte-identical (250/200/125), because one element is written per last reduction step so the engine is retire-bound exactly where lanes are idle. Build parallelism is now MEASURED, not assumed: the runner verilates and makes as separate steps under `/usr/bin/time`, passes `VM_PARALLEL_BUILDS=1` explicitly, and records CPU percent. That exposed a 101% CPU 3,712 s build whose cause was the testbench's single `--timing` coroutine (321,102 lines in one 27.4 MB TU); table-driving the experiments cut the four-engine build to 68 s at 168% and the whole run from 3,740 s to 100 s. `VA_TURBO=0` control (`...T043236Z-aca0f8a5fd4f`) reports identical warm cycles/beats and never a hit. Verilator cycles on the class-0 SRAM model: a traffic/latency answer for repeated same-weight jobs, not MAC/s, not silicon, not model inference, and not a measurement of intra-engine lane groups. |
| `ai-island-dma` | directed (optional) | `verif/regress/ai-island-dma.sh` + `verif/tb/ai_island/tb_g6lc_ai_island_dma.sv` + `ai_island_dma_main.cpp` | Live `EnableDmaFetch=1` Verilator smoke with an AXI stub memory: a v2 GEMM descriptor is DMA-fetched, the policy codec/steering are explicitly enabled in a test-local `ai_cfg_t`, and after `ST_OK` completion the sticky policy words at `0x0190..0x019C` are non-zero. First downstream consumer wired: `policy.prefetch_depth` drives `g6lc_ai_gemm_seq.ar_max_i` (clamped to `MaxAROut`), gated by `AiCfg.PolicyCodecEn` and off by default; dense GEMM numerical traversal is unchanged. |
| V/A-Turbo recipe calculations | directed (part of remote `ai-policy-subcode`) | `tb_g6lc_ai_policy_subcode.sv`: `va_heuristic_checks`, externally driven on/off synthesis wrappers; `ai-policy-subcode.py` requires the VA pass marker | 18,473 swept cases plus directed bounds/approval/consumer/window checks PASS in all five cache-off and five cache-on profiles (`ai-policy-subcode-20260907T012755Z-43d44da4f6cb`). Integer-zero proof required, no floating-zero shortcut, explicit conversion evidence, K=1..256 and capacity=0..8. Adds independent 64-bit rational oracles over every precision code and every Q8 kappa value plus 369 directed admission checks. The suite first FAILED at E4M3 (`got=128906 expected=128907`, `ai-policy-subcode-20260907T033251Z-f86e57c24c7e`) and then PASSED (`ai-policy-subcode-20260907T034054Z-8edb3d5bfd7c`, 13,574 controller cases / 6,246,546 checks; cache profile 1,606,960 checks). Now asserts: upward RNE ceilings including sub-ppm widths, a separate toward-zero truncation bound for recipes 21/25/30/31, recipe 26 refused as analytically unspecified, `20'hfffff` invalid/overflow sentinel that a waiver may NOT override, upward-rounded `(eps*kappa+255)>>8`, flatness that only tightens the FULL first term, `relative_domain_valid` required for REL, finite over-budget waivers still recorded as empirical, and exact recipes needing no evidence. Host side: `verif/tb/ai_island/test_policy_approx.py` adds 25 tests (10 stdlib + 15 torch) covering rational oracles, cancellation/zero references, subnormal-overflow refusal and strict JSON (`schema_version=2`, nonfinite -> null, `universal_proof=false`). Corrected sample validation (`policy-approx-corrected.json`): INT8 raw 311,550 ppm / RTL-matched **312,489 ppm** (level 13) replacing the non-matching 310,931; INT4 and 2-bit truncation now exceed 100% and are refused rather than clipped; FP16/FP8 are `unqualified_arithmetic_premises` because those tiles leave the normal-domain conversion range, so no empirical conclusion is drawn. 12 of 12 remain inadmissible at per-element granularity. Adds the moving-window bound: `VA_WINDOW_BOUND` (66,916 checks -- rounding sites `2*ceil(K/window)-1` for k=1..256, the accumulation term against a 64-bit rational oracle over kappa 0..1024, and 36 additive-total cases asserting a term can never REDUCE the bound) and `VA_WINDOW_ADMISSION` (the claimed window must equal `va_turbo_window_log2(numfmt, lanes)`, 8 mismatches charged nothing, sub-unity windowed kappa refused, floor added exactly and out-of-range floor ignored, and the subnormal admission that needs floor AND matched window). The window ADDS the post-reduction term and never replaces the per-product one, because substituting it is measurably unsound (INT8 6,419 ppm windowed vs 37,134 measured, 5.8x). Host side adds 25 more tests (41 total) including `test_windowed_bound_is_diagnostic_for_per_product_epsilon`, which locks that refusal in. FP16/FP8_E4M3/FP8_E5M2 move from refused to qualified at levels 5/13/13 via the absolute floor, and every previously admitted bound got slightly worse now that the FP32 accumulation term is counted. Adds `VA_STACK_REQUEST`: request-side composition (`va_turbo_stack_request`) folds a finished stage into the request so the next selection derives bound/window/budget at the final format, making narrowing-collapse, window-follows-endpoint and the residency/format hazard STRUCTURAL rather than checked (the transform clears `reuse_*_valid` on a format change exactly as the hardware key misses). Asserts the fold advances `numfmt`, clears reuse evidence unless `resident_at_target`, that re-narrowing to the same format is not a narrowing, that the window follows the advanced format, that an exact stage cannot erase a carried bound (kind promoted to REL so the admission gates apply to the stack), that a carried bound is re-gated against the budget, and that `prior_bound_ppm = 0` leaves selection bit-identical. Two measured reversals are recorded with it: carrying an EPSILON into the `eps * kappa` multiply both double-scaled the earlier stage and de-constanted the per-recipe multiply (ABC stalled >31 min at 0.1% CPU), fixed by carrying the BOUND and adding it after the multiply (+339 selector cells, synthesis back to 16s); and the request-side top still stalls ABC (>13 min vs 31s) because `select -> fold -> select` is one combinational cone of ~2x depth, so it is excluded from the synthesis gate by design and plan-side composition remains the combinational form. Adds `VA_COMPOSE`: plan composition (`va_turbo_compose`) checked as an algebra -- orthogonal resource fields union, conflicts are refused rather than silently resolved (two conversion targets, two group geometries), an unapplied input cannot be composed into permission, composition is order-insensitive, `compose(a,a) == a` (narrowing collapses), per-product error terms ADD so an approximate stage composed with an exact one still pays its own term, the budget is re-gated from the REQUEST rather than inherited from an input plan, the window is recomputed from the endpoint, and above all the ORDERING HAZARD is refused: both residency keys in `g6lc_ai_gemm_seq` include the format (lines 554/643), so a narrowing that changes `numfmt` is a residency miss by construction and composing them requires the caller to assert the resident tile is already at the target format. New synthesis top `tb_g6lc_ai_va_turbo_compose_on` makes its area measurable (a package function costs nothing until instantiated): one selector 4,567 cells, two selectors + compose 12,521, both 0 sequential and 0 latches. Composition also exposed a real error in the lossless classification -- exactness depends on the TARGET (an INT8 job accumulates in exact integers) not on both ends -- taking exact pairs from 1 to 9 of 17 and shrinking the selector by one comparison. Adds `VA_LOSSLESS_NARROW`: lossless narrowing (recipes 1/3/17) extended beyond the integer-only gate that had excluded FP32 from every exact optimisation. Sweeps all 64 (src,dst) format combinations and admits exactly the 17 strictly-narrower ordered pairs, asserting `VA_ARITH_EXACT`/eps=0 for the bit-identical integer-to-integer case (INT8->INT4) and `VA_ARITH_REL`/1 ppm accumulation epsilon wherever a float accumulator regroups, that `row_bytes` really shrinks, that equal-width pairs are refused, that `lossless_proven` is mandatory, that a float source without a narrow target still falls back to the integer-only rule, and that recipe 17 still needs its resident-B lease. Measured quality: FP32->BF16 5.803 ppm against the approximate twin's 7,828 (1,349x tighter), FP32->FP16 0.323 vs 977, FP16/BF16->FP8 exactly 0.000. Isolated selector synthesis 4,002 -> 4,619 cells (+617, +15.4%), 0 sequential, 0 latches, disabled wrapper still zero. Selector-only: no consumer mask bit and no `lossless_proven` producer yet, no execution consumer for approximate arithmetic, no universal proof, no STA. |
| `ai-policy-subcode` | directed (optional, remote) | `verif/regress/ai-policy-subcode.{sh,py}`, `verif/tb/ai_island/tb_g6lc_ai_policy_subcode.sv`, `policy_subcode_main.cpp`; `build-platform/test/config.test.ts` | Five parameter profiles PASS: 13,574 standalone cases each, exact 32-cycle completion, native rounding, cost/threshold boundaries, malformed geometry, busy-start rejection and reset/flush/disable. Actual steering on/off comparison covers all primary outputs: 1,172 accepts, 444 results, 712 cancellations per build. Separate handcrafted prefill/decode/routed/diffusion tile reports include external traffic and evaluator tax; all 105 named fixtures retain subcode 0 at read128/read512, so incremental modeled MAC/cycle regresses. Remote artifact `ai-policy-subcode-20260906T121408Z-82b41477e961`; feedback self-tests distinguish positive/tie/regression and reject invalid counts, and all five profiles explicitly report performance `NOT_QUALIFIED` independently of correctness PASS. Local `--synth-only --yosys PATH --formal required`: 4,881 generic cells / 340 sequential / zero latches; disabled zero; 36-step, four-assertion fixed-INT4-fixture control proof plus completion witness (not datapath/integration proof or STA), artifact `ai-policy-subcode-synth-20260906T115809Z-e9b58abe2d73`. Cache extension: five cache-on profiles PASS alongside cache-off profiles (`ai-policy-subcode-20260906T132220Z-e638dd091632`), each 1,556 hits/1,623 misses or rejections; full-key changes, 32-to-1 latency, cancelled-search exclusion and primary-output equivalence. Latest generic cache off/on: 4,880/5,473 cells, 340/342 sequential, no latches; 72-step fixed-fixture cache control/hit witness PASS, not numerical/full-key induction (`ai-policy-subcode-synth-20260906T132132Z-356d75ad3869`). |
| `ai-policy-calibration` | directed (optional, host metadata/model) | `verif/regress/ai-policy-calibration.sh`; `capture_policy_model.py`, `policy_calibration.py` and their tests under `verif/tb/ai_island`; subcode runner `--replay` | Remote provisioning basis (`verif/regress/ai-gemm-codec-basis.py`, proxy-only): six points x five shape classes x seven formats x every AR depth, 2,100 records, digests stable; best provisioning is format-dependent and shape-independent, FP32 reaching +320.0% at 64 lanes. Coarse generic area 383,575 -> 2,416,615 cells for 8 -> 64 lanes, so ganging buys 4.20x for 6.30x while four clusters reach 4x for 4.00x. Depth proxy 1493 -> 1626 levels is not a frequency claim (untechmapped, and pipelining the dot moves it four levels while adding +55% cells); no STA exists. After the constant-bound loop change, `run-gemm-stripe`, `run-gemm-channels`, `ai-island-dma` and the remote codec suite all PASS with byte-identical measured cycles. Measured AR-depth feedback: `tb_g6lc_ai_gemm_backend +measure` sweeps every legal AR depth per format with identical result digests, and `policy_measure.py` (35 tests PASS) emits `g6lc.policy-measure.v1` with exact-rational MAC/cycle; depth 2 beats depth 1 by `+5.263%` worst case. Default sweep-off directed run unchanged and passing. Local WSL dispatch, one small job per format, so diagnostic-grade and not silicon. 114 capture/calibration/motif host tests PASS (initial capture/calibration subset 57); structural templates, ordered epilogue recognition, exact evidence guards, normalized gain consistency, warm-up/hold/cooldown and rollback are host-only. Template transfer is limited and no actual array timing is admitted. Actual pinned pretrained SmolLM2/Pythia captures in FP32/BF16, prefill/decode and 63/64-token cases, disjoint model/weight holdout, native transposed linear weights, sample validation, exact tile/MAC conservation, signed gains and fixed-service 6x target bounds. 84 sampled metadata/cost cases PASS actual RTL replay at read128/read512 (`ai-policy-subcode-20260906T130005Z-fa2eef33ac8a`, `ai-policy-subcode-20260906T130006Z-3b1257758971`). Fitted parameters remain unchanged and do not improve throughput; masked-tail oracle is exploratory, not deployable. Not numerical tensor/AXI replay, QEMU inference, or live floating grants. |
| `ai-native-eval` | directed (optional, native model) | `verif/regress/ai-native-eval.{sh,py}` + `ai-tensor/python/ai_tensor/{c_abi,numfmt}.py` + `g6lc_qemu/tools/ai_tensor_bridge.py evaluate` | Descriptor-v2/k-major native-byte interop against live mask 3 and a software-only format fixture; canonical FP32 NaNs, grant/SP24 refusal and independently checked numerical outputs/negative controls. 84 requests per profile: live 16 executed/68 rejected; software fixture 82/2; 17 negative checks each. Requires a built native binary; neither QEMU guest execution nor RTL cycles/MAC/s. |
| `ai-desc-formats` | directed (optional, remote) | `verif/regress/ai-desc-formats.{sh,py}` + `verif/tb/ai_island/{tb_g6lc_ai_desc_formats.sv,desc_formats_main.cpp}` | Helper legality/grants plus actual descriptor-engine refusal/start/handoff: 3,072 helper checks, 1,024 wide-mask cases, 1,024 engine cases, 4 starts, live mask 3, all enum values 0..7. Effective legacy INT + EW=1 alias must grant and hand off as INT4; unsupported dtype/accmode/EW/SP24 combinations fail before operand fetch. Not full GEMM/SoC evidence. |
| `ai-fp-mac` | directed (optional, remote) | `verif/regress/ai-fp-mac.{sh,py}` + `verif/tb/ai_island/{tb_g6lc_ai_fp_mac.sv,fp_mac_main.cpp}` | Exact widening, separate RNE FP32 multiply/add, flags, held response and reset/flush/disable cancellation. FpPipeRegs 1/2/3/5: measured scalar latency 4/6/8/12 and II 6/8/10/14 cycles; 141,587 widening probes and about 40k scalar transactions per variant. Existing-vendor lint baseline is explicitly audited with negative controls. Standalone generic synthesis, widening properties and bounded control checks are separate evidence, not floating GEMM or ISA F/D conformance. |
|| `ai-pe-dot-float` (FP_DOT_MAXW invariant) | directed (remote) | `verif/regress/ai-pe-dot-float.sh` + `verif/tb/ai_island/pe_dot_float_main.cpp` | Adds the FP_DOT_MAXW sufficiency invariant: `fp_dot_product_aligned` silently zeroes a product whose alignment shift reaches 640, which would drop the LARGEST term in a window (a wrong answer, not a rounding). `block_exp` is the minimum lane exponent so the shift is non-negative, and the worst case is 506 spread + 48 product bits + 8 bits of 256-lane headroom = 562 of 640, so the arm is unreachable for every supported format -- but nothing checked it. Now asserted per cycle in `g6lc_ai_pe_dot_float` (translate_off) and exercised at the limit by directed max-spread vectors (max normal squared beside min subnormal squared in one window) for FP32/BF16/FP16/E4M3/E5M2. 5,024 checks PASS. An output-only check cannot catch a drop here: the dropped term is below the ULP of the surviving one, which is why the invariant is inside the DUT. |
| `ai-pe-dot-float` | directed (optional) | `verif/tb/ai_island/run-pe-dot-float.sh` + `verif/tb/ai_island/pe_dot_float_main.cpp` + `verif/tb/ai_island/run-gemm-backend.sh` + `corev_apu/ai_island/g6lc_ai_pe_dot_float.sv` + `corev_apu/ai_island/g6lc_ai_pe_dot_float_pipe.sv` + `corev_apu/ai_island/g6lc_ai_gemm_seq.sv` | FP8/FP16/BF16/FP32 block-floating dot product, Lanes=4/256; combinational `pe_dot_float` and pipelined `pe_dot_float_pipe` verified with Verilator. Pipelined variant stresses back-to-back issue with differing `numfmt` and per-lane valid masks; Lanes=4 and Lanes=8 PASS 5,028 checks each with 1-ULP tolerance for finite BFP-vs-float rounding. GEMM backend (`tb_g6lc_ai_gemm_backend`) PASS for nch={1,2,4,8}, `dpf=0,1`, across INT4/INT8/FP8/FP16/BF16/FP32. NaN/Inf/zero propagation, subnormals and signed zero. Yosys `read_slang`, `check -assert`, `synth -noabc -top g6lc_ai_pe_dot_float -flatten` and `synth -noabc -top g6lc_ai_pe_dot_float_pipe -flatten` all report zero errors/warnings and zero CHECK problems; mantissa product is now an explicit 24×24 multiplier. Live grant/PE masks still INT8/INT4 by default. Lanes=256 is an elaboration/lint gate, not a timing/performance claim; not an ISA F/D extension. |
| `ai-host-completion` | host protocol (not ISA/RTL evidence) | `ai-tensor/tools/ait.py test`, `python/tests/test_qemu_uio_backend.py`, Rust `mmio`/`policy`/`irq` tests | Test-first queue-1/DESC separation, full-width qid rejection, delayed acceptance, wrong-ticket/idle/spurious-IRQ refusal, timeout ownership, single completion claim and 23-bit ticket limits. Host gate: 101 Rust tests and 289 pytest passes / 5 explicit skips; no numerical grants or architectural status promoted. |
| `ai-spine-qid-review` | directed (remote; no-DMA spine) | `verif/regress/remote/run_ai_spine_review.py` + `verif/tb/ai_island/sim_main.cpp` | Source-hashed EnableDmaFetch=0 spine, assertion-enabled single-thread model, qualified private runtime plus original/fixed canaries. Before tag `ai-spine-qid-before-20260928-r6` fails four qid 2/255 doorbell/sideband cases while q1/permissions/FIFO controls pass; `ai-spine-qid-after-20260928-r2` passes in 446 cycles and detects its false oracle. Yosys generic smoke: 1,412 cells, zero latches/SCCs. Not DMA/GEMM/PMU/full-SoC or physical qualification. |
| `ai-dma-contract-review` | directed diagnostic (remote; reduced 8-MAC geometry) | `verif/regress/remote/run_ai_spine_review.py` + `tb_g6lc_ai_desc_island.sv` | Closed source archives, runtime canaries, qid/status, PMU width, full-FIFO refusal and fetch-error conservation. Before/after failures retained; FIFO-error sequences each check 18 identities. Six aggregate-AXI UNOPTFLAT findings keep the gate INCOMPLETE even with positive functional cases. DMA synthesis is a separate gate, not physical area. |
| `ai-gemm-protocol-review` | directed diagnostic (remote) | Same runner + `tb_g6lc_ai_gemm_backend.sv` | Seven encodings, 2x3x17 and 2x1x17 signed data, negative INT4 padding, poisoned C, 56 exact output checks. Three-cycle bounded AR/AW/W stalls and complete channel payload stability assertions reproduce mutable AR ID and premature C reads; held-slot/committed-row repairs pass 909 stall observations with DotPipeFloat=0/1. C-bit negative oracle detected. No numerical grant or full equivalence claim. |
| `ai-nameplate-review` | helper regression (remote/host) | Same runner `--stripe`; `tb_g6lc_ai_dram_stripe.sv`; Rust `format_trace`; Python `test_va_turbo.py` | Fractional 0.5/1.25/1.5-GHz and u32 saturation cases fail before multiply-before-divide repair and pass afterward. Helper-only strict elaboration/negative oracle; not measured bandwidth. Host full gate now 102 Rust tests, 289 Python passes / 5 skips / 11 subtests. |
| `ai-cpl-fifo-review` | leaf regression/formal (remote) | Same runner `--fifo`; `tb_g6lc_ai_cpl_fifo.sv` | Independent queue scoreboard checks identity/status/IRQ/count, full push/pop, wrap, empty/overflow attempts and mixed traffic at depths 1/3/16. Depth1 bounded safety; depths3/16 reset-base plus induction, stored-order/pointer invariants, ticket-bit negative and reached full-swap cover. Direct depth16 BMC timeout is retained, not a proof. Not full-island admission. |
| `ai-iterative-rate-review` | reduced DMA + rate arithmetic/structure | Same runner and descriptor-island TB; `g6lc_ai_pmu_rate` in island top | Existing PMU/CAP aliases keep value and saturation while reads wait for a serial calculator. 272 independent comparisons, mutated busy inputs, fractional clocks/zero/saturation and alias checks pass; directed nonzero wait80. Rate synth95 coarse cells, zero mul/div/mod/latch/SCC cells. No mapped timing claim. |
| `ai-command-fifo-review` | storage leaf (remote) | Same runner `--command-fifo`; `tb_g6lc_ai_cmd_fifo.sv` | One-cycle tc_sram, valid/ready order/conservation and backpressure at depths1/3/64; negative oracle. D64 conserves1513 transfers, synth83 coarse cells/8192 SRAM bits/no latch/SCC. Not a physical-area claim. |
| `ai-queued-admission-review` | optional island/APB candidate | Same runner `REVIEW_AI_QUEUED=1`, `review_queued`; descriptor-island TB | Before-run detects absent CAP. After-run fills16 completions+2 commands, rejects the next attempt, refuses protected/mode writes without effects, retains a stalled sideband, and executes2 queued asymmetric GEMMs with full-u32 tickets and all C words checked. Default-off spine also passes. Enabled synth10012 coarse cells/6726 FF bits/no latch/SCC; overall INCOMPLETE due6 strict aggregate-AXI findings. Core producer/QEMU/full-SoC remain open. |
| `ai-strict-dma-review` | reduced DMA, strict lint green | Runner default DMA lane, `ai-strict-split-20260928-r7` | Zero `UNOPTFLAT` after bit-split AXI copies, the `g6lc_ai_axi_cut` registered DMA boundary, a sim-stripe register slice and `isolate_assignments` on two vendor demux valids (probe re-proves a real loop still fails). Seven directed cases + negative oracle PASS; synth10092 coarse cells/7446 FF, no latch/SCC. Not live geometry, timing or SoC qualification. |
| `ai-measure-review` | reduced-geometry characterization (remote, diagnostic) | Backend lane `measure`/`measure_k` cases, `ai-measure-dpf0-20260928-r1` | 140+164 MEASURE records over 7 formats, 5 shapes, k=16/32/64 and AR depths with per-phase LA/LB/MAC/STC and stall counters; all goldens re-checked; phases shown sequential, output-serial MAC, AR cap affects loads only. Model measurements on 8 lanes with sim memory, not live-512 or silicon. Bench TB mux lint stays INCOMPLETE. |
| `ai-torch-module-offload` | pytest (torch, optional transformers) | `ai-tensor/python/tests/test_torch_backend.py` (9), `test_numfmt_vectorized.py` (7) | `AiTensorLinear`/`AiTensorConv2d`/`replace_linear`: prepacked k-major weights, AccTile blocking, exact INT8 K-split, ordered-FP refusal + counted fallback, corruption control, BERT layer swap, custom op; vectorized reference bit-identical to scalar on 7 formats. Virtual-backend evidence only; no model-quality or hardware claim. |
| `ai-llm-qualification` | pinned-model run + record tests | `ai-tensor/tools/qualify_llm.py`, `fixtures/qual/*.json`, `test_qual_records.py` (5) | distilgpt2@2290a626, 256 fixed tokens: W8A8 K-group-128 with float lm_head PASS (ppl -0.1 %, top-1 0.973, 100 % offload); per-row W8A8 and quantized lm_head recipes retained as FAIL records. Software-reference virtual evidence; inferred budget pending ratification; diffusion pipeline blocked on `diffusers`. |
| `ai-soc-g6lc64-ai` | full-SoC Verilator build + directed ELFs (isolated remote copy, before/after) | `verif/regress/ai-matrix-build-harness.sh ai`, `verif/regress/ai-matrix-veri.sh` (30 default + `ai_numfmt_grant_smoke`), baseline `/opt/testharness/ai-iso-base` | BUILD OK with READY/attached, AXI cut, accumulate, PMU, retired-watermark ports. 28/30 PASS after fixing the `ai.poll` head-only regression (watermark) and 12 stale ELFs (v1 descriptors, 256-geometry, nameplate 8, row-major B). Pre-existing on baseline: `ai_irq_plic_smoke` (PLIC claim 0), `ai_gemm_tile_2x2_smoke` (stale ticket on 2nd latched-doorbell GEMM; `ai_cpl_fifo_multi_claim` layout-sensitive). Functional SoC evidence; not timing/physical. |
| `ai-flat-panel` | backend bench directed case + package tests | `tb_g6lc_ai_gemm_backend +review_flat` (local `ai-ops-bench.sh`, both dpf), `+measure` 156-record identity, `review_accumulate_island` CAP words, `test_torch_backend.py::test_flat_panel_caps_take_the_whole_k_in_one_job`, `check_c_abi.py` (53) | Flat panel mapping: one `k = 2*MAXDIM` job == chained accumulate pair bit-exact (INT8 + FP32 pitches), `reuse_b` hit on the flat panel, bank-overflow panel refused with no traffic: PASS checks=19; in-box shapes cycle-identical (156/156). Software boxes K by published bank bytes (`max_k`); legacy parts unchanged. Island gates `ai-flat-island-20260929-r1..r3` (strict lint 0, `$div` 0, CAP words). SoC (bench SKU, `-DKBOX=1024`, `ai-bench-flat-20260929-r1`): 1x256x1024 INT8 one job 33,812 cy cold, `reuse_b` **778 cy / 43.5x** (K-split version: two jobs 34,595, no hit). Cycles of the built geometry, not timing. |
| `ai-resident-slots` | backend bench directed case + VA island synth | `tb_g6lc_ai_gemm_backend +review_slots` (local `ai-ops-bench.sh`, both dpf), `+measure` identity, `run_ai_spine_review.py REVIEW_AI_VA=1 REVIEW_AI_SLOTS={1,2}` (`ai-slots-synth-s1/s2-20260929-r1`), `ai-slots-island-20260929-r1` | Two-slot resident-B directory: two half-bank panels alternate and both hit with distinct correct C, no-flag not served, big panel evicts/is resident/is evicted, invalidation clears: PASS checks=16; 156/156 cycle-identical; production island netlist unchanged (VaTurbo off); VA island 12,517 -> 12,571 cells, 8,854 -> 8,995 bits, strict lint 0. Reduced geometry; cycles not timing. |
| `ai-trail-store` | backend bench measure identity + new shape | `tb_g6lc_ai_gemm_backend +measure` (156 records identical; new `1x32x16` shape), directed cases SIGNED/ACCUMULATE/FLAT/SLOTS/AXI_PROTOCOL bit-exact | Intra-row C trail store for rows >= `TrailMinCols` behind `TrailMinPairs` written pairs: 1x32x16 MAC+store 94 -> 76 (INT8), 286 -> 268 (FP32). SoC resident points re-measured in `ai-bench-trail-20260929-r1`. Reduced geometry; cycles not timing. |
| `ai-diffusion-qualification` | pinned-pipeline run + record tests | `ai-tensor/tools/qualify_diffusion.py`, `fixtures/qual/tiny-sd-pipe-*.json`, `segmind-tiny-sd-*.json`, `test_qual_records.py` (diffusion cases) | tiny-stable-diffusion-pipe@3ee6c9f2: 74 Linear (121 with conv2d) offloaded, PSNR INT8 60.4 / FP8 48.7 / BF16 71.3 / INT8+conv 41.6 dB vs FP32; pretrained segmind/tiny-sd@cad0bd74 (101 Linear, 100 % offload): INT8 g128 30.7 dB / MAD 0.0205 FAIL (retained), INT8 g64 35.0 dB PASS, BF16 48.5 dB PASS. Virtual evidence; budgets (PSNR >= 30 dB, MAD <= 0.02) await ratification. |
| `ai-b1-parity-real-repo` | generated QEMU machine from the real repo | `g6lc_qemu`: `Flist.ai_island` ingestion, `install-qemu --package E:/cva6 --target g6lc64_ai`, remote build (WSL-native, proxy key), `g6q_remote.py test --smoke --ai-island [--queue] --machine g6lc-g6lc64_ai` (`b1-parity-20260929-r8/r10`) | `g6lc-g6lc64_ai` boots OpenSBI v1.5.1 (`GSys LibreCore g6lc64_ai`, rv64imafdcbh); MMIO smoke AI_OK; **queue smoke PASS** (`ai.enq`/`ai.qfence`/`ai.poll`, v2 descriptor, register vs `ptr_done` completion agreement, ticket, ST_OK). CAP table in the generated device equals the RTL words (0x94=1, 0x98=0x80000, 0x9C=0x40000). Emulator-of-contract evidence, not RTL; the pinned QEMU cannot expose x10 to the plugin (B2 recording limitation, unchanged). |
| `ai-ops-bench-matrix` | SoC bench matrix assets (bench SKU) | `verif/tests/custom/ai/ai_bench_gemm.S` (FMT x MxNxK x PATH mmio/ai.enq x REUSE cold/a/b), `ai_bench_t0.S` (dot4/dot4a/mma/mvta+mvacc), `ariane_testharness` `G6LC_AI_TB_BENCH_SKU`, `ai-matrix-veri.sh AI_MATRIX_BENCH=1`, `tb_g6lc_ai_gemm_backend +measure_reuse` | 36 GEMM variants + 4 T0 ELFs assemble; bench SKU verilates with the FP-aware grant guard; local `+measure_reuse`: reuse_b -> lb=0/hit_b=1 and reuse_a -> la=0/hit_a=1 on all 7 formats with golden C intact. SoC matrix run pending the model build. Cycles of built geometry, not timing. |
| `ai-ops-bench` / `ai-ops-bench-soc` | local quick bench + SoC per-format bench | `verif/regress/ai-ops-bench.sh` (runner + snapshot, WSL Verilator 5.008), `verif/regress/remote/ai_bench_report.py`, `verif/tests/custom/ai/ai_bench_gemm.S`, island `+ai_pmu_trace` | 156 MEASURE records / 63 s locally; per-format cycles per op, MAC efficiency vs byte-lane model, load cycles/beat, bottleneck verdict. Element-size divide/multiply -> shift refactor verified cycle-identical on all 156 records. Sequencer behaviour on the 8-lane bench; SoC bench at built geometry; neither is timing/silicon. |
| `ai-oracle-controls` | suite oracle controls (H3) | `verif/tests/custom/ai/ai_must_pass.S` / `ai_must_fail.S` in the default `ai-matrix-veri.sh` list (`CONTROL ok` / `ORACLE INVALID`), `g6q_remote.py sync` sentinel sha256 + `build` binary/-M help + `test --controls` (`-DAI_FORCE_FAIL`) | First FP SoC run: `ai_must_pass` FAIL -> `ORACLE INVALID` exposed the missing `.AiCfg` island port (every ELF hit the grant guard) instead of 32 silent FAILs. Negative control writes 3 so both harnesses classify FAILED on the spot. |
| `ai-fp-island-live` | live g6lc64_ai = FP island | `check_cfg` (T0 FormatMask float grants need RVF/RVD; IslandFpEn itself no longer does, WP-E 2026-10-01), `g6lc_ai_island_top` grant-subset-of-implemented (FP-aware), `g6q-diag` live pins (dtype 0xFB, SramBytes 5 MiB), `ai-tensor test_numfmt` live mask, `ariane_testharness` `.AiCfg(CVA6Cfg.AiCfg)`, remote `ai-chain7` (controls + directed suite + seven-format cold points on the shipped SKU) | `AiIslandDtypeMask 0x00FB`, overgrant control `0x0005`; testharness default branch now passes the package AiCfg to the island (was AiCfgOff = integer strip regardless of the package). |
| `ai-flat-formal` | bounded formal + run-time contracts | `corev_apu/ai_island/formal/g6lc_ai_gemm_flat.sby` (tasks bench/live/live4ch; `verify --formal`, `diag-ai-formal-paths`), `g6lc_ai_gemm_seq` C1-C4 `translate_off` asserts, `ai-ops-bench.sh` identity after the pure-function refactor | F1-F7 PASS (abc pdr, ~1 s each); pitch-off-by-one mutation FAILS F1+F3; two envelope assumptions recorded (`rem <= k_bytes`, beat-aligned bursts). 226/226 measure records identical. |
| `ai-scale-ladder` | SKU literals + V2 column array + derived table | `verif/regress/ai-scale-ladder.sh` (suite `ai-scale-ladder`): `tb_g6lc_ai_scale_ladder`, sby, `ai-ops-bench.sh AI_BENCH_OUT_COLS=1/2/4`, `ai_bench_report.py --sku`; island gate `ai-v2-island-20260930-r7` | Nameplates live 2.048 / V1 2.048 / V2 16.384 / V3 49.152 / V4 98.304 TOPS (3-column literal refused). OutCols=1 cycle-identical; OutCols 2/4 all directed cases PASS both pipes (FP32 16x16x16 MAC 2064 -> 528 at 4); gate strict lint 0, 11,896 cells, no SCC. Ladder cycles are DERIVED, not measured. |
| `ai-v1-wide-channel` | V1 wide port plumbing | `g6lc_ai_dram_join CLUSTER_DATA_WIDTH` upsizer, `ariane_testharness` `G6LC_AI_DRAM_WIDE_CH` (+`G6LC_AI_DRAM_ISLAND_PORT`), remote `ai-chain8` (bench SKU + wide, `1x512x512` cold/reuse_b) | 512-bit class-0 channel + island port, 64-bit cluster upsized; measured point pending (`ai-bench-v1-20260930-r1`). |
| `ai-overlay-l0` | island on any package: overlay + pins | `verify --lint --ai-overlay` (Verilator + slang with `G6LC_AI_OVERLAY[_INT]`) on smt2/ooo_int/ooo_int2_l3/stream8_l3/smt2_ooo_int/cv64a6_imafdc_sv39; `build-platform/test/ai-overlay.test.ts` drift test of the pinned `<pkg>_ai` packages + DTS; SoC-top Verilator lint (Makefile `verilate_command` `--lint-only`) for `g6lc64_ai`, `g6lc64_stream8_l3_ai`, `g6lc64_ooo_int2_l3_ai` | overlay adds no error (baseline red = in-progress T10g probes); SoC lint error-free (2026-10-01) |
| `ai-dma-inval` | coherent island outputs (`AiCfg.DmaInvalEn`, `CAP_OFF_COH`) | leaf `verif/tb/ai_island/tb_g6lc_ai_inval_queue.sv` / `run-inval-queue.sh` (inval only after B, per-line coalescing, hold, idle; `+oracle_negative` + `G6LC_MUT_INVAL_AT_AW` must fail); SoC `ai_coh_stale` (passes only with the CAP bit, fail 7 = not covered) and `ai_coh_stale_sw` (`cbo.inval` arm) in `ai-matrix-veri.sh` | leaf PASS 56 checks / 51 invals / 70 holds; SoC not yet run (queued behind ai-chain14 rebuild); cost unmeasured |
| `ai-mc-enq` | every core reaches the island, one ticket stream | leaf `tb_g6lc_ai_enq_arb.sv` / `run-enq-arb.sh` (RR, no drop, `G6LC_MUT_ENQ_ARB_FIXED` fails 200/1/1); `tb_g6lc_ai_enq_ready` island-stream ticket case (21 results); SoC `ai_mc_enq` (core 1 ticket 0, core 0 ticket 1, MMIO head agrees) | leaves PASS (67/67/68 accepts); SoC not yet run |
| `ai-ooo-cvxif-head` | CVXIF never speculative under OoO | leaf `verif/tb/core/tb_g6lc_iq_cvxif_head.sv` / `run-iq-cvxif-head.sh` (held below head, offered at head, not a barrier, port-0; `G6LC_MUT_CVXIF_NOHEAD` fails) | PASS 6 checks; `g6lc64_ooo_int2_l3_ai` AI subset not yet run |
| `ai-smt2-dual-issue` | CVXIF port-0 steering under dual issue | `core/issue_read_operands.sv` `gen_cvxif_port0_contract` SVAs, `config_pkg` check_cfg relax (contract stated), `verif/tests/custom/ai/mini_ai_dual_issue.S` (AI op in slot 1 x64 + reserved funct3=111 trap with precise mepc), `g6lc64_smt2_ai` package (`verify --lint --target g6lc64_smt2_ai` PASS: 265/6 warnings), remote `ai-chain9` | Stage A of SMT2+AI: two harts, dual-issue, AI island. Duplicate `L2PfMaxOutstanding/L2PfQuiet` keys removed from `g6lc64_smt2` (elaboration error inherited from N3). Boot-load benches and strict OpenSBI boot follow. |
| `ai-soc-hart0-guard` | waveform root cause + ELF repair | `ai-tile-vcd-20260929-r1..r6` (`vcd_apb_trace.py` on `work-ver-ai-trace`), 44 AI ELFs guarded | Duplicate doorbell AW traced to core 1 (`aw_req=0x2` at the hub) running the unguarded ELF on the two-core g6lc64_ai; not an island/bridge defect. Hart-0 guard after `_start:` in every AI ELF without one. SoC re-run (`ai-soc-retest-20260929-r2`, RTL unchanged): `ai_gemm_tile_2x2_smoke` PASS 20,471 cy, `ai_cpl_fifo_multi_claim` PASS, `ai_irq_plic_smoke` PASS 892 cy, `ai_queue_doorbell` PASS -> 30/30. |
| `ai-tile-seq-island` | island-only replay of the SoC ELF (remote) | `tb_g6lc_ai_desc_island +review_tile_seq`, `ai-tile-seq-20260929-r1` | Four latched-doorbell 16x16x32 tiles, tickets 31..34, claim + sticky-clear between, full C check: PASS checks=13. Localises the SoC completion-identity anomaly outside the island (bridge/core/ELF). `vcd_apb_trace.py` + `work-ver-ai-trace` model prepared for the waveform run (deferred: remote busy). |
| `ai-va-select` | pinned-model recipe ladder + record tests | `ai-tensor/tools/va_select.py`, `fixtures/qual/distilgpt2-va-select.json`, `test_qual_records.py` (va-select cases), `test_fp8_encode.py` (5), `test_torch_backend.py` fp8/bf16 | 12 recipes, calibration-filtered, cheapest re-measured on a held-out text: INT8 g128 + FP16 lm_head selected at 0.369x FP32 bytes (ppl -0.1/-0.3 %, top-1 0.973/0.9745); FP8 ladder rejected with measured numbers. encode_fp8 matches a brute-force RNE oracle. Virtual evidence; bytes not timing. |
| `ai-accmode-rtl` | backend + island gates (remote) | `tb_g6lc_ai_gemm_backend +review_accumulate` (`ai-accmode-rtl-dpf{0,1}-20260928-r1`), `tb_g6lc_ai_desc_island +review_accumulate` (`ai-accmode-island-20260928-r2`), `ai-spine-accmode-20260928-r2` | 112 checks per float-pipe setting: K=17 == k8 + k9(accumulate) bit-exact for 7 formats x 2 shapes, negative control overwrites; island: CAP 0x94=1, in-place doubling, accmode 10 refused; strict lint 0, synth 10350 cells/8192 FF. Reduced geometry; not live-512/physical. |
| `ai-accmode-extension` | Rust/Python unit + spine | `numfmt.rs` (seed/K-chain bit-exact, grant refusal), `lib.rs` descriptor-mode matrix with grant on/off, `test_torch_backend.py` chained K-split, `fixtures/qual/distilgpt2-fp32-accumulate.json`, `ai-spine-accmode-20260928-r1` | accmode 01 seeds from C behind `CAP_ACCMODE`; host K-split == one ordered reduction; ungranted devices refuse. FP32 distilgpt2 fully offloaded, top-1 1.000. RTL publishes grant 0 (not implemented); virtual evidence. |
| `ai-enq-ready-review` | core producer leaf (remote, diagnostic) | Runner `--enq`; `tb_g6lc_ai_enq_ready.sv` on `g6lc_ai_exec` | Held VALID for12 cycles with stable qid/ticket/ptr, no early result, issue stalled; tickets0/1/2 on acceptance; attached poll pending/OK/ERR/future; islandless stub poll; disabled refusal; negative oracle. `ai-enq-ready-20260928-r6`: `PASS ENQ_READY results=15 held=12`, strict lint clean after the accumulator read request moved to its own process; includes MMA->MVACC->RELACC round trip. `ai-enq-retired-20260928-r1`: results=18 with the sideband retired watermark (behind-head pending/complete, above-watermark pending). Not CVXIF/SoC integration evidence. |
| `ai-queued-runtime-emulator` | Rust unit tests | `ai-tensor-rt/src/mmio.rs` (3), `g6q-vm/src/device.rs` (2), `g6q-diag/src/ai_cfg.rs` parse | SoftIsland/B3 model the published command window: absence, receipts, credits, lock, own-ticket identity, held dispatch, unsourced CAP word as tracked gap. Not guest-QEMU or RTL evidence. |
| `ai-queued-host-protocol` | Python register-protocol tests | `test_qemu_uio_backend.py::TestQueuedMmio` | Seven cases pin capability refusal, explicit receipts, full retry, no accepted-ticket reuse, timeout/foreign-head ownership and ambiguous submit recovery. Package lockstep checks47 C/Python/Rust macros. Fake MMIO is not guest-QEMU or RTL performance evidence. |
| `ai-matrix-directed` | directed (optional) | `verif/regress/ai-matrix-directed.sh` + `testlist_ai_matrix.yaml` | Custom `Xg6lcai` contract files + island I3-lite CAP/DramClass; F12 tiling smoke present. CLI: `test --ai` |
| `ai-matrix-veri` | directed (optional) | `verif/regress/ai-matrix-veri.sh` + `testlist_ai_matrix.yaml` | Custom `Xg6lcai` Variane HARD GEMM/CAP/PMU; I3-lite 8 GB/s; F12 `ai_gemm_tile_2x2_smoke` |
| `ai-s4-mshr-xbar` | directed (optional, remote) | `verif/regress/remote/s4-mshr-xbar.sh` + `ai_s4_mshr_xbar_smoke.S` | I3 S4 testharness_proxy xbar×8 MSHR×MaxAROut. CLI: `test --ai-remote`. S4 parks hart 1: **`ai-dt` 2620 cy**, `ai-d1` 4246, `ai-d2` 4520, `ai-d4` 4553, `ai-d8` 4582. CLASS1 first-pass {1,2,4,8} 5363/5758/5762/5821 (two-hart). **Variane evidence** |
| `ai-dual-core-stripe` | directed (optional, remote) | `verif/regress/remote/ai-dual-core-stripe.sh` + `ai_dual_core_stripe_smoke.S` | S3 `NrCores=2` on striped CLASS1 slave (CAP 0x38 N>=2, consecutive 64 B lines, S5 `0x70`/`0x74`). Default `ai-d2`. **PASS 830/900/582 cy** on `ai-d2`/`ai-d8`/`ai-sc{2,4,8}`. Not OpenSBI. **Variane evidence** |
| `ai-nch-occupancy` | directed (optional, remote) | `verif/regress/remote/ai-nch-occupancy.sh` + `ai_nch_occupancy_smoke.S` | S5 all-N occupancy: CAP `0x38` N, `sd` cookie+i at LINE+i*64, CAP `0x70+4*i` nonzero for i<N. Hart 1 parks. Default `ai-d8`. **PASS 1328/889 cy** on `ai-d8`/`ai-sc8`. Not OpenSBI. **Variane evidence** |
| `ai-class1-amo-lrsc` | directed (optional, remote) | `verif/regress/remote/ai-class1-amo-lrsc.sh` + `ai_class1_amo_lrsc_smoke.S` | S4 exclusive `amoadd.d` + `lr.d`/`sc.d`. **PASS `ai-dt` 552** / CLASS1 **`ai-d1` 781** / **`ai-d2` 945** / **`ai-d4` 941** / **`ai-d8` 941 cy** / class-0 stripe **`ai-sc2` 620** / **`ai-sc4` 620 cy**. Isolated lrsc **130 cy**; wrap-stack **104 cy**. Not OpenSBI. **Variane evidence** |
| `ai-dual-core-excl` | directed (optional, remote) | `verif/regress/remote/ai-dual-core-excl.sh` + `ai_dual_core_excl_smoke.S` | NrCores=2 exclusive snoop: hart 1 store kills hart 0 `sc.d`. **PASS `ai-dt` 16667 cy** / CLASS1 **`ai-d1` 17137** / **`ai-d2` 17137** / **`ai-d4` 17163** / **`ai-d8` 17187 cy** / class-0 stripe **`ai-sc2` 16686** / **`ai-sc4` 16686 cy**. Not OpenSBI. **Variane evidence** |
| `ai-dual-core-lrsc-disjoint` | directed (optional, remote) | `verif/regress/remote/ai-dual-core-lrsc-disjoint.sh` + `ai_dual_core_lrsc_disjoint_smoke.S` | NrCores=2, **two different** reservation addresses, interleaved LR/SC: hart 0 `sc.d A` must succeed although hart 1 reserved B inside its window. The case `ai-dual-core-excl` structurally cannot see (one line in play ⇒ a single global reservation passes it). `tohost=9` **is** the single-reservation defect (AI-X1). Gates any multi-hart claim on a `G6LC_AI_EXCL_MULTI` build. **PASS `ai-dt` 16602 cy / `ai-sc2` 16617 cy** (class-0 stripe N=2, i.e. the demux path with `DRAM_EXCL_AW=8`). Oracle proven by negative control: the same ELF on a `+define+G6LC_AI_LRSC_SINGLE_RES` netlist (`NRes=1`, verlib `work-ver-ai-1res`) **FAILS `tohost=9` 16580 cy**, so this gate is not a vacuous pass. **Variane evidence** |
| `ai-numfmt-grant` | directed (optional, remote) | `verif/regress/remote/ai-numfmt-grant.sh` + `ai_numfmt_grant_smoke.S` | AI-X2 grant enforcement: descriptor `flags.numfmt` outside `CAP_OFF_DTYPE_MASK` must complete `ST_BAD_FMT`, never be demoted to INT8. Four steps, two-sided so the oracle is intrinsic: `AI_FMT_INT`→`ST_OK` (must not over-reject; `flags==0` is what every pre-`numfmt` image writes), `AI_FMT_BF16`→`ST_BAD_FMT`, `AI_FMT_FP32`→`ST_BAD_FMT`, then `AI_FMT_INT`→`ST_OK` (refusal not sticky). **PASS `ai-dt` 1310 cy / `ai-sc2` 1316 cy.** Oracle proven in **both** directions, so it cannot pass vacuously: on `+define+G6LC_AI_TB_OVERGRANT` (grant mask raised to INT8+BF16, a format the PE cannot execute; verlib `work-ver-ai-overgrant`) the same ELF **FAILS `tohost=5` 1109 cy** = "BF16 was not refused". Note this evidence is descriptor traffic, so it does **not** depend on SV assertions — which are dead in this flow, see AI-X5. Unlike `ai_island_mmio_smoke` it does **not** soft-pass on a trap (`tohost=13`), because a bus error would otherwise report SUCCESS having exercised nothing. Uses `OP_LAYOUT`, so no GEMM datapath and not a throughput number. **Variane evidence** |
| `ai-gemm-shape` (F1/AI-X8/X9/X10) | directed (optional, remote) | `verif/regress/remote/ai-gemm-asym.sh <test>` (one runner, test name as `$1`) + `ai_gemm_s4_smoke.S`, `ai_gemm_s4_oddk_smoke.S`, `ai_gemm_s8_{asym,astraddle,oddn,n1,m1n3}_smoke.S` | **The non-power-of-two suite.** Every AI GEMM fixture before this was a power of two in all dims, and that one property hid three defects: an odd-`n` C-store corruption (AI-X8), a multi-channel beat-straddle corruption (AI-X10), and the fact that the suite could not distinguish row-major from k-major B at all (AI-X9). Per-check exit codes (`3`=status, `5`=trap, `7`=ticket, `9+2e`=`C[e]`, `31`=timeout) localise a failure without a waveform. Each fixture is built so the wrong behaviour cannot coincide with the golden: `asym` gives `C[0][0]`=91 not 301 under the wrong layout; `s4_oddk` gives 47 not 5 if the pad nibble is not masked; `s4` puts operands on the INT4 endpoints (−8, 7) with `−8×−8=+64` and 3 of 4 C values negative; `astraddle` is the acquittal control that pads `ldb` so only A straddles. **PASS `ai-dt`**: s4 1230, s4_oddk 1230, asym 1375, oddn 1369, n1 1154, m1n3 1218, astraddle 1377 cy. **PASS `ai-sc2`**: s4 1146, s4_oddk 1146, asym 1276, oddn 1227, astraddle 1290 cy. **PASS `ai-d8`** (8-channel class-1 LiteDRAM, the widest `SplitArId` config): smoke 1738, asym 2092, astraddle 2093, oddn 1968, s4 1716, s4_oddk 1716, 4x4 2587, n1 1547 cy. Oracles proven non-vacuous by their own history — `oddn` failed `tohost=13` before AI-X8, and `asym` failed `tohost=13` on `ai-sc2` before AI-X10 while passing on `ai-dt`. **Variane evidence** |
| `ai-gemm-64x64` (format A/B) | directed (optional, remote) | `ai_gemm_s8_64x64_smoke.S` + `ai_gemm_s4_64x64_smoke.S` via the same runner | Byte-identical descriptors except `flags.numfmt`, same all-ones operands, same golden `C=64` over all 4096 elements, so the cycle delta is attributable to the format alone. **INT8 93,194 cy / INT4 93,177 cy — a 17-cycle, 0.02% difference.** Recorded as a *negative* result: INT4 buys ~nothing here because the MAC cost is identical at `k=64 ≤ PeLanes`, the load is AR-latency-bound rather than byte-bound at `MaxAROut=2`, and the wall clock is dominated by boot/poll/check. This is the evidence that §2's "INT4 = 2×" is a DRAM-bandwidth-regime claim and **must not** be quoted as a throughput number for these fixtures. 0 assertions. **Variane evidence** |
| `ai-gemm-fmt-pmu` | directed (optional, remote) | `ai_gemm_fmt_pmu_smoke.S` | Sharper INT4-vs-INT8 oracle: runs both formats in one ELF, reads the island's own per-job counter `AI_PMU_CY` (0x188) after each, and passes only if INT4 used **strictly fewer island cycles**. Self-contained (no hardcoded golden, cannot rot) and non-vacuous (equal times FAIL). Needs `S4_TIME_OUT=3000000` — the two 4096-word C clear/check loops, not the GEMMs, exceed the default 500k budget. Also documents that `AI_DONE` (0x10C) is **write-1-to-claim** (pops the CPL FIFO head), which any multi-job ELF must do or the second job hangs. **PASS `ai-dt` 50,953 cy** after in-lining the helper functions (removed `jal`/`ret`): the `jal`/`ret` form hung, the identical logic in-line completed, so this is recorded as a test/contract workaround, not an RTL second-doorbell bug. The 32×32 fixture keeps the `S4_TIME_OUT=100000` budget; the 64×64 twin still needs 3 M cycles. The `AI_PMU_CY` counter showed INT4 strictly faster than INT8, confirming the cycle-count oracle. `ai_gemm_two_s8_smoke.S` was similarly in-lined and also **PASSes `ai-dt` 50,948 cy**. Temporary diagnostic fixtures (`ai_gemm_s8_32x32_t51*`, `ai_gemm_two_s8_probe*`, `ai_gemm_two_s8_inline.S`, `ai_gemm_two_s8_nofn.S`) were removed after disambiguation.** |
| `ai-dram-atomics` | directed (optional) | `verif/regress/ai-dram-atomics.sh` → pulp wrap + `g6lc_axi_lrsc` + `g6lc_axi_atomics_wrap` | Cookie pulp = 1 write. S4 lrsc eight AR/AW + LR/SC. Wrap (AMO+cut+lrsc) eight AR/AW **50 cy**. CLI: `test --ai`. **STALE — cannot build on the pinned remote Verilator 5.008.** `#0` procedural delays are rejected (`%Error-ZERODLY: #0 delays do not schedule process resumption in the Inactive region`): 15 occurrences in `tb_g6lc_axi_lrsc.sv`, 5 in `tb_g6lc_ai_atomics_aw.sv`, 19 in `tb_g6lc_ai_litedram_wrap.sv`, all pre-existing. The cycle counts above must therefore have come from a different Verilator; they are not reproducible on the proxy. Fix is to replace the `#0` settle points, then re-measure — until then the *unit* TBs are unavailable and the harness-level gates (`ai-dual-core-excl`, `ai-dual-core-lrsc-disjoint`) are the only citable exclusive-monitor evidence |
| `ai-litedram-wrap` | directed (optional) | `verif/regress/ai-litedram-wrap.sh` → `tb_g6lc_ai_litedram_wrap` | Class-1 AXI→native wrap **NrArSlots/NrAwSlots=8** (1445 cy, 9th AR/AW backpressure, L1 16 B, WRAP SLVERR, AXI held until init_done). CLI: `test --ai --ai-dram 1` |
| `ai-dram-channels` | directed (optional) | `verif/regress/ai-dram-channels.sh` → `tb_g6lc_ai_dram_channels` | Class-1 LiteDRAM DramChannels N=1/2/4/8. CLI: `test --ai --channels 4 --ai-dram 1`. Honors `AI_ISLAND_DRAM_CHANNELS` |
| `ai-dram-stripe` | directed (optional) | `verif/regress/ai-dram-stripe.sh` → stripe helper + `tb_g6lc_ai_gemm_backend` | Class-0 SRAM stripe (cores+L2+island). CLI: `test --ai --channels 4` |
| `ai-dram-timing` | directed (optional) | `verif/regress/ai-dram-timing.sh` → `tb_g6lc_ai_dram_timing` | Class-0 Cas=14 page timing. CLI: `test --ai --ai-ghz 1.25` / `--from-timing`. Not STA |
| `ai-qemu-linux` | linux (optional, higher-level) | `verif/regress/ai-qemu-linux.sh` + `g6lc_qemu/tools/g6q.py` | g6lc_qemu doctor/bridge for `g6lc64_ai`. CLI: `test --ai-qemu` / `g6q --ai`. **Not Variane** |
| `diag run ai` | diagnostic (opt-in compartment) | `config.diagnostics` compartment `ai` | Paths for island/DRAM/tensor/QEMU; optional `g6lc64_ai` lint (like `diag run ooo`) |
| `ara-vector-cosim` | directed (optional) | `verif/regress/ara-vector-cosim.sh` + `software/vector/` | §7: OpenSBI VRF + Linux ISA_V contract; soft skip/misa cosim; live lmul opt |
| `timings-sta-handoff` | directed (optional) | `timings-sta-handoff.sh` | Host S0: timings package → review-only OpenSTA `seeds.sdc` + FO4 CSV + correlate scaffold (`architecture/build-platform-opensta-from-timing.md`) |
| `verify --formal` (not a suite) | formal | `core/ooo/formal/{cva6_ooo_freelist,cva6_ooo_rob,cva6_ooo_cancel,cva6_ooo_rename}.sby` via `verify.formalTasks` | U5: live freelist + ROB occupancy (slang BMC) + rename free/busy/bypass + cancel-mask policy model |
| `spec-deep-path` | directed (optional) | `spec-deep-path.{sh,ps1}` | FSE path/artifact gate + lint `cv64a6_spec_deep` / `cv64a6_ooo` |
| `spec-deep-tests` | directed (optional) | `testlist_spec_deep.yaml` + `spec-deep-tests.{sh,ps1}` | FSE S6: mispredict/STQ/fence + single-hart RVWMO/A litmus (`cv64a6_spec_deep`) |
| `server-math-tests` | directed (optional) | `testlist_server_math.yaml` | U10 C-light: misa B/H, cbo.zero, scalar memcpy (`cv64a6_server_math`) |
| `kvm-h-tests` | directed (optional) | `testlist_kvm_h.yaml` | H hfence + dual VS ecall + Sstc litmus (KVM-oriented) |
| `kvm-h-spike` | directed (optional, Spike+RTL green) | `verif/regress/kvm-h-spike.sh` + `kvm_h/*` + Variane | H-edge: hedeleg WARL, VT*→22, MPV, dual VS ecall (3/3 Spike+RTL) |
| `stability-regress` | directed (optional, composed) | `verif/regress/stability-regress.sh` + `AGENTS-regress-scripts.md` | §4 residual battery: H-edge Spike + mc-spo-spike + mini compile (`STABILITY_PROFILE`) |
| `dual-iss-regress` | directed (optional, dual-ISS) | `verif/regress/dual-iss-regress.sh` | Same ELF Spike+Variane tohost golden (mini_tohost/jumps; optional H-edge); not Zacas golden |
| `stream8-smoke` | directed (optional) | `stream8-smoke.sh` + `testlist_stream8.yaml` | stream8 package + live mini; full CRT via `mc-spo-veri` 9/9 |
| `kvm-h-veri` | directed (optional) | `kvm-h-veri.sh` | H-edge Variane 3/3 (prefers `work-ver-stream8`) |
| `dual-hart-ci` | directed (optional) | `dual-hart-ci.sh` | SMT2/NrHarts=2 artifact + checklist |
| `soft-ladder-di` | directed (optional residual) | `soft-ladder-di-regress.sh` + `verif/tests/custom/multicore/mini_*.{S,c}` | Soft-ladder **P1**: bare DI B1 minis (AMO/LRSC/CSR/c.mv; FDT shape + **`mini_fdt_a0_is_fdt`** P0–P11 / P9e / P3 `0x2a`–`0x3a` / P4 `0x3b`–`0x3e` / isolated P4 / P6 `0x40`–`0x6a` / G1am `0x69` / G1as/G1at/G1ax/G1bb/G1bd HOLD-FAIL / G1au–G1bf keep; sibling class **`mini_sib_cjalr`** P0–P3 752/766/7ba / `CONTRACT.md`; S1 **`mini_wt_delay_ld`** delayed same-PA PASS; S1 trampoline **`mini_fdt_nt_osbi_h0`** pin @10869; **`mini_fdt_nt_osbi_tight`** s3 at low VA (0 hang / 1–3 PASS / 4 hang / 5 s3); late L1 write after ACK still s3 (pending hung n3) — reverted; check-hit `wr_req` PASSed tight but hung h0/nl — reverted; keep-all-ACK'd wbuffer PASSed tight but hung h0 — reverted; last-ACK keep s3/sw hang — reverted; cap-5 clean-held s3 (prologue) — reverted; keep-all stock `empty_o` still hung h0 — reverted; cap-7 tight PASS/h0 hang, cap-6 sw hang — reverted; overlay-if-wbuffer-empty still s3 @11033 — reverted; hold-grant update s3 @10633 — reverted; **`mini_fdt_nt_osbi_bochk`** s3 dead at `jal by_offset`; stock-`namelen.bin` fence/truncate hang — no peel; **nackinv kept** (denied wr_ack invals hit way) + namelen/by_offset `addi sp` prologues: **h0/tight/nt-osbi PASS**; **`mini_stq_alias_jal` PASS @986** hart1 WFI park; S1 hold ecall **`mini_ecall_list_{init,one,walk}` PASS** @371/401/527 after `la`s retire before `sd`; **`mini_ecall_list_void` PASS @406** with VOID-keep `0x80040xxx`, was fail7). **Proxy B-harness 2026-08-31:** `work-ver-smt2-fw64-B` rebuild clean; `testharness_proxy.py di --flavour B` converted to **consecutive single-worker** mode with a `_no_overlap_guard` (pkill stale + pgrep live check) so multiple proxy invocations cannot start overlapping `Variane_testharness` or `soft-ladder` runs. **Oracle controls (H3, 2026-08-31):** the suite now runs `mini_must_pass` (writes `tohost=1`) and `mini_must_fail` (writes `tohost=3`) as a **preflight**, in both `soft-ladder-di-regress.sh` and `testharness_proxy.py di` (skip with `--no-oracle-check`). If the positive control does not pass or the negative control does not fail, the run aborts before any suite test, because a pass criterion satisfiable by *absence* makes every verdict void. They are controls, not suite members, and never enter the summary. This is the direct repayment for the classifier defect: `*** SUCCESS *** (tohost = 0)` (a timeout) had been read as PASS, so **every DI count recorded before 2026-08-31 was measured under a superseded verdict and must be re-measured or annotated before it is cited** — including the "16/16 PASS after `En.order`" and "12/16 flaky" claims and the per-mini tables in `linux-boot-scale.md` §5. Corrected classifier requires `tohost = 1`; corrected full-suite result is **0/16**, with `mini_fdt_lenp_sw` the only test reaching its own `fail:` path and the rest timing out at `tohost=0`. Prefers `work-ver-smt2-slfix` for hold/cookie. Map: `architecture/multi-threading/soft-ladder/README.md` · `COMPLETION.md` · `CONTRACT.md` · `linux-boot-scale.md` |
| `soft-ladder-osbi` | directed (optional residual) | `soft-ladder-opensbi-soak.sh` + oracle `software/smt2-linux/soft-ladder/` | Soft-ladder **P3**: OpenSBI DI cookie soak; **SUCCESS=`51b1babe` only** (not tohost). `PEEL_*` bisect; soft getprop may hold. 2026-08-31 (post I$ active-region + FDT-compensation commit filter): B-harness `work-ver-smt2-fw64-B` still `CLASSIFY=FAIL`, but the bootrom now completes (`s0=0x80000000`, `npc0=0x80000000`). OpenSBI now runs until `mepc0=0x8000a9a8`, `mcause0=0x2`, `mtval0=0x693af0f`, `wfi0=1`, not the earlier `_hang` at 0x1004c. `work-ver-smt2-slfix` and `work-ver-smt2-fw64-legacy` show similar post-bootrom illegal-trap signatures, so the residual is not B-frontend specific. |
| `verify --formal` (fetch) | formal (default) | `core/fetch_B/formal/g6lc_fetch_{align,order,redirect}.sby` | **L2 rung — 3/3 PASS by k-induction (2026-08-31); full gate 7/7 with `core/ooo`.** Provision with `tools install formal` (Yosys >= v0.67, integrated slang; WSL on Windows). Oracle checked in both directions: injecting one false property fails the gate 1/7. Engines are raced (`abc pdr` + `smtbmc z3`) — the packet-order proof is 0.27s under pdr and does not converge in 240s under z3. Bounded proofs over the pure functions of `g6lc_fetch_pkg`: I3/I5 leftover completion + drop (`align`, prove d=4), I2/I7 packet prefix/whole-packet (`order`), I8 redirect total order incl. "SMT restore never outranks a trap" (`redirect`). Self-contained — `config_pkg` + `g6lc_fetch_pkg` + props, no core elaboration, mirroring `core/ooo/formal/`. Replaces the soak route to `I4ad`/`I4ae`/`I4az`/`I4y`/`I12` (five families, previously three soaks and a HOLD-FAIL regression) with seconds-scale counterexamples. Path gate `diag-fetch-formal-paths` |
| `diag-isa-red-lines` | diagnostic (default, `core`) | `build-platform` `source-scan` over `core/**` | **H6 veto as code.** `firmware-boot-principles.md` §E five classes: commit value filter, cancelled writeback, forward-by-value, resolve-by-PMA, squash exemption list. Un-waived hit fails; recorded pre-existing debt (`core/smt_legacy/`, `core/scoreboard.sv`, `core/issue_read_operands.sv` under `ifndef G6LC_FETCH_B`) is warned + counted as the H7 ledger. Detector self-tested against a temporary all-five-violations fixture: 5/5 fired with correct line numbers, then 0 with it removed |
| `diag-fw-accommodation` | diagnostic (default, `core`) | `build-platform` `source-scan` over `corev_apu/bootrom/**`, `software/smt2-linux/**` | **H6 corollary.** Fails when a firmware/bootrom comment names an RTL mechanism — the cheapest red-line detector in the repo, because it catches "the firmware can just avoid it" at the commit that introduces it. Caught and reverted the bootrom `li s0,1` → `addi s0,x0,1` edit and the `nop`/`fence` pipeline-drain padding |
| `smt2-ai-tensor-track` | directed (optional residual) | `smt2-ai-tensor-track.sh` | **SMT2×ai-tensor staged track** (default **fast**). Profiles: `di`/`hold`/`peel`/`dual`/`tensor`/`mt-soft`/`hard`/`full`. Map: `architecture/multi-threading/smt2-ai-tensor-linux.md` |
| `g6q-vm island GEMM` | package unit (`g6lc_qemu`) | `crates/g6q-vm/src/{gemm,numfmt,exec}.rs` + `crates/g6q-cli/src/tensor_eval.rs` | **Q6 functional island.** Model-driven B3 descriptor-v2/k-major GEMM with native INT8/INT4 and software FP formats, canonical FP32 NaNs and strict grant/SP24 checks; live mask 3 still permits only INT8/INT4. Tests pin tile bounds, operand faults, invalid C/completion destinations, device overlays, sticky completion errors and no double completion. MMIO end-to-end `a_guest_can_drive_a_gemm_entirely_through_the_published_mmio_window` covers CTL → doorbell → C/status → completion → DONE claim. `python tools/g6q.py check`: 607 workspace tests (170 VM + 1 ignored), independence/fmt/clippy PASS. Native interop is separately exercised by `ai-native-eval`; **not Variane or floating GEMM hardware evidence** |
| `ai-tensor qemu-uio` | package unit (`ai-tensor`) | `python/tests/test_qemu_uio_backend.py` + `python/ai_tensor/qemu_uio.py` | **In-guest UIO protocol, 22 tests.** Drives a register-accurate fake island: CAP discovery (one binary reads a 16- and a 256-tile part differently), AI-3 region programmed *before* the doorbell, descriptor latched *before* the doorbell, **DONE claimed before the PLIC is completed** (level re-arm), completion word naming ticket+status, PMU sticky read, host tiling beyond AccTile (F12), and the refusals — oversize shape, undersized DMA window, disabled island, absent queue, `virt://` path, missing `AI_TENSOR_DMA_BASE`. Run: `PYTHONPATH=python python python/tests/test_qemu_uio_backend.py` |
| `smt-linux-boot-path` | directed (optional) | `smt-linux-boot-path.{sh,ps1}` | DTS vs sparse linux-dts + CLINT/PLIC per-hart gate (no full Linux image) |
| `smt-linux-rootfs` | linux (optional) | `smt-linux-rootfs.{sh,ps1}` + `testlist_smt_linux.yaml` + `software/smt2-linux/` | SMT OpenSBI R3a auto-build when toolchain present; sim if `CVA6_LINUX_PAYLOAD` / `fw_payload.elf` |
| `r3b-linux-image` | linux (optional) | `verif/regress/r3b-linux-image.sh` + `fetch-linux-image-hint.sh` | R3b: contract + soft-skip without Image; optional OpenSBI rebuild with LINUX_IMAGE |
| `iti` / `instr-tracing` | directed | ITI / trace directed | trace/observability (not ISA-normative) |
| `debug` | directed | debug-module test | Debug spec (external), triggers |
| `interrupt` | uvm | `testlist_interrupt.yaml` | Part II traps/interrupts, CLINT/PLIC delivery |
| `custom/sstc_h` | directed | `testlist_custom.yaml` → `vstimecmp_htimedelta` | Sstc×H U9.0–9.2: htimedelta, vstimecmp, VSTIP mip/hip, VS mret + stimecmp alias + ecall |
| `csr-embedded` | uvm | `testlist_csr_embedded.yaml` | Part II CSRs on embedded cv32a65x |
| `pmp` | uvm | `testlist_pmp-cv32a65x.yaml` | Part II 3.7 PMP (+ 6.3 Smepmp) |
| `hwconfig` | uvm | `testlist_hwconfig.yaml` | config/parameterization legality (`check_cfg` surface) |
| `cvxif` | uvm | `testlist_cvxif.yaml` | CVXIF coprocessor interface (microarch seam) |
| `smoke-gen` / `generated` | generated | riscv-dv generated | randomized base+ext stress; RVWMO/ordering breadth |
| `generated-xif` | generated | riscv-dv + CVXIF | randomized CVXIF stress |
| `pk-tests` | pk | proxy-kernel tests | S/U-mode + syscall path (Part II supervisor) |
| `dhrystone` / `dhrystone-smoke` / `coremark` / `benchmark` | benchmark | perf workloads | performance (not conformance) |
| `linux` | linux | Linux boot | full-system: paging, traps, CSRs, atomics end-to-end |
| (`testlist_isacov.yaml`) | (coverage) | functional coverage groups | ISA functional-coverage collection across suites |

---

### Recorded AI continuation evidence (2026-09-05; scoped, not fresh full-SoC)

- Native interop/replay: `build-platform/workspace/build/ai-native-eval-20260905T025618Z-5ab2c5772ab6/summary.json`
  is PASS. Replay sums are **future-array scheduling-model cycles**, not the
  scalar primitive's II or hardware MAC/s: live 14,588→9,420; software-fixture
  SRAM128 72,134→52,056 and SRAM512 59,846→45,912.
- Descriptor helpers + engine: `remote-runs/ai-desc-formats-20260905T035017Z-4ab85668b5b1/output/desc-formats-results-uhunc1qk/results.json`
  is PASS with the row's 3,072/1,024/1,024 checks and 4 starts. It does not execute
  a full GEMM array or SoC.
- Scalar simulation: `remote-runs/ai-fp-mac-20260905T023802Z-b1e25ff177c5/output/fp-mac-results-gj7ojrwu/results.json`
  records all four pipeline variants and the vendor lint baseline/negative
  controls. Separate local generic synthesis reports 8,234 cells / 428 sequential,
  zero latches and zero cells disabled; formal has 17 widening properties and
  8 control assertions (12-step control bound, not induction or full FP proof).
  See `architecture/ai-matrix/numeric-formats-datapath.md` for the per-run ladder.
- Package checks: full `g6q.py check` is PASS as recorded above; full `ait.py test`
  passes external cosim ping/job, 5 ABI + 10 IR + 48 RT tests, Python unittest
  Ran 16 (1 NumPy skip), 22 QEMU UIO tests and torch smoke. Build-platform
  typecheck and 13 focused tests pass; the two moved-core-type branding failures
  and prior full-core synthesis blockers remain open.

## Spec chapter → suites (reverse index)

| Spec chapter / feature | Suites that exercise it |
|---|---|
| MC8 trace tooling (non-ISA) | Trace DB (standalone); no ISA coverage change |
| Part I base RV32I / RV64I | `riscv-tests`, `riscv-arch-test`, `riscv-compliance`, `smoke-*`, `generated` |
| M (mul/div) | `riscv-tests` (`*um*`), `riscv-arch-test`, `generated` |
| A / Zalrsc (atomics, LR/SC) | `riscv-tests` (`*ua*`), `riscv-arch-test`, `linux`, **`soft-ladder-di`** (DI AMO/LRSC minis under smt2) |
| OpenSBI / FDT residual (DI) | **`soft-ladder-osbi`** (cookie), `soft-ladder-di` (FDT minis + `mini_must_pass`/`mini_must_fail` oracle controls), `smt-linux-*` (full stack) |
| Fetch invariants I2/I3/I5/I7/I8/I10/I12 + R1 | **`verify --formal`** `core/fetch_B/formal/*.sby` (bounded, exhaustive in envelope) — not `soft-ladder-di`, which can only sample them |
| Fetch geometry / configurability (SPEC §1, §F) | **`g6lc_fetch_geo.sby`** — 6-point sweep FW 32/64/128/256 × RVC on/off. Raising a width is a re-run in seconds, not a package re-soak |
| SMT fetch contracts (R1 provenance, I8 commit-hart, I10 switch progress) | **`g6lc_fetch_smt.sby`** — `en_restore`/`en_smt` free, so T=1 and T>1 are proven together |
| ISA red lines (§E) | **`diag-isa-red-lines`** + **`diag-fw-accommodation`** (mechanical; prose alone did not hold them) |
| Combinational loops (AGENTS.md §0.1) | **`diag-smt2-comb-loops`** (optional) — re-enables `UNOPTFLAT`, which `verify.lintArgs` waives project-wide. Currently **11 reports, 8 in `core/fetch_B`** (incl. `frontend.sv:153 fetch_address`, `g6lc_fetch_pkg.sv:167 kill_s2`). Not ratcheted: it is a report, and the rule is do not add a loop on top of it. Independently corroborated by yosys refusing to build an SMT model of `frontend.sv` |
| Formal gate (all planes) | **`verify --formal`** — 10 tasks, or `--formal-remote` for the builder (~11 s on 12 cores). **Any proof that reaches into a DUT must use `read_slang`:** `read -formal` silently invents dangling wires for `dut.<sig>` and reports PASS on assertions that touch nothing (found in `g6lc_ooo_{freelist,rename}`, both fixed) |
| Hart topology / `plat_hc` (R11, I25) | **`dts_to_dtb.py --check-all-harts`** (build-time DTS ↔ config pairing) + `check_cfg` product assert. Not a soak: `platform.hart_count` is a compile-time-decidable property of the DTS |
| Zacas AMOCAS.W/D/Q (I §5.9) | `mc-mini-veri` + **`zacas-policy`** (hard RTL W/D/Q + odd illegal), `mc-stream-tests` / `mc-spo-soak` / `mc-spo-spike` (directed/ISS), `mc-spo-veri` (CRT residual) |
| F / D (floating point) | `riscv-tests` (`*uf*`/`*ud*`), `riscv-arch-test` (rv64 targets) |
| C (compressed) | `riscv-tests` (`*uc*`), `riscv-arch-test`, `smoke-*` |
| Zicsr + Part II ch2 CSRs | `csr-access`, `csr-embedded`, `hwconfig` |
| L1 D$ write-through coherence (SL-W microarch) | `mini_fdt_next_tag_lbu` (PASS), `mini_fdt_lenp_sw` (PASS), `mini_csr_pmp_probe` (PASS), `mini_amoadd_w_spin` (PASS), `mini_csr_expected_trap` (PASS), `mini_dual_cmv_s3` (PASS); `mini_stq_flush_fwd` (FAIL exit-code) and several FDT/stq tests timeout/exit. Also `mini_wt_delay_ld`, `mini_fdt_nt_osbi_tight`, `mini_fdt_nt_osbi_h0`, **`soft-ladder-di`** gate 6 with `VoidKeepEn=0` + `WtDcacheFixupDepth>0`; PMU group 5 counters |
| Zifencei / fences (4.1) | `riscv-tests` (`fence_i`), `riscv-arch-test`, `spec-deep-tests` (`spec_fence_drain`) |
| RVWMO memory model (3.1) | `generated` (riscv-dv breadth); **`spec-deep-tests`** single-hart subset (`spec_rvwmo_litmus`) — multi-hart litmus still a gap |
| PMA regions (II-3.6) | `mmu-sv32`, `pmp` (indirect), `linux` |
| PMP (II-3.7) + Smepmp (6.3) | `pmp` |
| Sv32 (II-4.3) | `mmu-sv32` |
| Sv39 (II-4.4) | `riscv-tests` `-v` on `cv64a6_imafdc_sv39`, `linux` |
| Traps / interrupts (II ch3) | `interrupt`, `linux` |
| Supervisor / U-mode (II ch4) | `pk-tests`, `linux` |
| Bitmanip Zb* (I ch8) | `riscv-arch-test` (when `RVB`), `cv*-tests` |
| Vector V / RVV (I ch9) | `ara-vector-path` + `testlist_ara_vector.yaml` (attach/lint + directed; not full compliance cosim) |
| CVXIF coprocessor seam | `cvxif`, `generated-xif` (mutex with RVV accelerator path) |
| AI workload policy codec (microarchitecture, no normative chapter) | `ai-policy-codec` + `ai-island-dma` + `ai-island-policy-walk` + `ai-native-eval --replay-policy`; standalone control/native-trace replay and first safe GEMM consumer (`prefetch_depth` -> `ar_max_i`); modeled scheduling gains only, no production consumer or measured MAC/s; `g6lc_ai_island_top` elaborates with observable PMU and a live `EnableDmaFetch=1` smoke now checks the words at runtime |
| AI scalar floating arithmetic (not ISA F/D conformance) | `ai-fp-mac`; exact widening, serial RNE multiply/add, flags and handshake/cancellation; local synth/formal are separate scoped gates, no floating GEMM integration |
| AI descriptor-v2 native modes / software interop | `ai-desc-formats` (actual RTL engine legality and effective INT4 handoff); `ai-native-eval`, `g6q-vm island GEMM`, `ai-tensor qemu-uio` (software execution/safety only); live grant/PE masks remain 3 |
| Custom `Xg6lcai` island (CAP/GEMM/I3) | `ai-matrix-directed`, `ai-matrix-veri`, `ai-s4-mshr-xbar`, `ai-dual-core-stripe`, `ai-nch-occupancy`, `ai-class1-amo-lrsc`, `ai-litedram-wrap`, `ai-dram-channels`, `ai-dram-stripe`, `ai-dram-timing`, `ai-qemu-linux`, `diag run ai` (`test --ai` / `--ai-remote` / `--ai-qemu`) |
| Randomized / functional coverage | `generated`, `smoke-gen`, `testlist_isacov.yaml` |
| Full-system integration | `linux` (single-hart BBL), `smt-linux-rootfs` (SMT preflight + optional payload), `pk-tests` |

---

## Known coverage gaps (kept honest)

These spec areas are **not directly exercised** by a dedicated open-source suite here (they rely on
randomized `generated` breadth, a commercial UVM sim, or are `absent` in RTL so untested by design):

- **RVWMO multi-hart / remote ordering** — single-hart directed subset lives in `spec-deep-tests`
  (`spec_rvwmo_litmus.S`); multi-hart litmus and Ztso still absent. Broader ordering still relies on
  `generated` (riscv-dv) where a UVM/ISS path is available.
- **Hypervisor H, Sv48/Sv57, newer Ss*/Sm*/Sv* extensions** — no dedicated suite; add one when the RTL
  row in `AGENTS-specs-to-impl.md` moves off `absent`/`partial`.
- **CFI, Packed SIMD, Matrix, vector crypto (`zvk*`)** — `absent` in RTL, therefore untested by design.
- **Zacas (I §5.9)** — RTL **W/D/Q** config-gated via `RVZacas`; hard golden `mc-mini-veri` + `zacas-policy` (Spike never golden).
  Directed coverage: `testlist_mc_stream.yaml` (`zacas_*`, CAS lock, CF×stream) + suites
  `mc-stream-tests` / `mc-spo-soak` / `mc-spo-spike` (ISS; **not** hard CAS) /
  **`mc-mini-veri` (hard RTL golden)** / `mc-spo-veri` (CRT residual).
  Spike lacks zacas — never treat ISS skip as RTL pass. Sub-file:
  `agents/spec/riscv-spec-I-5.9-zacas.html`.
- **RVV / Vector (I ch9)** — RTL is **partial** (Ara attach live-lintable; purpose guide + DTS +
  directed `testlist_ara_vector.yaml` / suite `ara-vector-path`). Functional `v_memcpy_lmul`
  needs live Ara cosim; OpenSBI VRF save/restore + full RVV compliance / Spike cosim still open
  until `cva6.py` runs under that config. Sub-file: `agents/spec/riscv-spec-I-9-vector.html`.

When you close a gap, add/extend a `verif/tests/testlist_*.yaml`, register (or reuse) a suite in
`build-platform/src/config/defaults.ts`, and update the tables above + `AGENTS-specs-coverage.md`.

---

## Maintenance contract

When a test suite / testlist changes:
1. Update the forward and reverse rows here (suite id, backing list, spec area).
2. If the suite newly covers a previously-untested implemented chapter, update
   `AGENTS-specs-coverage.md` (it may move from *implemented* to *implemented & tested*).
3. Keep the suite catalog in `build-platform/src/config/defaults.ts` and this file in agreement
   (id, group, target, tools).

## T18–T20 directed witnesses (2026-10-06..09)

`tb_g6lc_bp_statcor` carries the per-slot aliasing scenario (fails on the window-base RTL at
every multi-slot geometry). `verif/tests/custom/ooo/ooo_wrongpath_replay.S`: cold always-taken
`beqz`, wrong path = late-address store + bypassing load + sentinel stores; exit 2 = a wrong-path
load's memory-order replay refetched the wrong path (fails pre-fix). `verif/tests/custom/multicore/
mc_lrsc_set_zombie.S`: eight `lr.d` on same-set lines then a miss to that set — the unfixed server
model wedges (exit 126, replay-table head on `dir_unavailable`), the fixed one passes (1,343) with
`[hpd-zombie] final zombie_dir_writes=0`. `mc_wrongpath_window.S` / `ooo_wrongpath_window.S`
(mispredict-kill shapes, incl. `-DWP_LOADS` withdrawals → `[hpd-phantom]` 4 on the mutant adapter,
0 fixed) and `mc_force_kill_miss.S` (DRAM latency > `SmtDrainForceCycles`, 513 forced kills of
granted misses, must pass). The canonical server strict boot runs through
`run_opensbi_source_review.py` (experimental target, 8 harts, 4 cores, tohost from the payload
ELF): PASS 38,988,173 cycles on the T20 tree.

## T21 witnesses (2026-10-10)

`verif/tb/core/tb_g6lc_rtl_review.sv` `tb_g6lc_review_ckpt` (REVIEW_RTL_CKPT, 7 scenarios, 6
negatives: `CKPT_OOO_ORDER` own-entry identity under out-of-order resolution, `CKPT_YOUNGER_DEAD`,
`CKPT_REUSE`, `CKPT_STALE_TAG`, `CKPT_CLEAR_RESTORE`, `CKPT_MISP_ALLOC`) and `tb_g6lc_review_ras`
(REVIEW_RTL_RAS, 6 scenarios, 5 negatives: shift-stack equivalence incl. `RAS_EMPTY_RA`, replace-top,
checkpoint restore after a wrong-path pop+push, own-effect re-pop / re-push, flush + full-stack
checkpoint). Integration witness `[ckpt] final core=N … pop_mismatch= restore_mismatch=
restore_dropped= pop_dead= refused= | resolves br/ret/jmp mispredicts br/ret/jmp` (cva6.sv
`gen_ckpt_trace`, `+ckpt_trace` for per-event lines): old design 26.6 % / 55.9 % mismatch on the
server boot core, T21 0 everywhere. Drained anchors byte-identical (int2_l3 18,357,056, smt2_ooo_int
10,472,823, smt2 12,391,556); `g6lc64_ooo` FP suite + probes Spike-exact (s11 −1.2 %).

## T21d witnesses (2026-10-10)

`tb_g6lc_bp_statcor` carries the tagged model (table-alias scenario: the alias owner never forces PC0,
PC0's training decays then takes the row over; coverage requires takeovers / decays / tag-miss lookups).
`tb_g6lc_review_ckptrand` (REVIEW_RTL_CKPTRAND) randomized checkpoint-buffer bench. `store_buffer.sv
ooo_no_younger_forward` was rewritten in T21e: the old form fired on a legal state (younger same-address
store resident while an older load forwards from an older one — `sbi_heap_init` on the server once the
base-table alias was gone); the new form asserts every forwarded byte has a visible (older) source. The
`[ooo-misp]` histogram (`+misp_stats`) and the `[win]` KILL→CMT timeline measure the recovery walk-out
(25-cycle resolve → target commit with ~36 entries in flight on the server).

## T21e witnesses (2026-10-11)

`tb_g6lc_review_tage` scenario 4 (`TAGE_COLUMN_UNALIGNED`) + scenarios 2/3 re-expressed on the column
contract (`REVIEW_RTL_TAGE`, 5 positives + 5 negatives); the positional RTL fails 2/3/4. Server P2
window BPCHAIN census (`t21/q-bpchain-t21e.py`) and the site table (`q-p2site-t21e.py`) are the
system-level readout; the RAS forensics script (`q-ras-forensics-t21e.py`) classifies mispredicted
returns from the `[win] RAS` probe.

## T23 witnesses (2026-10-12)

`tb_g6lc_review_tage` scenario 5 (`TAGE_BASE_HASH`, `REVIEW_RTL_TAGE`, now 6 positives + 6 negatives):
two branches that share the direct base-table row window and differ only above it (`0x1000` vs
`0x1020`) alias in the direct table and are kept apart by the `BPBaseHash` fold (third DUT instance
with `BPBaseHash 1`). `core/frontend/formal/g6lc_bp_ckpt.sby` (bmc 14 / cover 18): the prediction-time
checkpoint buffer's own-entry identity against an independent position model — a tag returns its own
ghist until its resolve, a restore from it or an older live entry, or a bank drop (C1); a reclaimed tag
reads dead until the slot is reallocated under a new epoch (C2); `empty_o`/`full_o`/allocation follow
the span (holes included) and allocation is all-or-nothing whenever the slots fit (C3); a restore
leaves exactly the older entries (C4); covers: full, wrap, a three-entry restore, a stale-tag pop,
`clear_restore_o`. NoCF return (2a): no new witness — the contract moved from "0 is never a target" to
the `is_ret` bit; `ras_empty_zero` stays as the RAS property; the 11 frozen probes, FP suite 22/22 and
`ooo_wrongpath_replay` are cycle-identical to T21i on `g6lc64_ooo`, the fetch leaves (5 IQ geometries,
restore pos/mut) pass. Harness: a cycle-budget exit now returns 120 (`g6lc_tb.cpp`), classified
`timeout`/`cycle-budget` by `run_opensbi_source_review.py` (unit test `source_outcome(120, …)`), and
the suite scripts that grep `SUCCESS` after `+max-cycles` anchor on `cycles$`.

## T23 directed `COH_FILTERED` programs (2026-10-12)

`verif/tests/custom/multicore/mc_multi_writer_line.S` (four cores plain-RMW their own dword of one
line, then `amoadd.d` one word; PASS on the T21i server model, negative arm fails),
`mc_cbo_contended.S` (three writers under a `cbo.clean`/`cbo.flush` loop from hart 0; PASS),
`mc_l3_evict_inclusion.S` (same-set churn one L2/L3 way apart, then a remote write to a line the
peer cached; **HANGS at 24+ lines with a live peer on the server, passes on `g6lc64_ooo_int2_l3`** —
T24), `mini_l2set_stride.S` (the single-hart arm of the same churn; PASS). Driver
`build-platform/workspace/build/n1d-remote/t21/coh-t23.sh` (`t17/directed.sh` route, hart masks
1111 / 0011 / 1001).

## T24 store age-order leaf (2026-10-12)

`verif/tb/core/run-iq-store-age.sh` → `tb_g6lc_iq_store_age.sv`: S1 an older not-ready store holds a younger ready store but not a younger ALU op; S2 the older store issues first once its tag arrives, the younger the cycle after; S3 a younger ready load is not held (that is the `st_unresolved` gate). Positive 10 checks, `+oracle_negative` must fail, `+define+G6LC_MUT_ST_NOAGE` must fail `IQ_ST_AGE`. The system-level witness is `mc_l3_evict_inclusion.S -DEVICT_LINES=24` on `g6lc64_ooo_server` (T24).

## APU Descriptor Layout Ordering (Non-ISA)

Binding-order independence and increasing-binding dynamic-offset assignment:
`test_vn_layout.py` covers permutations, dynamic arrays, high binding bits and
limits. `ue_cpos_dslcompat_1` now permutes equivalent bindings; the companion
`ue_cneg_layoutmix_1` changes descriptor count. Repository-built Verilator 5.008
vgtop passes 877 / 685 checks respectively. New frontend assertions check strict
emitted order and bounded scans. These are selected mechanism results, not CTS,
full dynamic-offset RTL coverage, formal proof or aggregate qualification.
See `architecture/uncore/apu-cts-development.md` for limitations and gate blockers.

## APU Immutable Sampler State (Non-ISA)

Vulkan 1.0 layout-supplied immutable state (retained in 1.4):
`ue_cpos_imm_texlod_1`, `ue_cpos_imm_copy_1`, `ue_cpos_imm_array_1`
cover combined descriptors with NULL sampler writes, an unwritten standalone
sampler array, array elements, and copies from a mutable source with a
different sampler. Explicit record-word checks precede shader consumption.
All three pass at fixed and randomized memory latency on repository-built
5.008 (1,459 / 1,399 / 1,715 checks). `run-apu-dev.sh --immutable [--jitter]`
selects this small cohort; full vgtop also registers it. Metadata bounds
assertions are enabled, not formally proved. Full CTS/lifetime/fault-injection
and aggregate qualification remain open. See
`architecture/uncore/apu-immutable-implementation.md`.

## APU Empty Layout And Bounded Dev Harness (Non-ISA)

`ue_cpos_emptylayout_1` creates an empty descriptor layout after a nonempty
one, allocates the empty set first, then fills an exact-capacity pool. It
detects inherited extent state; a frontend assertion also checks zero
sizing/dynamic metadata and the initial hash before empty-layout allocation.
The fixture generates and pinned 5.008 lint passes; new RTL execution and
formal proof remain pending. No prior probe pass covers this correction.

`apu-leaf --stages dev` uses small immutable/layout/baseline cohorts with
offline compiler provisioning from checksum-verified tools/verilator sources.
`run-apu-dev.sh --layout --check` checks presence without setup/build/run.
19 fake-tool harness tests, 38 scoped proxy/gate/closure tests and 23 model
tests pass; full proxy run has six unrelated failures recorded separately.
See `architecture/uncore/apu-dev-harness-implementation.md` for budgets/gates.

PGO/DMA follow-up: 23 scoped harness/policy tests, 31 model tests (including
eight DMA cases), and 38 proxy/gate tests pass. Pinned 5.008 compile-only stats
show three unrolled loops in the fixed compiler-training input. Nine sampled
golden artifacts regenerate byte-identically (emptylayout, immutable copy,
fragment array-copy). These are not remote RTL/CTS evidence. Compiler PGO
requires a completed, validated profile-use receipt, never just -O3 or lint
training. Details: `architecture/uncore/apu-pgo-dma-increment.md`.

### APU raster edges (non-ISA)

`ue_gpos_interlock_1` drives real VgSys queues, CmdRec, raster, ShaderCore
and image copy. Check two FS handshakes, 20 SSBO words and 4096 pixels.
The generic VgSys tape path rejects missing/empty inputs and checks the
expectation terminator. See `apu_ordered_quads.md` for regeneration.
`ue_gpos_interlock_{refill,recover}_1` cover same-handle FS refill and
accepted-read timeout respectively, each with fence reset and resubmission.

`tb_g6lc_apu_rast.sv` checks ordered 64+4 primitive records, helper masks,
final colour and seven layout refusals. `APU_ORDERED_QUADS=1` selects the
opt-in main system fixture in `run-apu-vgsys.sh` without changing presets.

Native `test_vn_graphics_writeback.py` exercises the 16 VkLogicOp
truth nibbles and a single mixed R8/RG8/R32_UINT write with guard bytes.
`test_vn_graphics_draw_replay.py` checks SET and masked RG8 XOR through
render-pass creation, clear, draw and readback.

`verif/tb/apu/tb_g6lc_apu_rast.sv`: case 76 checks R8/RG8 XOR on
distinct destination lanes and rejection of sub-word blending. The two
edge draws inspect four FS-in records each with nonuniform clip W and
opposite windings, including three helper pixels and ROP suppression.

### APU Narrow Subgroup Operations (Non-ISA)

`+only=fs_interlock` splits three SPIR-V vectors at 4/28/60 records with no
forced ordering, checks five commit mutations, invalid layouts, slot recovery
and read/write watchdog drain. `fs_ordered` delays the last discard response.
`test_vn_vulkan14_pass.py` checks default rejection and opt-in model results.
`+only=fs_ordered` checks overlapping fragment quads against Rust and the
model, including helper masks, kill, demotion, derivative outputs, invalid
batch rejection and recovery. `tb_g6lc_apu_shmod.sv` rejects interlock
execution modes without a supported capability and checks slot reuse.

Native triangle helper coverage: `test_vn_graphics_raster.py` checks
perspective, flat and no-perspective extrapolation and overlapping
opposite-winding triangles. `test_vn_graphics_drawexec.py` checks the
actual derivative colour and all three untouched helper destinations
after a one-pixel scissor. These tests do not exercise RTL.

`+only=fs_helper_quad` checks three 40-fragment dispatches against
`subgroup_ref.rs` (SSBO counters and stores before/after demote, horizontal
quad peer helper state). `atomic_frag` also checks the count and maximum
directly. `test_vn_graphics_pshade.py` verifies native sparse coverage
across the 64-lane helper-mask boundary and slot-8 writeback suppression.

`+only=sg_loop` exercises repeated ballot and sum instructions with a
changing participant mask, including an empty iteration. The Rust oracle
packs sum and mask into 72 output words. `test_vn_compute.py` runs seed 2
through the bounded executor and checks owned SSBO memory and lease release.

`ballot_probe.py` uses the same Rust executable for elect, all, any,
vector all-equal, ballot, inverse, extraction, bit counts and find operations.
`+only=ballot` compares 273 output words across mixed, uniform and partial
waves, including the upper mask word. Elect checks the LibreCore lowest-lane
policy; Vulkan does not require that particular elected invocation.

`+only=quad` checks all broadcast indices, horizontal/vertical/diagonal
swaps, rotations by 13 within 1/2/4/8 lanes and both quad votes. The
quick check reads the directed catalog directly from the bench.

`+only=scan` selects three further dispatches from that generator. Check
integer cluster sums (1/2/4/8), bitwise AND/OR/XOR, logical AND/OR/XOR,
inclusive/exclusive FP32 sums and clustered FP32 maxima. Five active lanes
exercise final partial clusters; this is not divergent-loop coverage.

`verif/tb/apu/subgroup_ref.rs` supplies eight independent lane results to
`corev_apu/apu/tools/shader/narrow_probe.py` for 20 validated modules and
three input seeds. `tb_g6lc_apu_shwave.sv` compares real SSBO readback to
both the interpreter and Rust. The quick corpus check now requires the
base vectors even for names excluded from optimized-module comparison.
No change to RISC-V coverage.

### APU SPIR-V Memory Copy (Non-ISA)

SPIR-V OpCopyMemory (63): `corev_apu/apu/tools/shader/copymemory_probe.py`
assembles and validates Vulkan 1.1 modules, predicts output by byte selection
independently of the model, and emits `sh_vectors/copymemory_{1,2,3}`.
`verif/tb/apu/tb_g6lc_apu_shwave.sv` checks SSBO to Function to SSBO
scalar and vector copies and a fault before a Volatile destination store.
Run the shwave leaf with `APU_SHWAVE_PLUSARGS=+only=copymemory`.
No RISC-V spec coverage status changes.

### APU Tile And Format Checks (Non-ISA)

`verif/tb/apu/run-apu-tile.sh` (standard/full) compares eight MRTs against
`tile_ref.rs` and checks conservative depth rejection and interlock state.
`verif/apu/sv/tb_g6lc_apu_cts_runner.sv` checks registered resolve responses,
VkFormat aliases and rejected interlock opcodes. `test_vn_bufview.py` and
`test_vn_vulkan14_pass.py` cover wire aliases and model conversions. These
tests do not change any RISC-V coverage status.

### APU Simulator PGO And Owned DMA Tests (Non-ISA)

Simulator PGO is now required, auto-provisioned and separate from compiler
PGO. Frozen `tb_g6lc_sim_pgo_probe` infrastructure source completes native
generate/train/use (4 profiles) and independently passes on the profile-use
image; warm reuse with auto-install disabled takes0.08s. This is not device
RTL/CTS qualification. Training is not counted as validation.

33 harness/policy,39 model and40 scoped proxy/gate checks pass, including
launch-only INCOMPLETE, source/receipt checks, setup failure classification,
missing PGO evidence and eight resource-lease lifecycle/access cases.
Tests run on frozen source/tooling concurrently with mutable implementation;
collect must validate completion. No ISA/profile status changes.
`architecture/uncore/apu-simulator-pgo-implementation.md` defines limits.

T2 lifetime follow-up: eight new host cases cover global backing versus
context access, shared attachments, context/resource ID reuse, forged tokens,
permission attenuation and whole-transfer rejection.24 focused DMA/lifetime
checks run from frozen source with matching before/after hashes; default-PGO
presence-only preflight passes. No device RTL/CTS or ISA-status promotion.
`architecture/uncore/apu-resource-lifetime-increment.md`.

Native control follow-up (non-ISA):40 frozen-source DMA/lifetime/control checks
pass, including16 new protocol and queue cases. They exercise response metadata,
truncated/unsupported packets, short capacity, context budget, late permission
failure before mutation, scatter/gather and unref access invalidation.
Presence-only PGO preflight passes. No RTL/CTS/ISA-status promotion.
`architecture/uncore/apu-native-control-increment.md`.

Native runnable-backend follow-up (non-ISA):58 isolated tests pass0.868s with
ResourceWarnings fatal and20 before/after input hashes equal. Includes real
CLI subprocess plus existing bridge-client MMIO/DMA/IRQ, blob content
retention, stale/pinned mappings, ring wrap/faults and socket-path safety.
No Vulkan capset or RTL/CTS qualification is claimed.
`architecture/uncore/apu-native-bridge-implementation.md`.

Native linear/memory follow-up (non-ISA):73 frozen checks pass2.882s including
real bridge-client query/reply/allocation and memory-blob lifecycle/context
reuse. Explicit timeout returns4/INCOMPLETE. Eleven sampled legacy artifacts
remain byte-identical; no RTL/CTS/compliance status promotion.
`architecture/uncore/apu-native-linear-implementation.md`.

Native ring follow-up (non-ISA):93 frozen checks pass4.745s with55 unchanged
input hashes. Includes18 directed ring cases and real IPC polling without
MMIO, parked-wait context cancellation and reset with live pins. No hardware,
Vulkan conformance or generated-simulator performance promotion.
`architecture/uncore/apu-native-ring-implementation.md`.

Native continuation follow-up (non-ISA):109 frozen checks pass6.868s with58
unchanged input hashes. Thirteen directed cases and three real IPC cases cover
non-replay, delayed reply/used publication, wakeup, cancellation/reuse, queue/
device reset, task-local replies, source/read bounds and DMA revocation before
resumed side effects. Timeout remains4/INCOMPLETE; no RTL/CTS promotion.
`architecture/uncore/apu-native-continuation-implementation.md`.

Native dependency follow-up (non-ISA):119 frozen checks pass8.762s with60
unchanged input hashes. Nine directed dependency cases and one actual
CLI/bridge source-object/destination-query sequence cover ordering,
pre-read rejection, sibling progress, reply isolation and cancellation.
No stock-renderer, RTL/CTS or generated-simulator performance promotion.
`architecture/uncore/apu-native-dependency-implementation.md`.

Native transfer follow-up (non-ISA):133 frozen checks pass7.101s, including14
new cases for chunk progress, FIFO/fairness, mixed byte/fill budgets, pin rollback,
bounds/generation/context isolation, deferred free, failure and cancellation.
Wire-submit refusal remains tested. No RTL/CTS or conformance promotion.
`architecture/uncore/apu-native-transfer-implementation.md`.

Native replay follow-up (non-ISA):146 frozen checks pass10.797s with64 unchanged
hashes. Thirteen actual-wire recording/internal-replay cases cover data order,
snapshots, secondary leases, pending mutations, empty/one-time states, stale
bindings/descriptors, overlap, budgets, admission rollback and cancellation.
Wire GPU refusal remains tested; no RTL/CTS or qualification promotion.
`architecture/uncore/apu-native-replay-implementation.md`.

Native submit follow-up (non-ISA):159 frozen checks pass8.150s,66 hashes
unchanged. Twelve directed cases plus actual CLI/bridge barrier/fill/submit/
wait/shared-memory traffic cover real retirement, wait deadlines, empty submit,
pending mutation, malformed input, fault/cancel and default refusal.
No stock-software, RTL/CTS or capability promotion.
`architecture/uncore/apu-native-submit-implementation.md`.

Native binary follow-up (non-ISA):170 frozen checks pass14.423s with68 unchanged
hashes, including11 actual-wire scheduling/ownership cases. Ordering, aliases,
reuse, failed admission, timeline refusal, failure propagation and cancellation
are tested without stock-software/RTL/CTS admission.
`architecture/uncore/apu-native-binary-semaphore-implementation.md`.

Native timeline host follow-up (non-ISA):182 frozen checks pass12.467s with70
unchanged hashes. Eleven timeline and one fence-generation case cover u64
replies, typed/monotonic operations, bounded waits, stale IDs, cancellation,
legacy wire-ID compatibility and default refusal. No RTL/CTS qualification.
`architecture/uncore/apu-native-timeline-host-implementation.md`.

Native timeline queue follow-up (non-ISA):197 frozen checks pass14.198s with74
unchanged hashes. Eleven queue and four receipt cases cover progress, FIFO,
budgets, failures, cancellation and truthful cleanup/timeout status. No RTL/CTS
or stock-software qualification.
`architecture/uncore/apu-native-timeline-queue-implementation.md`.

Native image-copy follow-up (non-ISA):210 frozen checks pass12.023s,76 hashes
unchanged. Thirteen directed region/lifetime cases cover actual data, padding,
mips/layers, bounds, overlap, cancellation and submit/fence ordering. These
isolated copies are not stock Vulkan layout/rendering traces or RTL evidence.
`architecture/uncore/apu-native-image-copy-implementation.md`.

Native coherent image barriers (non-ISA):220 frozen checks pass13.371s with78
unchanged hashes. Ten directed cases cover ordering, capture bounds, array
generations, invalid scopes, zero-byte leases and default profile isolation.
Graphics-scope follow-up:623 frozen checks pass17.956s (native-gfxbarriers-02,
native-execution.s26wbxln),137 hashes unchanged; draw-stage/attachment/sampled
layout cases plus atomic refusals. No stock/hardware/CTS qualification.
`architecture/uncore/apu-native-image-barrier-implementation.md`.

Native command-buffer events (non-ISA):652 frozen checks pass18.985s
(native-eventlost-01),sources unchanged; twelve cases cover ordering,
host release, multi-event waits, retained barrier payloads, atomic
refusals, dead-handle/pin retirement and DEVICE_LOST propagation to
vkGetEventStatus with host set/reset leaving state untouched; timeline
counter/signal/wait host commands also report DEVICE_LOST.
cases cover ordered signal/wait/reset, host release, multi-event waits,
retained memory/buffer/image barrier payloads, barrier-only records,
refusals and pin retirement. No stock/hardware/CTS qualification.
`architecture/uncore/apu-native-event-implementation.md`.

Native query pools (non-ISA):657 frozen checks pass18.4s
(native-occquery-01,native-execution.fy3qjkxi,56 modules),sources
unchanged; twenty-one cases cover ordered reset/stamp/begin/end,
bounds/flags/stage refusals, statistics/count create refusal, occlusion
admission with honest fragment counts verified end-to-end against
drawexec_stats plus host readback, begin/end pairing refusals, indexed
index==0 admission and nonzero refusal, occlusion copy/readback,
wrong-type timestamp refusal, pin release, dead-pool rejection, ordered
readback with/without availability, VK_NOT_READY before drain, WAIT
suspension, flag/stride/dataSize refusals, DEVICE_LOST after context
fault, v1/v2 timestamp ordering, out-of-profile stage refusal, ordered
buffer copy with stride padding/availability, 32-bit packed records,
copy validation refusals and dead-pool copy rejection. No
stock/hardware/CTS qualification.
`architecture/uncore/apu-native-query-implementation.md`.

Native conditional rendering (non-ISA):662 frozen checks pass17.9s
(native-condrender-01,native-execution.cxlrj2vt),sources unchanged;
five cases cover nonzero/zero/inverted predicate gating end-to-end,
per-draw predicate re-read across vkCmdUpdateBuffer, and
pairing/operand refusals (end-without-begin, nesting, unclosed submit,
missing usage bit, misaligned/out-of-extent offset). No stock/hardware/CTS
qualification.
`architecture/uncore/apu-native-conditional-implementation.md`.

Native conditional gated commands (non-ISA):672 frozen checks pass18.8s
(native-condgate-01,native-execution.93obyz8i),sources unchanged;
four cases cover vkCmdDispatch and vkCmdClearAttachments gated by a
zero predicate (no published work / patterned memory preserved) and a
nonzero predicate (dispatch writes its SSBO word / clear texel lands).
Copies/blits/fills/updates stay ungated per the extension.
No stock/hardware/CTS qualification.
`architecture/uncore/apu-native-conditional-implementation.md`.

Native query pools extended (non-ISA):668 frozen checks pass17.9s
(native-statquery-01,native-execution.oyeoyvyu),sources unchanged;
six cases cover statistics-pool create admission/refusals (mask
outside 0x87, stats flags on non-statistics pools, unknown types),
empty-region zero counters, mask-subset single-counter results,
unavailable-slot VK_NOT_READY with zero-counter payloads,
counter-array copy with stride padding, wrong-type refusals and an
end-to-end draw whose published counters match drawexec_stats.
No stock/hardware/CTS qualification.
`architecture/uncore/apu-native-query-implementation.md`.

Native device-command DEVICE_LOST (non-ISA):675 frozen checks pass18.8s
(native-lostdepth-01,native-execution.qdan5ugk),sources unchanged;
three cases cover vkCreateBuffer/vkAllocateMemory/vkBindBufferMemory/
vkCreateFence reporting VK_ERROR_DEVICE_LOST with the object absent
from the frontend table, recovery to VK_OK after the fault clears,
and vkDestroyBuffer (RETIRE) still executing post-loss. ALLOC/BIND/
POOL_RESET/CB_* classes are covered; RETIRE/RECORD/QUERY/MAP/UPDATE/
NOP_OK/TRANSPORT stay live.
No stock/hardware/CTS qualification.
`architecture/uncore/apu-native-event-implementation.md`.

Native per-image layout tracking (non-ISA):682 frozen checks pass19.6s
(native-layouttrack-01,native-execution.rhjh1105),sources unchanged;
seven cases cover oldLayout mismatch refusal, UNDEFINED discard
admission, layout persistence across recorded submits, copy/clear
layout-operand mismatch and create-time initialLayout seeding plus
out-of-profile refusal, and render-pass initial/subpass/final
publication with initialLayout mismatch refusal. Copy/clear fixtures
declare matching initialLayout; barrier/event fixtures chain
old/new layouts explicitly. No stock/hardware/CTS qualification.
`architecture/uncore/apu-native-image-barrier-implementation.md`.

Native descriptor imageLayout consultation (non-ISA):684 frozen checks
pass18.4s (native-desclayout-01,native-execution.ckilliqi),sources
unchanged; two cases cover declared-vs-tracked layout mismatch refusal
at operand admission plus recreation under the matching layout, and an
end-to-end compute dispatch that refuses while the image is UNDEFINED
and succeeds only after the preceding barrier publishes the declared
layout. Descriptor imageLayout must now equal the tracked image layout
at the operand's stream position; no stock/hardware/CTS qualification.
`architecture/uncore/apu-native-image-operand-implementation.md`.

Native subpass-dependency foundation (non-ISA):692 frozen checks
pass18.6s (native-subpass-02,native-execution.zt52wyeq),sources
unchanged; eight cases cover multi-subpass render-pass retention with
per-subpass color refs, external/self VkSubpassDependency admission,
index/flag/stage/access-mask refusals, subpass/dependency count bounds
(4/8 admitted, 5/9 refused), per-subpass restricted-member and
duplicate-ref refusals, and clean vkCmdBeginRenderPass refusal on a
multi-subpass pass before recording.

Native multi-subpass execution (non-ISA):697 frozen checks pass18.6s
(native-subpass-exec-02,native-execution.nfbjcmrg),sources unchanged;
new cases cover Begin/NextSubpass/End execution with finalLayout
publication and clear writeback, NextSubpass scope/count refusals
(no active pass, past-last subpass, single-subpass pass),
draw-state subpass indexing (subpass-1 pipeline draws after
vkCmdNextSubpass; subpass-0 pipeline refused inside subpass 1), and
Begin-to-End without NextSubpass keeping end-validation inside the
entered subpass set.

Multi-subpass wire path (non-ISA): RTL `PASS tb_g6lc_apu_cmdexec
cases=13 checks=74` on the remote harness — directed cases cover the
2-subpass ObjPay walk, Begin subpass-0 snapshot (ca w=64),
NextSubpass re-snapshot to subpass-1's attachment (ca w=32),
past-last NEXT_SUBPASS loss, and subpass-1 draw refusal; single-
subpass case unchanged. `SYNTH OK Enable=0/1` (114671 cells /
20647 ff, no latches). Native cohort `native-subpass-wire-01`:
697 checks pass18.6s (native-execution.f6k_hvns), sources
unchanged — host-model regression only; no dedicated Python
wire-submission ns>1 fixture yet, and pipeline-subpass admission
(vgp subpass==0 gate + draw-time match) remains open so real
multi-subpass draws are refused; no stock/hardware/CTS
qualification. `architecture/uncore/apu-native-subpass-dependency-implementation.md`.

Multi-subpass wire-path coverage (non-ISA):700 frozen checks pass
18.7s (native-subpass-wirecov-01,native-execution.47rnt9_i),
sources unchanged; three wire-recorded cases in
test_vn_graphics_draw_replay cover Begin/NextSubpass/End on a real
two-subpass pass (drains done), past-last NextSubpass StreamFault
at record time, and a subpass-1 draw with a subpass-0 pipeline
refused at enqueue; local suite 702 passed with only known
Windows-socket bridge failures. No stock/hardware/CTS
qualification.

Pipeline-subpass admission on the wire path (non-ISA):702 frozen
checks pass18.2s (native-pipesub-01,native-execution.ncg5bl_7),
sources unchanged; three cases in test_vn_graphics_draw_replay
cover a subpass-1 pipeline drawing after vkCmdNextSubpass (drains
done — keep word -> aux[9:8] -> assembly match -> replay), a
subpass-0 pipeline refused inside subpass 1, and a subpass-1
pipeline refused inside subpass 0, all at enqueue. Remote leaf
apu-leaf-20261107T062540-af420eedd4e7: PASS tb_g6lc_apu_vnfront
cases=47 checks=563 and PASS tb_g6lc_apu_cmdexec cases=14
checks=80 (subpass-1 pipeline draws clean in subpass 1, subpass-0
mismatch loses); xfer/shwave INCOMPLETE on simulator-PGO infra
timeouts unrelated to the diff; synth verdict pending collect. No
stock/hardware/CTS qualification.
`architecture/uncore/apu-native-subpass-dependency-implementation.md`.

External semaphore resource binding (non-ISA):714 frozen checks pass
18.2s (native-semres-02,native-execution.dddc4uyh),sources unchanged;
twelve cases in test_vn_semaphore_resource cover both transport models —
§6b pump t_cmd (import+wait success, wait-without-import, unknown/
unmapped resource, null semaphore, pending/drained/fatal ring on the
bound resource, other-resource ring not blocking) and LinearExecution
(import+wait completes, never-imported/unmapped StreamFault, pending
ring parks the task then completes after retire). Decoder admission is
additive (types 245/246); RTL pump StFatal-refused pending the pump
increment (now implemented — see below). No stock/hardware/CTS
qualification.
`architecture/uncore/apu-native-semaphore-resource-implementation.md`.

RTL vnpump semaphore-resource execution (non-ISA):`tb_g6lc_apu_vnpump`
PASS cases=102 checks=308 on remote `ovh_calltorch` (Verilator 5.008,
-Wall width-clean); `SYNTH OK Enable=0`. Seven directed cases cover
import-ok(+sem_q bind), wait-before-import, null-handle, bad-rid
ObjTab, wait-on-quiescent, deterministic park→drain→resume (seqno-
parked ringA + auto-draining ringB supplier), and fatal-ring fault.
`Enable=1` synth blocked by a PRE-EXISTING `tc_sram.sv:92` sim-init
unroll ceiling (>4000) reproduced on HEAD — fixture tooling limit, not
this diff. Unit/synth leaf evidence only; no capset/stock/CTS/physical.
`architecture/uncore/apu-native-semaphore-resource-implementation.md`.

Native color clears/payload bounds (non-ISA):230 frozen checks pass30.925s,
79 hashes unchanged. Ten cases cover conversions, padding/mips/layers, small
chunks, malformed records and unchanged16-word record packing. No RTL/CTS or
stock renderer qualification.
`architecture/uncore/apu-native-image-clear-implementation.md`.

Native internal compute (non-ISA):241 frozen checks pass13.845s,81 hashes
unchanged. Eleven cases cover actual stores/order, budgets/barriers, robust/
permission failures, leases and callback reset. No wire shader or RTL evidence.
`architecture/uncore/apu-native-compute-foundation.md`.

Native buffer descriptors (non-ISA):254 frozen checks pass16.214s;83 hashes
unchanged. Thirteen cases cover compute through descriptors, generations/copy/
bounds/epochs, tamper/mutation and unchanged record bytes. No RTL/CTS admission.
`architecture/uncore/apu-native-buffer-descriptor-implementation.md`.

Native layout lifetime (non-ISA):267 frozen checks pass13.820s,85 hashes
unchanged. Thirteen cases cover reuse/destruction, exact identity, push masks/
ranges, immutable state, context-owner isolation and bounded specialization
refusal. No RTL/CTS or stock admission.
`architecture/uncore/apu-native-layout-lifetime-implementation.md`.

Native pipeline operands:274 frozen checks pass18.256s,87 hashes unchanged.
Seven entry/stage/generation/destruction/reuse/tamper cases; no RTL/CTS claim.
`architecture/uncore/apu-native-pipeline-implementation.md`.

Internal compute replay:299 frozen checks pass16.776s,89 hashes unchanged.
25 cases cover ordering, dynamic/push identity, generations/epochs/poison,
prefix disturbance, secondary state and cancellation/rollback. No RTL/CTS.
`architecture/uncore/apu-native-compute-replay-implementation.md`.

Diagnostic compute wire:310 frozen checks pass18.933s,90 hashes unchanged.
Eleven mode/fence/fault/reset/device/semaphore cases include the real local
bridge client and shared shader writes. No RTL/CTS/stock qualification.
`architecture/uncore/apu-native-compute-submit-implementation.md`.

Bounded scalar specialization:325 frozen checks pass16.343s,92 hashes unchanged.
Fifteen byte/type/budget/default/batch/lifetime/store cases; no RTL/CTS admission.
`architecture/uncore/apu-native-specialization-implementation.md`.

Native compute barriers:338 frozen checks pass16.120s,93 hashes unchanged.
Thirteen ordering/scope/range/generation/mixed/device/lease cases; no RTL/CTS.
`architecture/uncore/apu-native-compute-barrier-implementation.md`.

Native idle scope:348 frozen checks pass15.110s,94 hashes unchanged. Ten
queue/device/alias/generation/reset/fault/prefix cases; no RTL/CTS admission.
`architecture/uncore/apu-native-idle-scope-implementation.md`.

Native indirect compute:364 frozen checks pass14.006s,95 hashes unchanged.
Sixteen live-data/builtin/budget/generation/rollback/fault/cancellation/mode
cases; no RTL/CTS qualification.
`architecture/uncore/apu-native-indirect-dispatch-implementation.md`.

Native fixed buffer arrays:374 frozen checks pass17.179s,96 hashes unchanged.
Ten element/provenance/dynamic/UBO/alias/row/copy/cancel cases; no RTL/CTS claim.
`architecture/uncore/apu-native-buffer-array-implementation.md`.

Native scalar specialization operations:382 frozen checks pass17.971s,96 hashes
unchanged. Eight profile/dependency/type/budget/provenance/dispatch cases;
no RTL/CTS qualification.
`architecture/uncore/apu-native-specialization-op-implementation.md`.

Native image operands:398 frozen checks pass19.826s,98 hashes unchanged.
Sixteen generation/ownership/immutable/copy/subview/integrity/lifetime cases;
shader-image executor refusal remains. No RTL/CTS qualification.
`architecture/uncore/apu-native-image-operand-implementation.md`.

Native compute images:408 frozen checks pass18.899s,99 hashes unchanged.
Ten data/sampling/lifetime/rollback/fault/permission/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-compute-image-implementation.md`.

Native shader-image barriers:417 frozen checks pass15.207s,100 hashes unchanged.
Nine ordering/read-only/usage/scope/lifetime/generation/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-shader-image-barrier-implementation.md`.

Native rendering identity:432 frozen checks pass14.597s,102 hashes unchanged.
Fifteen compatibility/provenance/extent/lifetime/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-rendering-identity-implementation.md`.

Native graphics identity:442 frozen checks pass37.769s,104 hashes unchanged.
Ten stage/order/provenance/reuse/tamper/specialization/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-identity-implementation.md`.

Native graphics fixed state:450 frozen checks pass21.578s,106 hashes unchanged.
Eight typed-state/omitted-feature/vertex-bound/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-fixed-state-implementation.md`.

Native graphics interfaces:462 frozen checks pass36.223s,108 hashes unchanged.
Twelve declaration/link/class/builtin/alias/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-interface-implementation.md`.

Native vertex/index operands:474 frozen checks pass33.942s,110 hashes unchanged.
Twelve binding/type/provenance/range/retirement/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-vertex-operand-implementation.md`.

Native graphics dynamic state:483 frozen checks pass21.050s,112 hashes unchanged.
Nine value/bound/count/epoch/immutability/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-dynamic-implementation.md`.

Native render-pass commands:499 frozen checks pass29.179s,114 hashes unchanged.
Sixteen identity/scope/clear/area/reset/retirement/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-render-pass-command-implementation.md`.

Native graphics resource requirements:516 frozen checks pass27.683s,116 hashes
unchanged. Seventeen type/count/stage/push/alias/specialization/lifetime/refusal
cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-resource-implementation.md`.

Native graphics binding state:536 frozen checks pass31.259s,118 hashes unchanged.
Twenty ownership/state/disturbance/atomicity/lifetime/record-local/refusal cases;
no RTL/CTS.
`architecture/uncore/apu-native-graphics-binding-implementation.md`.

Native graphics draw plans:553 frozen checks pass17.947s,120 hashes unchanged.
Seventeen composition/refusal/indirect/lifetime/replay cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-draw-implementation.md`.

Native render-pass clears:569 frozen checks pass22.433s, all hashes unchanged.
Sixteen area/padding/format/order/multi-attachment/skip/atomicity/lifetime/
explicit-rect/clip/refusal cases; no RTL/CTS.
`architecture/uncore/apu-native-render-pass-clear-implementation.md`.

Native graphics fetch:579 frozen checks pass16.193s on ovh_calltorch
(native-execution.s1isdnb1), all hashes unchanged. Eleven decode/index/
instance/indirect/robust/lease/budget/partial/builtin-only cases; no RTL/CTS.
`architecture/uncore/apu-native-graphics-fetch-implementation.md`.

Native graphics vertex shade:586 frozen checks pass16.092s on ovh_calltorch
(native-shade-03), all hashes unchanged. Six cases: attribute+VertexIndex
varying outputs on a self-contained assembled module, indexed builtin feed,
multi-batch ordering, stage/descriptor refusal, indirect args and lease
retirement; no RTL/CTS.
`architecture/uncore/apu-native-graphics-shade-implementation.md`.

Native graphics fragment shade:591 frozen checks pass15.454s on
ovh_calltorch (native-pshade-01), all hashes unchanged. Five cases: color
passthrough order, FragCoord builtin + batch split, helper/front admission,
record/stage/descriptor/oversize refusal; no RTL/CTS.
`architecture/uncore/apu-native-graphics-pshade-implementation.md`.

Native graphics raster:603 frozen checks pass17.0s on ovh_calltorch
(native-rastershade-01), all hashes unchanged. Twelve cases: golden-oracle
coverage equality, perspective interpolation, FragCoord.w, flat copy,
scissor/cull, degenerate/w<=0, multi-turn progress, fragment-budget fault,
admission refusals, raster->fragment composite passthrough, mixed-facing
fault, stage/descriptor refusals; no RTL/CTS.
`architecture/uncore/apu-native-graphics-raster-implementation.md`.

Native graphics writeback:608 frozen checks pass17.9s on ovh_calltorch
(native-writeback-01), all hashes unchanged. Five cases: RGBA32F raw
placement, RGBA8UNORM convert+drops, location select, multi-turn+extent
refusal, admission refusals; no RTL/CTS.
`architecture/uncore/apu-native-graphics-writeback-implementation.md`.

Native graphics draw execution+replay:616 frozen checks pass18.032s on
ovh_calltorch (native-drawreplay-05, cohort native-execution.vah9c9ct),
sources_unchanged true, all hashes unchanged. Eight new cases across
test_vn_graphics_drawexec (end-to-end triangle texels, multi-triangle
stats, admission refusals) and test_vn_graphics_draw_replay (FragCoord
texels via wire replay, empty scissor, outside-pass refusal, two-draw
order, descriptor-shader refusal); three stale boundary tests updated to
assert state-only replay admits an empty job; no RTL/CTS.
`architecture/uncore/apu-native-graphics-drawexec-implementation.md`.

vgctl retained-unmap owner-hold + alias accounting (RTL,
ovh_calltorch, Verilator 5.008 apu-repo-verilator PGO, Yosys
storamic-sigmap-repair-20-r3; targeted runs on snapshot
apu-leaf-20261106T201151-66f9d3fa1cac after the full-leaf launcher hit
concurrent-storamic checksum races): VERILATOR BUILD OK; PASS
tb_g6lc_apu_vgctl cases=41 checks=332 cycles=12847 - D1a hold to
UNBACKED, D1b drain stall then UNBACKED, D2a unmap-with-surviving-alias
keeps extent backed with no hold, D2b last-alias unmap publishes
UNBACKED, D3a same-base alias map admitted, D3b different-base map
refused ERR_PARAM, D3c sole-alias remap relocates to 0x8000; PASS
tb_g6lc_apu_objtab cases=16 checks=101566 cycles=6963392;
VGCTL_SYNTH=1 SYNTH OK Enable=0 and Enable=1 (16426 cells / 2531 ff,
no latches). Directed leaf only; no CTS/device/physical qualification.
`architecture/uncore/apu-vgctl-unmap-hold-implementation.md`.

Hyp8 simulator continuation (not Storamic media qualification):
`verif/regress/remote/test_hyp8_snapshot.py` checks receipt integrity,
identity and publication failures; `hyp8/test_snapshot_uart.cpp` checks
two-process UART state, DLAB and IRQ; `hyp8/check_snapshot.py` requires
post-cut four-core RVFI equality and matching bounded tohost success.
See `verif/regress/remote/hyp8/SNAPSHOTS.md` for the guest console check.
`hyp8/check_media.py` checks cross-build committed flash exchange on the
Storamic checkpoint model with different response delays, including wrong
geometry and damaged image controls. This is not guest hibernation.

Storamic checkpoint-writer model24: `storamic-all-f8d457c509b4` passes all ten
selected stages with source-post identity. Six simulation profiles cover
RSP0/4/16, early-upstream ACK, explicit8192-cycle timeout/lock/drain, and
disabled denial, each retaining its rejecting oracle. Five depth12 off/illegal
refusal/cover/oracle goals pass; legacy endpoint/ring obligations remain.
Active generic synthesis3044 cells/four memories, off/invalid93/no memories,
all zero latches/SCCs. Both synthetic producer-ACK mutants reject at their
intended assertions. Compiler and simulator PGO/unroll use tools/verilator;
formal/synthesis use tools/yosys. Local111 Python,7 platform checks, typecheck,
configured lint4 steps and98-file audit pass. No aggregate/compliance/native/
physical/cache-coherence/Linux qualification. See
`g6lc_storamic/architecture/checkpoint-writer-model.md`.

Storamic writer-reset25: `storamic-all-208113170860` passes eleven selected
stages, including six unchanged baseline profiles and three real MMIO-reset
profiles at response delay 0/4/16 (3816/4693/7325 checks). Each retains its
rejecting oracle. Reset causes CP_PRODUCER_ERROR exactly once, preserves the
prior checkpoint and cancels status/used publication; restore checks 64 old
guest words, waits 500 cycles at post-copy CSync for external resume, then
rebuilds guest/device queues before IN. The independent
`storamic-all-3eb75e609eb6` repeats reset and unchanged coordinator
safety/cover/oracle goals at depths 16/20/32/12/16. Both source-post maps and
108 live source files match. Both dropped-error/forged-resume hardware mutants
reject. Twelve simulator PGO builds train/rebuild profile-use with verified
runtime; repository compiler PGO/unroll and Yosys unchanged. Local 112 Python,
7 platform checks, typecheck, four lint steps and 99-file source/license audit
pass. No production RTL workaround or native/physical/system qualification.
See `g6lc_storamic/architecture/checkpoint-writer-reset.md`.

Storamic DMA ownership26: final `storamic-all-ad66348d684f` passes thirteen
selected stages with matching source-post/live source hashes. Seven new
profiles cover W-leading/visible-AW ordering, stalled AW/AR, held R, write/
read credit saturation and AWREADY waiting for WVALID; seven rejecting
oracles retained. Legacy four-beat upstream/CMO modes and composed checkpoint
save/restore/reset pass. New single-beat-protocol formal safety/cover/oracle
depths16/8/8/8/14/12 pass unchanged. Exact final-fixture original-RTL replay
`storamic-dma-original-78662284` rejects all seven profiles and has a verified
SAT counterexample. Twenty generated-simulator PGO builds train/rebuild/use
with verified frozen compiler PGO/unroll/Yosys identities. Local113 Python,
7 platform, typecheck, lint4 and source/license103 pass. No full-burst formal
liveness, native/physical/aggregate/compliance/Linux qualification.
See `g6lc_storamic/architecture/dma-ownership.md`.

Policy/writer27 final518de1685e41: all ten selected stages, five new profiles/
oracles, five off/illegal formal queries and legacy writer/reset/ownership
regressions pass. Exact-final-fixture endpoint-hold omission and forged upstream
ACK mutants reject at intended assertions. All113 packaged code/runner hashes,
114 current head files and22 simulator PGO/profile-use identities verify.
Active-loss recovery is explicit common reset/rediscovery, not automatic
provider revival or full native liveness. Python114/Bun7/typecheck/lint4/
source-license108 pass. See `g6lc_storamic/architecture/policy-writer-model.md`.

Storamic block-address/short-proof review30: frozen `storamic-all-920564dbf1c0`
passes six selected backend/device simulation/formal/synthesis stages in about
130 seconds with two workers. `tb_g6lc_storamic_virtio_blk.sv` retains 1,609
checks, thirteen full-width address/table boundary cases, last-legal-sector
read/write and its corruption oracle; RAM/store response ownership is now on
one edge. Device integration passes 163 checks and its oracle. Both synth
profiles have zero latches/SCCs (701/1,432 generic cells).
`formal_g6lc_storamic_virtio_blk.sv` keeps all twelve original obligations and
four assumptions: twenty asserted metadata/ownership invariants prove the
unrestricted DMA-window property by reset base, one-step induction and a
pointwise consequence. The other assertions retain depth14 and concrete
status/response/FLUSH covers retain 14/16/16. `run_leaf.py` inventories groups,
checks model identity, enforces 30-second query/180-second stage budgets and
blocks dependent assumptions after failed proofs. Its existing runner test
file checks inventory loss, duplicate markers, tampering, timeouts, dependency
failure and concrete covers. All120 Storamic Python tests pass.
Original replay `storamic-boundary-original-bbf6f81d` rejects cases1/2/3/4/8/13,
fails induction/concrete safety, and correctly does not execute the dependent
consequence. All119 packaged source hashes and two simulator PGO/profile-use
identities verify; 62 omitted stages remain listed. Earlier timed-out proofs
stay incomplete. No ISA chapter, native, physical or Linux gate is promoted.
See `g6lc_storamic/architecture/block-address-validation.md`.
