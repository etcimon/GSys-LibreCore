# Storamic development and qualification lanes

SMARTr planning (2026-11-23, no implementation): the crash-fault handling
discipline — fault-hibernate SAVE with a CPU-state crash page, clean
hibernate, periodic last-known-good refresh with cold rollback, checkpoint
classes (REFRESH/FAULT/HIBERNATE) so a crash image never displaces the
refresher image, a moving-window segmented checkpoint that scales to any
RAM size, single-mode FAST tape streaming (sequential append frames with
relative jumps over gaps, no journal-mode select — the frame protocol is
the journal) with the tradeoff moved into runtime policy knobs,
checkpoint-data access controls (export
policy now, image confidentiality deferred), runtime feature/policy knobs,
an N-generation ring, wear-aware policy, a patch carrier, and per-region
tape journals for real-time journal-ahead protection of mission-critical
workloads (SR-13) — is planned
in `smartr-crash-fault-handling.md` with work rows SR-1..SR-12 in
`completion-plan.md`. Its §3 fixes a tape-line write discipline for the
checkpoint extent: sequential appends at a monotonic head (one frame per
SAVE, segment sweep order = append order), random-access reads, whole-
region erase reclaim of superseded frames. The second-hand debugging
platform is explicitly
deferred; its access-control contract (SR-11) is planned. First RTL deltas
when work starts: SR-3 record class, SR-5 segment manifest, SR-6 frame /
relative-jump append layout, SR-13 tape journal device + replay engine.

W2 status (2026-11-23; hyp8 update 2026-12-14): in-order
multi-hart/multi-core checkpointing (SMT2, SMT2+L3, `G6LC_STORAMIC_MC2`)
committed as `283db4303` + `d7881eadf`. SMT2 cases pass remotely
(`storamic-837c36f99341`: smt2-flow/mh/cold + smt2l3-mh all `tohost=0`);
`ckpt-mc2` cases failed on a `check_cfg` snoop-filter assertion — the MC2
overlay set `SnoopFilterEn=1` but the package-default block reset
`SnoopFilterEntries` to 0; fixed by reading the effective `cfg` value in
`build_config_pkg.sv` (committed since).

Hyp8 port (verified element-by-element 2026-12-14, see
`hyp8-port-ledger.md` §5d): the full W2 mechanism set — widened
`origin_supported`, per-core pause fan-out + all-drained cluster gate,
SMT/OoO drain + resync FSM (incl. nopc legs), `fwd_keep` resync eviction,
L2/L3 quiesce + coherent invalidate-on-release, 3-producer platform ABI —
is present in the hyp8 tree in native form. Scalar `g6lc64_hyp8`/`_arb1`
ckpt+media+snapshot qualification passed remotely
(`hyp8-skipboot-ckptsuite-fixed02` 3/3; snap→media→fixed-RTL resume e2e).
MC `g6lc64_hyp8_mc` (4c×2h=8 harts) build `hyp8-mc-ckpt-01`
(CKPT+MEDIA+MODEL, snapshot auto-on) completed remotely
(`build_complete`, sha `fa538d36`). First suite run exposed a real MC
RTL bug: `boot` PASS but `flow` FAIL with `program exit code 2`
(`FAIL_BOOT_STATUS`) — the per-core resync `repc` (reset-pc-redirect)
path misfired on a fully-drained *running* hart, forcing
`smt_npc_restore_i = boot_addr_i` and rebooting hart0 ~3.8k cycles
after RESTORE release (checkpoint state itself was correct:
`valid=1 generation=1 done=1 llc_invals=2`). Scalar passed because
in-order keeps a valid commit head; MC's OoO/SMT drain empties it.
Fix (uncommitted, `g6lc_core.sv`): under `SmtDrainedHandoff` resume
from `g6lc_smt_pc_bank`'s per-hart last-retire successor
(`smt_npc_restore`) instead of `boot_addr` — config-gated to
`NrHarts>1 && SmtDrainedHandoff`, scalar/mixed unchanged. Fixed-model
rebuild `hyp8-mc-ckpt-03` COMPLETE (sha `eb6709c7`); the ckpt suite is
running on it — `boot` PASS and `flow` confirmed the repc signature is
gone (hart survived multiple pause/release cycles deep into the slow
256 KiB RESTORE before the suite's 4 h per-case wall-clock timeout cut
it; timeout raised to 12 h and the suite re-sharded f/g/h/i for
parallel coverage). MC snapshot e2e: `mcsk03`/`mcmk03` complete,
`mcr03` media-restore in flight. Pending evidence = per-case
PASS/FAIL across the shards + `mcr03` skip-boot verdict, then commit
the fix. Dec-11
`hyp8-ckptmc-*` SAVE stalls predate the `b0939df50` coherence-hub
AW-hold fix and related repairs (`EXCL_ADDR_KEYED`, `mc_gap_track`
gating, per-hart axiprobe, 64-bit ModelBytes, `pipe_ready`).

Latest C0 follow-up (CPU51, closed under the pinned-diagnostic rule): the
full-core gate-level SCC/latch proof is a permanent registered stage
(`core-scc`), and the strict full-CPU Verilator `UNOPTFLAT` diagnostic is a
permanent registered stage (`cpu-strict-pins`) whose residual identities are
pinned by name in `cpu_strict_pins.json` against that proof — any new
identity fails, a disappeared pin is reported `stale-pin`. Verification-only;
no production RTL changed, no `UNOPTFLAT` suppression, no FP disabling.
- **`core-scc` (new, Yosys-only).** Whole-`cva6` gate-level flow
  (`read_slang → hierarchy -check → proc → flatten → techmap → scc` +
  `select -assert-none t:$dlatch t:$_DLATCH_*`) over the cpu-origin closure
  under `g6lc_core_scc_top` (OriginEnabled=1, cv64a6 config). Requires SCC=0,
  latches=0. Writes `core-scc-result.json` + `manifest["core_scc"]` with the
  source-manifest hash. The `csr_regfile` mask/`DirVecOnly` revert oracle
  stays with the existing `csr-scc` admission-mutant.
- **`cpu-strict-pins` (new, Verilator lint).** Reproduces the CPU45/46 strict
  diagnostic on the cpu-origin closure in both origin modes and both
  diagnostic representations — `fields` (frozen `cpu_strict_fields.vlt` =
  `diagnostic.vlt`) and `fp` (FP-controls-only `split_var fpnew_* *_pipe_*_q`).
  Options are the CPU46 manifest set (`--lint-only --timing --assert
  --threads 1 -Wno-fatal -Werror-LATCH -Werror-UNOPTFLAT -Werror-PINMISSING
  --error-limit 0` + runtime `--unroll-count 256 --unroll-stmts 131072`), with
  `lint_(off|on) (UNOPTFLAT|LATCH)` comment waivers stripped first. Every
  `UNOPTFLAT` is parsed to a verbatim hierarchical identity (no line/generate
  stripping — strictest, so a new loop cannot alias a pin).
- **HEAD re-baseline vs CPU46.** Identical counts (fields 4, fp 21, both
  origins); the only change is the I-cache `dreq_o` bit index `366 → 365`
  from the ready-field split documented in `cpu-icache-ready-interface.md`.
  `cpu_strict_pins.json` pins the observed HEAD sets with a `basis` field per
  identity referencing the `core-scc` proof.
- **Verdict + coupling.** PASS iff observed ⊆ pins per variant/origin; an
  unpinned identity fails naming it; a missing pin is `stale-pin`. The stage
  is `incomplete` unless `core-scc` passed (SCC=0, latches=0) on the identical
  source manifest (`sources_sha256` match). Canary oracle: a looped
  `g6lc_strict_pins_canary` injected under `g6lc_strict_pins_canary_top`
  (which instantiates the real core) must surface an unpinned
  `...canary.g6lc_strict_pins_canary_comb` identity — verified.
- **Runs:** discovery `storamic-14027ce366ba` (pre-fix NameError, retained as
  history) and `storamic-d3f6c13851a6` (all 4 diagnostics pass, canary names
  the loop, correctly `incomplete` without `core-scc`); qualifying coupled run
  `storamic-2dd777a4bea5` (`cpu-strict-pins,core-scc`).

Latest C1 follow-up (CPU50, closed for the qualified profile): real-CPU
`tdata`/Sdtrig trigger coverage plus the debug-origin queue/return/atomic/
unsupported items all pass in one combined remote run. Verification-only; no
production RTL changed.
- **`cpu-debug-trigger` reworked and store/load unblocked.** Debug entries are
  discriminated by a debugger-owned `dscratch0` flag (not `dcsr.cause`), the
  second entry requires `dcsr.cause==3` plus the exact post-trigger DPC, and
  the deny case's position-correct `wstrb` (`0xF0` on the high-half `sw`) is
  now accepted. mcontrol6 address triggers (store/load) initially produced no
  second entry: the `debug_from_mcontrol_o` pulse is keyed to
  `vaddr_from_lsu_i` at LSU issue and is **not commit-qualified**, so it landed
  on a stale squashed debug-ROM decode (`pc=0x8dc`) right after the first
  `DRET` and the `DEBUG_REQUEST` was lost. That pulse not being commit-
  qualified — and thus losable on any squashed decode — is an **upstream
  Sdtrig defect** (SDTRIG=0 in every qualified profile, so not C1-blocking;
  logged for upstream). The bench works around it by padding the firmware
  target with 64 NOPs so the frontend drains the post-`DRET` transient before
  the trigger access; store/load then commit a real firmware decode and enter
  debug. The execute-address match is commit-synchronized
  (`commit_instr_i.pc && commit_ack`) and is unaffected.
- **Observed trigger timing (all "after"):** execute → `DPC=T+4`
  (`0x80000144`); store/load → `DPC=access_pc+4` (`0x80000244`). `dcsr.cause=3`
  (`CauseRequest`) for both entries — see deviation note below.
- **mcontrol6 `dcsr.cause` deviation (upstream, not C1-blocking).**
  `decoder.sv:2111-2113` routes an mcontrol6 hit through the `DEBUG_REQUEST`
  exception path, so `csr_regfile.sv:2689-2699` records `dcsr.cause=3`
  (`CauseRequest`) with DPC at the instruction after the trigger point. Only
  the icount path (`csr_regfile.sv:2649-2655`) yields `CauseTrigger=2`. This is
  an Sdtrig conformance deviation (spec expects cause 2 for `action=1`), but
  **SDTRIG=0 in every qualified profile**, so it does not block C1 origin
  authority; logged separately for upstream.
- **`cpu-debug-return` registered** under Verilator (M/S/U × origin × delay +
  Negative, HoldStage=3 held-B). A debug-issued read cannot be pending across
  `DRET`: `load_unit.sv:762-765` only raises `valid_o` when
  `req_port_i.data_rvalid` arrives on a non-flushed `ldbuf` entry, and
  `load_unit.sv:241-251` marks flushed entries so they never produce a result —
  a load either retires on its R or is flushed; there is no committed-load-
  pending state to carry across `DRET`.
- **`cpu-debug-queue` HoldStage 1-5 QUALIFIED** (`storamic-b108f5361c8b`,
  26/26): stage 4 holds the dedicated firmware-load AR (`Probe+48`) unaccepted
  and stage 5 accepts it with R held across entry; the load carries firmware
  origin, debugger accesses stay `000`, firmware completes after `DRET`. Three
  testbench/runner bugs fixed (premature first-write `debug_req`,
  `OriginEnabled` not forwarded to the netlist, FAIL-reason regex group) — no
  RTL defect.
- **`cpu-origin-atomic` QUALIFIED** (`storamic-85eafabb8b42`, 6/6): AMO/LR/SC
  emit `prot==000` on AXI (AMO old-value on R+B, LR `AR.lock`, SC `AW.lock`→
  `B.EXOKAY`); ordinary keep M/U origin; `+expect_atomic_origin` rejects. The
  earlier post-`mret` stall was a missing firmware prologue (CSR/`pmpcfg`/`mtvec`
  → trap loop), not RTL.
- **`cpu-origin-unsupported` + `origin-profile` + `origin-queue` QUALIFIED**
  (`storamic-3d48a7b778aa`, 17/17): RVH=1 variant zeroes all data `prot`;
  `+expect_supported` rejects `aw-prot`.
- **`cpu-debug-trigger` QUALIFIED** (`storamic-8d679ba79ca3`, 19/19): Sdtrig=0
  deny pair + mechanism-3 execute + store/load address triggers.
- **`cpu-debug-return` registered** (M/S/U × origin × delay + Negative,
  HoldStage=3 held-B); read-return reasoning `load_unit.sv:762-765`/`241-251`.
- **Combined run `storamic-b74425a4c1bc` — all 11 CPU50 stages PASS**
  (`leaf-result` `status: pass`, 266 per-case records all `pass`,
  `STORAMIC_REMOTE_SELECTED_STAGES_PASS`; `run_remote.py` exited 0 after
  post-run source/stage identity verification and auto-pull, launched with
  `--timeout 6000`): cpu-debug-trigger 19, cpu-debug-queue 26-case matrix
  incl. HoldStage 4/5, cpu-debug-return, cpu-origin-atomic,
  cpu-origin-unsupported, origin-profile, origin-queue, cpu-debug (48 cases +
  stq-mutant), cpu-origin, stq-commit-flush, cpu-debug-stq-mutant. The
  `cpu-debug` interpreter now forwards `OriginEnabled` to the netlist in
  committed source (the remote patch was removed); its origin-0 verdicts are
  byte-identical to `storamic-cc977ef86fa1`, so earlier origin-0 evidence
  stands. `storamic-b8efef926eaf` produced an identical remote `leaf-result`
  `status: pass` but the runner reported `Incomplete` (2400 s watchdog at the
  completion boundary → pull race, post-run identity check not executed) —
  corroborating history, not closure evidence. Two earlier combined attempts
  (`storamic-2c3f96bae2c8`, `storamic-601cd89e9a1e`) aborted before all stages
  ran and are non-qualifying history.
- **Remote runs:** combined `storamic-b74425a4c1bc` (corroborating
  `storamic-b8efef926eaf`); trigger `storamic-8d679ba79ca3`; queue
  `storamic-b108f5361c8b`; atomic `storamic-85eafabb8b42`;
  unsupported/profile/queue `storamic-3d48a7b778aa`; focused trigger
  `storamic-c8818918c7b9`.

Latest C1 follow-up (CPU49c): the CPU49b store-buffer fix is re-qualified on
remote owned-tools evidence only — local WSL Verilator 5.020 leaf runs are
development-only and non-qualifying.
- **`commit_and_flush_keeps_head` strengthened** to compare the moved head's
  `address`/`data`/`be`/`data_size`/`cbo_op` (all commit-entry fields).
- **`stq-commit-flush` is now a permanent remote stage** (`run_remote.py` /
  `run_leaf.py` / `run_stq_commit_flush.py`): remote leaf runs the real
  `store_buffer` positive plus oracle-negative, prefix-assertion (old
  assertion reconstructed in-script, exactly-once substitution required),
  and mutant profiles; per-check results land in `leaf-result.json`.
- **`cpu-debug-stq-mutant` is a new stage**: the full real-CPU step-positive
  matrix under `G6LC_MUT_STQ_COMMIT_DROPPED_ON_FLUSH` — every step-on-store
  case is rejected by `commit_and_flush_keeps_head` (rc=-6, no pass marker).
- **hyp8 ported:** `hyp_redesign_core_8fo4/core/store_buffer.sv` verified
  semantically equivalent on coincident commit+flush; the same assertion
  replacement applied (no mutant); remote lint `hyp8-stq-lint-r8` rc=0.
  Other-session hyp8 files untouched.
- **Remote runs:** `storamic-53c3f4d3522b` (stq-commit-flush 5/5 per-check
  pass, cpu-debug-stq-mutant 8/8 rejections, cpu-origin pass) and
  `storamic-cc977ef86fa1` (full `cpu-debug`+`cpu-debug-stq-mutant`+`cpu-origin`+`stq-commit-flush`).
  Report: `build/storamic-cpu-49/RESULT.md` §CPU49c.

Latest C1 follow-up (CPU49b): the CPU49 single-step deviation is fixed and
single-step is now qualified on the `cpu-debug` stage. The defect was the
`store_buffer.sv` `commit_and_flush` assertion (`flush_i |-> !commit_i`),
whose premise was false: a stepped store's own commit legitimately coincides
with the step-entry flush (the flush retires younger speculative stores only;
the head still reaches the commit queue). `core/store_buffer.sv` only — no
CSR/commit-stage change — now carries `commit_and_flush_keeps_head` and
`flush_empties_speculative`, plus the `G6LC_MUT_STQ_COMMIT_DROPPED_ON_FLUSH`
review mutant.
- **Leaf:** `tb_g6lc_stq_commit_flush` + `run-stq-commit-flush.sh` — 16
  checks pass; coincident commit+flush retires exactly the head to memory.
  The HEAD assertion fires on the coincident case (the CPU49 abort);
  the mutant is rejected by the new assertion under `--assert` and by the
  bench without it. **Superseded by CPU49c's remote stage; the local WSL
  evidence is non-qualifying.**
- **Remote `storamic-13226d782517` (cpu-debug + cpu-origin): PASS.** All 48
  cpu-debug cases pass — halt 25 and ebreak 11 unchanged; **step 8/8
  positives now pass** (cause 4, `DPC=T+4`, `DCSR`@`Probe+56`, `0x33` firmware
  store, `DRET` resume) and all 4 step negatives reject with named reasons
  (`fw` now cleanly `failed`). cpu-origin 6/6, no regression.
- **Open:** `tdata` breakpoint triggers, virtualization/SMT debug contexts,
  remaining queue classes — unchanged. Report:
  `build/storamic-cpu-49/RESULT.md` §CPU49b.

Latest C1 follow-up (CPU49): the `cpu-debug` stage now covers the ebreak and
single-step debug-entry mechanisms through the real CPU (48 cases). It is
verification-only; no RTL changed.
- **Halt (25) + ebreak (11):** all correct. The 25 CPU47 halt cases are
  unchanged and byte-identical; ebreak passes all 8 positives (U/M entry,
  both origins, delays 0/16 — second entry cause 1, `DPC=T+4`, `DCSR` record,
  `DRET` resume) plus its three negatives (`debug-origin-failed` ×2,
  `failed` ×1).
- **Single-step: real-CPU deviation.** All 8 step positives abort in
  `store_buffer.sv:1072` — `[Commit Queue] commit and flush in the same
  cycle`. With `dcsr.step` armed, the stepped `sd` store's own commit both
  retires it (`commit_i`) and decides the debug entry (`set_debug_pc` →
  `flush_i`) in the same cycle, violating the store-buffer mutual-exclusion
  assertion. ebreak/halt entries commit on a non-store so they never collide.
  The step `NegativeFirmware` case crashes the same way (collateral); the
  step `n1`/`x1` negatives still reject `debug-origin-failed`, and the
  step-arm-NOP program mutant rejects `failed` (no re-entry without the step
  bit). Report: `build/storamic-cpu-49/RESULT.md` (`storamic-190989cd57a7`).
- **Open:** `tdata` breakpoint triggers, virtualization/SMT debug contexts,
  remaining queue classes — unchanged from CPU47.

Latest C1 follow-up (CPU47): the new `cpu-debug` stage (`run_cpu_debug.py`)
runs real external-debug entry, CSR checks and DRET through the CPU.
- **Positives (20):** entry U/S/M, plus M with MPRV=1/MPP=U and
  `dcsr.mprven` 0 or 1, each at both origin settings and response delays 0
  and 16.
- **Negatives (5):** two bench negatives, plus three runs of an LSU mutant
  that ignores debug mode. All five reject with `debug-origin-failed`.
- **Result:** passes in 358 s (`storamic-34a969bd68a9`); the mprv=0 images are
  byte-identical to HEAD.
- **Bench patch:** the interpreter does not forward `OriginEnabled` to the CPU
  wrapper (`tb_g6lc_storamic_cpu_debug_interpreter.sv:95`), so the stage
  applies a recorded patch to the remote tree. The older Yosys two-step flow
  passed the parameter separately.

Latest C0 follow-up (CPU47): the documented interface-level next step was
implemented and *disproven*, then the residual was fully characterised.
- **I-cache `ready` split.** `ready` moved out of `icache_drsp_t` onto a
  scalar `icache_ready_*`/`dreq_ready_o` path across `cva6.sv`,
  `g6lc_icache`, the AXI wrapper, all three cache subsystems and every
  frontend variant. Both `verify --lint` targets elaborate cleanly, and
  the exact CPU46 strict diagnostic was reproduced locally with the
  forked `g6lc-fork-native` Verilator (`vlt-8c69f`, WSL) over the same
  242-file closure. Result: **zero delta** — `both-origin0-fields` stays
  at 9 identities, `dreq_o[366]`→`[365]` is only the struct renumber.
  Full write-up: `cpu-icache-ready-interface.md`.
- **`kill_s2` accept-guard cut.** The cone dump showed
  `dreq_ready_o`'s READ hit-accept guard reading `dreq_i.kill_s2`
  (`bp_fire`-carrying). Removing `~kill_s2` (keeping `~kill_s1`, the
  I4xj pattern) gave **zero delta** and was reverted.
- **Diagnosis.** All nine remaining identities are `svt-pipe`
  `no-cut`/`cycle`/`require-contract`-annotated deliberate same-cycle
  recurrences: the fetch/commit/CSR megaphase (`dreq_o`, `flush_ctrl_id`,
  `update_access_exception` via frontend `kill`/`bp_fire`/`predict`) and
  the D-cache request-port loop (`load_unit`→`lsu`→`cva6`→`ex_stage`,
  A128; `wt_dcache_mem` `rd_data_o`/`rd_hit_oh_o`). No unintentional
  residue remains to cut. C0 resolution is the **svt-plan predictor/
  load-unit re-architecture** (A124/A128/A139) — a coordinated multi-
  module redesign — not a module-local edit; per status policy no
  diagnostic is waived.

Latest C0 follow-up (CPU45–46): two structural edits, both behaviour-preserving.
- **Scoreboard.** `issue_pointer[i]` is now `issue_pointer_q + i`, replacing a
  chained self-read of one packed var. A cone-scoped SAT proof
  (`sb_issue_ptr_equiv.sv`, P 1–4 × B 1–6) proves all 24 cases, and the
  off-by-one mutant fails all 24 (`storamic-cpu46-f3e8943f`). Full-module
  equivalence exceeded its 7,500 s budget. Synthesis shows 0 SCCs and 0
  latches.
- **I-cache.** `flush_d`, `areq_o.fetch_req` and `dreq_o.valid` (new
  `p_response_valid`) are computed outside `p_fsm`, which reads `kill_s2`.
  Full-module equivalence passes for imafdc, NonIdemPotence and WayPred
  (imafdch). Three mutants are caught in every config. Synthesis shows 0
  SCCs and 0 latches (`storamic-cpu45-97fb4382`).
- **Diagnostics.** Strict full-core diagnostics go from 6→4 (fields) and
  23→21 (FP), both origins, with no additions. Only `issue_pointer` and
  `adapter_icache_data_ack` are removed (`storamic-cpu45core-bfa95a0d`).
- **Regressions.** cpu-origin, fetch-queue, sbcommit and fp-lifetime pass.

Remaining four identities: `flush_ctrl_id`, `update_access_exception` and
I-cache `dreq_o[366]` (`ready`) all route through the frontend kill_s2/bp_fire
loop, and the fourth is load_unit `req_port_o` through the D-cache port arrays.
Diagnostic `split_var` on every I-cache response alias is inert. Splitting the
D-cache port arrays exposes finer var-level identities (4→9), so it is not a
fix. The gate-level full-core check still has 0 SCCs, so these are
representation artifacts. Removing them needs an interface-level change, such
as carrying I-cache `ready` outside the response struct, and a design decision
(`storamic-cpu46core-f62bf710`).

Latest C0 follow-up (CPU40–43): a bit-level gate-netlist SCC check ran on the
full CPU wrapper (`g6lc_cpu40_top`, OriginEnabled=1, owned Yosys/slang,
`proc; flatten; techmap; scc`, no abc, 5.85M gate cells, ~36 min, ~10 GB).
The live tree had 65 real combinational SCCs (`storamic-cpu40-ccc97174`).
All of them were in `csr_regfile.sv` `csr_update`: the never-defaulted `mask`
temporary (64 bits) and the static block-local `DirVecOnly` (MTVEC), both held
by the always_comb. CPU41 defaults `mask = '0` and makes `DirVecOnly`
`automatic`. This is behaviour-preserving because every read follows a write in
the same arm. The full-core netlist then has 0 SCCs and 0 latches
(`storamic-cpu41-9d4ea06e`). All 57,397 `$_ALDFF_PN_` are `rst_ni` async-reset
flops, and only the I-cache `vaddr_q` has a non-constant (boot address) reset.

The check found no gate-level SCC in the scoreboard, commit, load-unit,
frontend/I-cache or adapter regions. The six remaining UNOPTFLAT identities are
therefore Verilator representation artifacts, not real feedback. This corrects
the earlier CPU39b reading of the I-cache/frontend path as a genuine cycle.
Strict CPU diagnostics are unchanged at 6/23 in both origins, including
`update_access_exception`, and all 9 real-loop canaries still fail
(`storamic-cpu41core-b4246064`).

The cpu-origin bench required `aw/ar.cache == 0`. The core intentionally emits
`axi_pkg::CACHE_MODIFIABLE` (`wt_axi_adapter.sv`, `axi_shim.sv`), so this bench
could never pass, including at committed HEAD (`storamic-cpu42-2454a09b`). The
bench now expects `CACHE_MODIFIABLE` and prints the fields on failure. Both
origins pass (`CPU_ORIGIN_PASS`, 5 writes/4 reads, delay 0 and 16), and the
aw-prot negatives still reject. Results are bit-identical on pristine HEAD and
the live tree (`storamic-cpu43-333f05a1`).

Two remote stages are now registered (CPU44):
- `cpu-origin` (`run_cpu_origin.py`): runs both origins with delays 0/16 plus
  an aw-prot negative. Positive cases need exactly one PASS with 5 writes and
  4 reads. It passed as `storamic-8b77a9525b3e` in 94 s.
- `csr-scc` (`run_csr_scc.py`): a synthesis-only gate-level check of
  `csr_regfile` that needs 0 SCCs and 0 latches. A copy with the fix textually
  reverted must show SCCs (130 found). It passed as `storamic-958e2705836e` in
  118 s.

Latest C0 follow-up (CPU38): `wt_dcache_missunit` aligns `mem_req_c.paddr`
with a separate `mem_req_size` net instead of reading back `mem_req_c.size`
from the same packed packet. Full-module combinational equivalence passes for
imafdc (RVA+Zacas), imafdch and a derived `StoramicCheckpointEn=1` config; a
paddr mutant is caught in all three. Synthesis 11,575 cells before and after,
zero latches/SCCs. Strict CPU diagnostics in both origins: 7→6 (diagnostic
representation) and 24→23 (FP controls), removing only `mem_req_c`. Six cones
remain. Remote runs `storamic-cpu38-e9ef7236`, `storamic-cpu38core-add2ce84`.

Latest C0 follow-up (CPU37): `core/cva6_mmu/cva6_ptw.sv` computes
`shared_tlb_update_valid`/`is_napot_64k` in a separate `ptw_leaf_update`
process from shared leaf predicates. With `UseSharedTlb=0` the shared TLB
returns `update.valid` as `shared_tlb_hit_d`, which the walker reads only in
IDLE; the single walker process made that a false loop. Full-module
combinational equivalence against the frozen original (registers matched as
cut points) is proved for imafdc, imafdch (H on) and stream8 (RVH+Svnapot);
four mutants are each caught. Strict `cva6_mmu` lint names the loop on the
original and is clean on the candidate; synthesis is 7,499→7,497 cells with
zero latches/SCCs. Strict CPU diagnostics in both origins: 8→7 (diagnostic
representation) and 25→24 (FP controls), removing exactly `shared_tlb_hit_d`
with nothing added. No PTW-level simulation exists; the evidence is formal
equivalence plus lint/synthesis. Seven cones remain; native admission remains
disabled. All runs are remote (`storamic-cpu37-ecd824fd`,
`storamic-cpu37core-01db33b0`, under `build-platform/workspace/build/storamic-cpu-37/`).
The `fetch-queue`/`fetch-queue-synth` leaf stages are now registered and pass
remotely (`storamic-e7ccb487a7dc`, `storamic-5fbcd93abe66`).

Latest C0 follow-up (CPU36): instruction-queue address admission now reads the
selected slot's control-flow type directly instead of the checkpoint-carrying
FIFO payload, which is allocated from `consumed_o`. Proof across six queue
geometries passes with every predicate mutant rejected. The actual queue passes
five geometries with checkpoint feedback, and its checkpoint and PC oracles
reject. Synthesis gives 56,651 cells before and after, with identical flops and
zero latches/SCCs. A freshly built PGO compiler from the current
`tools/verilator` (`bc8d406c3`) gives strict CPU diagnostics in both origin
modes: 10→8 with the diagnostic representation and 27→25 with FP controls
only. `ckpt_slot_v` and `push_cf` are removed, with no new reports. Full C0
remains open: 8 cross-module cones are left, and native admission remains
disabled. Evidence: `build-platform/workspace/build/storamic-cpu-36/` and
`storamic-tools-35/`.

Latest C0 follow-up: the independent load translation process passes control
equivalence and the two registered actual-module stages on promoted sources.
The captured strict off/on CPU diagnostics drop from 28 to 27, with no new
named error. The selected profile runs in about 53 seconds; native admission
and full C0 qualification remain open. See
[cpu-load-translation.md](cpu-load-translation.md) for source/runtime identities,
31 scenarios, five negative checks and the synthesis/timing limits.

## Evidence boundary

This source audit supersedes earlier claims that ST-025 was complete at model
level merely because a last-address register and magic-key latch were added.
ST-025 remains **open** against its acceptance criteria in
`implementation-tasks.md`. A prepared build, an inspected RTL change, a selected
leaf pass and aggregate qualification are four different states.

The architecture still has the intended seams: primary RAM traffic through
`g6lc_storamic_attach` / `mem_*`, flash through the transport-neutral `st_*`
backend, and VirtIO-MMIO/virtio-blk as the flash software interface. Independent
RAM response, flash response and flash commit delays are useful service-model
controls, not physical bandwidth guarantees. Keep these interfaces stable while
repairing their lifetime and recovery semantics; do not add another transport
to work around backend bugs.

## Current review

Use [completion-plan.md](completion-plan.md) for the current dependency order.
The later endpoint, real VirtIO writer/DMA composition, independent MMIO seal,
policy replacement and reset/rediscovery evidence supersede the historical
record-engine checkpoint below. They validate model ownership; they do not
supply native descriptor/identity/protection providers or CPU/cache/fabric
synchronization.

The source review also found that a passing small-capacity block model had not
covered the full backend address contract. IN/OUT truncated high sector bits
before issuing byte-addressed storage commands. A large capacity could admit
aliased or wrapping accesses; an empty status descriptor and one oversized
segment-count encoding could also cause side effects. The bounded correction
and its original-RTL rejecting checks are recorded in
[block-address-validation.md](block-address-validation.md).

The final block/device profile now passes six selected remote stages in about
130 seconds, with 119 matching packaged source hashes and two verified simulator
PGO builds. Both formal modes close every original obligation: the window is
proved by twenty independently established inductive invariants and a pointwise
consequence; the other assertions and concrete covers retain their old bounds.
Original RTL still rejects in six named reproductions and the final proof flow.
The 62 omitted stages are explicit. This closes the bounded backend repair and
verification bottleneck, not the native or physical completion gates.

## Earlier record-engine checkpoint

The ST-025D reserved-media implementation is now under immutable local
validation. See `checkpoint-record-model.md`: actual alternating flash copies,
fixed-location identity/map/image-bound records, nonzero commit markers,
reset recovery with a retained-staging flush, freeze-only RAM preparation and
an independent untrusted word-port guard replace the retained-selector
approach at component scope. No native binding or persistence capability has
been enabled. Current launch plan: `storamic-489af3c88a3e`; local artifacts:
`build-platform/workspace/build/storamic-checkpoint-record-01/`.
The aggregate dry-run plans 25 steps and executes none; it is not a gate pass.
At that checkpoint the local run was still in progress, including the C2 idle-context
loss fix and maintenance-drain/C1/dstore regressions. Earlier receipts do not
qualify source changes made after their snapshots.

| Track | Source/evidence available | Qualification still needed |
| --- | --- | --- |
| ST-011B/ST-012 primary ownership | Real primary-role atomic failure traced to nonzero WUSER rejection; frontend fix in working tree | Fresh primary positive/negative/hello, IO regression, competing writer, fences and reset |
| ST-013 measured service | RAM/flash commit sweeps recorded; response/readback leaf passes at delays 0/1/4/16 | Re-run native reinit/service measurements; old cycle baselines do not qualify the changed backend |
| ST-018/ST-025 flash model | Boundary/repeated-cut/save/flush and response/readback leaf passes on pinned runtime | Integration, aggregate and remaining checkpoint/protection acceptance criteria |
| ST-025 RAM checkpoint model | Two tc_sram checkpoint banks, response-drained scans, last-valid retention and interruption leaf cases pass | Stick-wide coordination, durable identity/map-bound metadata and reset/physical recovery |
| ST-024/ST-025 physical persistence | Architectural requirements only | Protection budget, retained metadata/data ordering, identity/map generation, reserved backup region, degraded admission, torn/bad-block recovery |
| ST-026/ST-038/ST-040 Linux | Standard transport direction is established | Stock Linux payload qualification; PMEM/DAX/virtio-pmem remain disabled until their own gates pass |

`journal_id_o` and `journal_gen_o` are debug telemetry. They reset with the
controller, have no valid bit, contain neither a replay payload nor a checksum,
and do not constitute a persistent version map. Comparing the two generation
counters cannot prove a recoverable checkpoint.

`unlock_key_i` is an accidental-trigger interlock, not privilege enforcement.
The RAM triggers are not gated by that key; the testbench AW/W monitor also lacks
a complete transaction scoreboard (same-cycle AW/W and preceding outstanding
writes matter). Do not publish these offsets as a protected software ABI.
Flash `restore_done_o` is now tied low: the flash model has no rollback engine.
RAM restore completion is a separate seam.

## Bounded implementation slice

### Failed Remote Gates Follow-Up

The earlier 56-stage receipt remains 40 pass/14 fail/two incomplete. The frozen
`storamic-all-4aed2cd2cc55` follow-up passes thirteen original failed stages.
Register safety and four covers pass; its last cover is interrupted by the
whole-stage deadline after five identical expensive preparations. This is
incomplete evidence, not a failing assertion or a completed aggregate run.

Trace-backed production edits are limited to equivalent fixed-unit bit
extractions in the AXI and block backends. Descriptor-vector publication is a
fixture correction. Remaining register/discovery/bridge driver loss and CRC
proof corruption were reproduced in the repository Yosys fork's alias mapping
and representative cache. Those tool fixes preserve full optimization and all
original properties. The standard kernel executable passes all 126 tests;
one of 96 optimization scripts fails on both old and repaired tools.

The register runner now prepares one lowered RTLIL model, records its hash,
and checks it before and after each unchanged SAT query. The standalone frozen
run passes all six original goals in 1001 seconds, including the last cover;
source/model post hashes match. The pre-ownership frozen full matrix
`storamic-all-5267d4deeb38` now passes all 56 stages with matching source post
hashes. It closes the prior failed leaf gates, not whole-system qualification
or a full sweep of the later ownership SV.
The maximum-width model alone gets
the previously demonstrated larger PGO compilation budget; simulation checks
and other compile budgets are unchanged. A frozen, contained remote snapshot
passes all 111 Python tests; local disk-full attempts remain archived.

Timing/config/backend impact: fixed wiring replaces fixed shifts; no new
sequential stage, reset/clock, SRAM macro, scan boundary, PMU event or software
encoding is introduced. No generic synthesis result is timing/DFT/PPA closure.
Native guards, provider dependencies, PMA/PMP/DTS semantics and Linux capability
refusals remain unchanged. Receipt: `storamic-policy-19/REMOTE-RESULTS.md`.

The next bounded SV slice extends endpoint hold through actual RAM inflight,
word/media/flush ownership and empty-staging observation. Ten frozen stages,
two hardware-mutant rejections and a subsequent protocol-valid formal/
abandoned-flush simulation follow-up pass. The first withdrawn-flush fixture
counterexample remains archived. This supplies no native producer/fabric ACK
or automatic flush; see `policy-ownership-drain.md`.

An independent VirtIO control seal now drains MMIO ownership without changing
DMA-only pause. Legacy integration leaves it off. Eight frozen stages, eleven
formal goals and two rejecting hardware mutants pass their scoped checks with
matching source post hashes; original DMA pause/notification/reset coverage
remains intact. The combined-pause prototype stays failed/archived. This does
not bind native producers, providers or CPU/cache/fabric synchronization.
See `virtio-control-seal.md`.

The commit/replay source slice changes the flash model; selected-leaf validation
is now recorded in the response-ownership section below, not full qualification:

- Write SRAM only on the powered commit-retirement edge, not throughout the
  `CommitCycles` delay or on a power-cut edge.
- Retain the modeled journal head across a held power cut and a second cut
  before replay retires. Clear journal ownership when a spill stops, so a
  subsequent staged tail is not misclassified as journaled.
- Close admission during save/replay and while a flush request is asserted.
  Empty and nonempty saves complete after drain; a cut cancels the save.
- Count/acknowledge a held flush request once, until the requester drops it.
- Reject zero/overflowing commit-cycle parameters in simulation checks and
  avoid a zero-width word index at `NumWords=1`.

The directed bench now connects the save seam, has a bounded watchdog, and
checks early SRAM writes, held/repeated cuts, empty/locked/nonempty saves,
post-save survival and held flush acknowledgement. The historical 30-check
result predates these changes; the new selected-leaf evidence is separate.

Timing/config review: this is confined to the existing optional model binding;
there is no ISA, DTS or public register-layout change and no new clock/reset.
SRAM remains behind `tc_sram`. Added control gates and the commit countdown
zero-test need lint/synthesis/STA review; no 8-FO4 closure is claimed. No new
physical retention, power isolation, scan qualification or PMU capability is
inferred from behavioral power-cut retention. Existing contributor/SPDX headers
are preserved (RTL tier R; verification/tooling tier T).

## Audit-time remote observation

Read-only inspection before the authorized response-leaf run found:

- `/opt/testharness`: 878 GB filesystem, 767 GB used, 67 GB available (93%).
- Gate-v3 `aggregate-result.json`: `aggregate-fail`, 20 pass / 5 fail.
- V6's locally collected result: `aggregate-fail`, 22 pass / 3 fail. Its remote
  output directory is absent; do not treat it as a currently progressing gate.
- Two long-lived Spike processes still consume approximately one CPU each:
  PIDs 3073699 and 3455651, referencing the v3 and v6 snapshots, respectively.
  Their presence does not mean a fresh aggregate is running successfully.
- `storamic-dstore-abi`: `status=incomplete`,
  `error=STORAMIC_SOURCE_IDENTITY`, `qualification=false`. This is a malformed
  source-manifest handoff, not a DUT failure or a DUT pass.

No process was cancelled, no artifact was deleted, and no remote test was
launched during that audit. Disk exhaustion was observed earlier, but it alone
does not prove why each historical build stopped. Preserve that distinction.

Local checks for the audit: four offline preparation tests pass and both Python
files parse. `verify --dry-run` plans 25 aggregate steps and executes none; its
simulation preflight reports the local Verilator as missing two required patch
lines. This is a host-toolchain blocker, not a new DUT failure, and says nothing
about the separately validated remote private runtime. Full RTL lint, simulation,
formal, synthesis and timing checks remain pending. Tier/header inspection passed
for the changed first-party RTL and MIT tooling; the installed CLI has no
`diag run licensing` diagnostic, so no automated licensing verdict is claimed.

## Response ownership -- implemented and leaf-validated

The next bounded item is complete at selected-leaf scope:

- `rsp_pending_q` plus the response pulse own the interface until completion;
  held requests cannot be granted again while a reply is pending or visible.
- Error status and staged data/byte enables are captured at grant. A one-cycle
  SRAM read supplies committed bytes, overlaid only by valid staged lanes.
  Delayed responses use a captured merged word, not live request fields or a
  changing SRAM output.
- An accepted delayed access interrupted by power loss emits exactly one error
  response, even if power loss is held. Ungranted commands owe no response.
- Save completion and flash drain/flush completion wait for response retirement,
  not just an empty staging FIFO. No response is overwritten by a new grant.

The existing ports and configuration seam are unchanged. `RspCycles` adds delay
to the default response; the single-outstanding implementation also reserves the
response cycle, giving a minimum accepted-command interval of `RspCycles + 2`
clocks. This changes the service baseline and must be measured again rather than
compared as if the older implementation had identical admission behavior.

Timing impact: one additional retained 64-bit staged value, its byte mask and
response-ownership state; the default response path merges byte-masked SRAM
data, while delayed responses capture that merge. No clock/reset/domain changes,
new memory array, production ABI, ISA/DTS or feature-advertisement changes.
Compilation uses fatal latch/combinational-loop diagnostics, but synthesis/STA,
physical DFT and full aggregate coverage remain separate pending checks.

Evidence:

- Local WSL Verilator 5.020: delay 0 passes 51 checks; delay 16 passes 87.
  Logs: `build-platform/workspace/build/storamic-response-pass/`.
- Validated private Verilator 5.008 runtime recreated using the existing
  refuse-to-overwrite recipe in `storamic-response-runtime-r1`: original canary
  fails (18 mismatches), repaired canary passes (zero). Fixed-header SHA-256:
  `dfbc2c4aa3c1065d4465027c893c9677de10da4cfe7fb152e485eb32b8125166`.
- Remote run `storamic-555acfbc60e9`: source/runner/runtime/compiler identity
  checked by the existing orchestrator; **selected stages pass**,
  `qualification=false`. Delay 0/1/4/16 passes 51/57/63/87 checks, respectively.
  All four deliberate negative-oracle runs return failure, contain the
  intentional check failure and contain no `DSTORE_PASS`.
  Receipt: `remote-runs/storamic-555acfbc60e9/output/leaf-result.json`.
- The `dstore` stage now runs these four delay profiles and their negative
  oracles by default. The bench includes partial/zero/complementary byte masks,
  changed live inputs after grant, one-reply accounting, response-before-flush,
  delayed-read interruption and held-cut no-repeat, plus the earlier save/replay
  and RAM-model cases.
- Four offline preparation tests still pass. Aggregate dry-run still plans 25
  steps and reports the local Verilator patch prerequisite missing; no full
  aggregate was executed, and the pinned remote runtime is independently checked.

No existing remote process was cancelled or artifact removed. The runtime
canaries and isolated dstore run were explicitly authorized. Native VirtIO reinit
at `FLASH_RSP=16`, primary AMOs and physical persistence are **not** qualified by
this leaf result; the backend response bugs were real but their relationship to
the native reinit failure still needs integration evidence.

## RAM checkpoint prerequisites -- implemented and leaf-validated

The source trace identified three concrete failures in the previous RAM model:
save startup could race a pending response, scan-save inherited live `mem_we_i`,
and an interrupted replacement invalidated/overwrote the only saved image.
These prerequisites are now repaired without changing the public ports:

- A control pulse is retained while the current memory response drains;
  memory admission closes immediately on the pulse and stays closed while the
  operation is pending or scanning. Simultaneous save/restore requests select
  save; requests during an active save/restore scan are not queued.
- Two images live behind one `tc_sram` boundary (twice the live RAM depth).
  Save writes only the inactive image. The retained selector and valid flag
  publish it on the final powered write edge. A cut at that edge suppresses
  both the write and publication; the old completed image remains selected.
- Restore pipelines checkpoint reads into live SRAM writes and signals
  completion only after the last write. No scan writes are permitted during a
  cut, and a partial restore cannot invalidate its retained source image.
- A power cut triggers a powered live-array clear scan before reopening
  admission. Previously a global zero-read mask hid newly written data after a
  cut while stale physical bytes could still be snapshotted. Clear now gives
  post-cut writes real volatile semantics and prevents stale bytes resurfacing.
  Restore/save pulses can wait behind clear; a further cut cancels them and
  restarts clear. This adds `NumWords` recovery clocks, not a free instant erase.
- A pending delayed memory response interrupted by a cut emits one error with
  its original tag. The response countdown width is now explicit at delay zero,
  and range checking includes the actual backing depth as well as ModelBytes.

Evidence: `storamic-7cd4d99acf53` passes the pinned remote dstore leaf at delays
0/1/4/16 with **73/79/85/109 checks**, including all four rejecting negative
oracles. The expanded profiles apply the selected delay to both RAM and flash;
they are not an independent cross-product bandwidth sweep. Source identities
match the current RAM RTL and bench. Local Verilator 5.020 passes delay 16 with
109 checks; four offline preparation tests pass. Compile diagnostics make latch
and combinational-loop warnings fatal. Receipt:
`remote-runs/storamic-7cd4d99acf53/output/leaf-result.json` (`qualification=false`).

New cases exercise no-checkpoint restore refusal, partial replacement save,
partial restore and retry, a cut immediately before final save publication,
save behind a pending write, live WE held high while saving, and complete
16-word image readback after replacement/restore. The earlier flash cases remain
in every profile. The source passes the manual tier/header check (RTL R, bench T).

Integration limits: the retained valid/selector bits survive only the model's
`power_cut_i`; controller reset clears them. These are not durable recovery
records, checksums, module identities or mapping generations. No production
NVM/health/energy capability or protected ABI is added. RAM and flash still have
separate scan/drain completions; neither proves that AXI/frontend queues have
quiesced. Full stick-wide coordination and reset/physical recovery remain open.

Timing/config note: this stays in the optional simulation memory binding,
with no ISA/DTS/config-layout changes, clock, reset or voltage-domain crossing.
The old raw shadow is replaced by a macro-bound two-image memory plus pipelined
scan control. It costs two RAM-sized checkpoint banks and a scan address mux/
bank-offset adder. It is not a silicon area, retention, DFT or 8-FO4 sign-off.
The full aggregate remains unexecuted: the dry-run plans 25 steps and still
reports missing local Verilator patches independently of the validated remote
runtime. No existing remote job was cancelled or artifact deleted.

## Development efficiency protocol

### AXI checkpoint admission prerequisite

ST-025A is now implemented: `quiesce_i` suppresses only new AW/AR admission;
accepted W beats, memory offers and B/R responses still drain. `quiesced_o`
requires the accepted contexts and memory owner to retire, not merely empty
backend ports. Current top bindings tie the request low pending coordinator
integration; this is no new native capability or software ABI.

Local checks pass the 29-check directed quiesce bench, its negative oracle,
six representative model profiles (64/512/8-bit, top 64/1024-bit and sequence),
two corruption oracles, standalone/top synthesis (zero latches/SCC), and
depth-12 model safety plus read/write/stale reachability. A focused quiesce
proof separately passes safety and successful paused read/write drain covers.
The formal-only leaf also passes with no Verilator/runtime present and rejects
a separately tampered source snapshot. Six offline runner tests pass.

The broader model checks exposed two stale oracles: WUSER must be legal, and
exhaustion refuses while accepted work remains but renews epoch after drain.
Their tests now assert those existing implementation contracts, including data
readback and epoch transition; malformed WLAST/strobe negatives remain.

Remote `storamic-ff64d04c5285` stopped on the old WUSER oracle; retry
`storamic-cd8cf2d11ad4` is incomplete after the shared Verilator prefix vanished.
The cache/toolchains roots were subsequently absent too. No cleanup/cancellation
was performed here. Local evidence is not a pinned remote or aggregate pass.
The aggregate dry-run still only plans 25 steps and executes none.

See [coordination work packages and receipts](checkpoint-coordination.md).

1. **Implementation lane:** work on a bounded module/contract slice. Name the
   accepted command, retained state, retirement edge and interruption behavior
   before editing. Add directed cases alongside the change, but do not wait on
   an unrelated full-core gate to continue source analysis.
2. **Offline handoff lane:** use the existing local orchestrator, not a hand-made
   tar manifest or `remote py run_remote.py`. Prepare and inspect the exact
   source hashes, runner hash, stages and runtime prerequisites:

   ```sh
   python verif/tb/storamic/run_remote.py --stages dstore --prepare-only
   python -m unittest discover -s verif/tb/storamic -p test_run_remote.py -v
   ```

   Preparation writes `storamic-run-manifest.json` and `launch-plan.json` under
   a new `remote-runs/storamic-<id>/`. Missing runtime arguments are recorded as
   launch blockers. `status=prepared` always has `qualification=false`.
   The plan references live source paths, not an immutable source archive.
   Re-prepare after edits; do not reuse an old plan as snapshot evidence.
3. **Validation lane:** launch only after authorization/resource preflight and
   with a validated private runtime record/header digest. The remote leaf checks
   runtime/canary/compiler/source identity; preparation never bypasses it.

   ```sh
   python verif/tb/storamic/run_remote.py --stages dstore \
     --runtime-record <local-runtime.json> --runtime-header-sha256 <sha256>
   ```

   `--runtime-record` requires the filename `runtime.json` and a sibling
   `canaries.json`. Alternatively use `--runtime-json` for an existing remote
   record. Do not guess either its path or its digest.
4. **Promotion lane:** retain result status, source/runner/tool identities and
   limitations together. Start with the affected leaf, then primary/IO integration,
   then aggregate lint/formal/sim/synth in an isolated checkout. Never run shared
   `make clean` from another development lane. Old green results cannot qualify
   changed source hashes; infrastructure-incomplete is not a code verdict.
5. **Resource discipline:** query a running job once for PID/parent, stage,
   heartbeat, result and disk status before polling it again. Use bounded waits
   and process-group timeouts in the runner; a timeout must not leave a Spike
   child consuming a core indefinitely. Do not relaunch byte-identical stalled
   builds without checking their child process, stderr and disk status.
   Disk cleanup, cancellation and retention changes require explicit approval.

## Next implementation order

The implementation work packages and cross-transport publication/drain contract
are now explicit in [`checkpoint-coordination.md`](checkpoint-coordination.md).
In particular, producer jobs must drain before RAM ingress is sealed, and RAM
image preparation must be separated from publication before stick completion.

1. Response ownership and partial-write readback are implemented and selected-
   leaf validated as described above. Promote this snapshot through native
   reinit/service integration and the isolated aggregate; do not infer that
   `FLASH_RSP=16` reinit is fixed solely from the passing leaf.
2. Specify a stick-wide quiesce/save/restore coordinator: drain accepted AXI,
   memory and store responses; freeze writes; complete RAM image plus flash
   drain; publish one completion. Restore must not expose a partial RAM image.
   Keep any injection-only testbench controls separate from the production ABI.
3. The RAM model now retains the previous image while writing an inactive bank.
   Still implement verified persistent metadata/commit records bound to module
   identity and map generation, including controller-reset recovery. Model
   bank selection is not that recovery protocol. Test each production boundary
   before admitting concurrent commits.
4. Define health/energy admission from ST-024 before advertising protection.
   Reserve backup space independently of virtio-blk capacity. Bad-block, full
   journal, reset, repeated save/restore interruption and degraded-protection
   refusal are ST-025 acceptance requirements, not optional future enhancements.
5. Resume primary atomic qualification and then Linux qualification as separate
   promotion gates. Do not expand into hyp RTL, optional virtio-mem/pmem, or a
   multi-entry journal simply to increase apparent task completion.

## ST-025 producer and RAM phase split (2026-11-05)

- VirtIO can pause new chains without resetting epochs or withdrawing accepted
  DMA/store offers. It completes active jobs through used-index publication,
  preserves paused notifications and reports reset/dead-engine errors. Device
  acknowledgement includes actual job state, not just transient port idle.
  The expanded device bench passes 137 checks; standalone ring/block/device
  positive and rejecting negative simulations pass on the frozen local snapshot.
- RAM external-commit mode prepares only an inactive image, latches bank choice,
  freezes admission until publish/abort and accepts recovered bank/validity from
  a metadata owner. It defaults off; current native bindings remain legacy.
  The final-restore-edge abort falsely signalled completion; the new regression
  exposed it and the completion is now masked/cleared.
- RAM component evidence: 139 checks at each delay 0/1/4/16, four negative oracles,
  external-mode synthesis with zero SCC/latches and legacy dstore delay-16 109
  checks pass locally. Seven offline preparation tests pass. The new
  `checkpoint-ram` stage preserves the existing runtime/source identity policy.
  Receipt: `build-platform/workspace/build/storamic-checkpoint-prepare-01/result.json`.
- No clock/reset domain, raw array, ISA, CSR or DTS capability was added. The
  producer pause gates registered job-start decisions; RAM adds prepared/bank
  state and admission/scan controls, not a CPU data-return pipeline stage.
  Existing SRAM boundaries remain. Status outputs expose the added state;
  scan/ATPG, physical timing/power and production observability remain unqualified.
- The native producer pause stays tied low; RAM external commit is not selected
  by an enabled SoC capability. C2 activation must add legal optional config,
  authorized control, explicit CDC where applicable and maintenance telemetry.
  No software persistence promise is enabled by these component primitives.
- Frozen producer synthesis/formal collection is independent of implementation.
  Aggregate `verify --dry-run` plans 25 steps and executes none. Shared smoke
  cleanup was not authorized/run. Licensing/header/upstream-notice audit passes
  for 16 touched code files; the documented licensing diagnostic is absent from
  this checkout's configured diagnostic list, so the audit is explicitly manual.

Next implementation is C2: pause every enabled writer before sealing RAM,
prepare/flush, commit validated metadata last and hold recovery locked after a
cut or failed restore. D must replace the external-selector fixture with actual
reset-recoverable identity/map-bound records and reserved backup accounting.
E/ST-024 must enforce qualified protection health/energy. ST-025 remains open.

### ST-025D Reserved Media and Composed Model Update

- The reset-recoverable reserved-flash owner, full-width codec/layout functions,
  freeze-only RAM mode and user word-capacity guard are implemented. Native
  protected capability remains unadvertised.
- Frozen component simulation passes 17 profiles and 17 rejecting oracles:
  codec 659 checks, guard 54, media 336 at 0/1/4/16, RAM 139 at 0/1/4/16,
  dstore 85/91/97/121 and coordinator 115 at 0/4/16.
- Generic primitive synthesis passes with no latches/SCCs. Full-width
  combinational codec/layout SMT safety and its negative oracle pass.
  Independent coordinator safety/reachability/oracle and synthesis pass.
  I/O safety/oracle pass at depth 12 with full namespace inputs and a shortened
  lease model. Full depth-24 safety times out under SAT and SMT and remains open;
  neither timeout is a pass or replaced by the shorter receipt.
- The new `g6lc_storamic_checkpoint_model` composes real record/copy ownership,
  RAM/flash grant-owned response muxing, retained flush ownership, reserved
  user capacity, all-writer/ingress exclusivity and explicit resume. It requires
  providers as inputs and does not introduce a magic-key software ABI.
- Final composed snapshot `storamic-8e7f649ed1eb` passes 85 checks at each
  response delay 0/4/16 plus three rejecting oracles. Separate
  `checkpoint-model-synth` passes with 1,360 generic cells, four model memories,
  zero latches/SCCs. Strict synthesis required moving durable-store declarations
  before use; no commit/replay logic changed.
- Eleven offline preparation tests pass. Scoped manual header audit covers
  20 checkpoint code files. Owner exception remains documented; no CLA is
  created/signed. Full aggregate dry-run plans 25 steps and executes none.
- Receipts are local-only, source-hashed and `qualification=false` under
  `build-platform/workspace/build/storamic-checkpoint-record-01/`.
  Remote tools/runs were not changed or promoted.

Next: resolve the deep I/O obligation independently, then add legal optional
native configuration and real per-writer, authorization, cache/reservation and
device synchronization bindings. Do not activate native protection merely
because the composed model passes. Raw-NOR geometry/ECC, energy, degraded
admission, physical faults, native stretched-response and Linux gates remain
separate. See `docs/03_cva6_design/storamic_checkpoint_model.md`.

### ST-025 I/O Proof Closure and Policy-Bound Control Increment

The previously timed-out combined I/O query is now partitioned without removing
assertions or restricting inputs. Transport safety passes at depth 24. Nonce
safety passes an 8-step reset base and temporal induction (successful at step 6),
with asserted allocation/accepted-tag invariants. Namespace inputs remain full
32-bit and arbitrary; the lease remains the original shortened 1+1-bit model.
All four response/stale/exhaustion/renewal covers and both rejecting oracles pass.
Old SAT/SMT timeouts are preserved and are not relabeled as passes.

`g6lc_storamic_checkpoint_service` implements paired AW/W ownership, captured
address authorization, sticky pending-command policy revocation, attributable
cookie-based result acknowledgement, backpressured responses and coherent
generation reads. It is an uninstantiated model component, not native privilege
enforcement. An accepted controller command retains its admission; platform
policy changes must synchronize/drain active operations.

Directed service simulation passes 53 checks and a rejecting oracle. Separate
formal safety depth 16, command/revocation/ack covers 10/12/10 and a rejecting
oracle pass. Generic synthesis reports 132 cells with no latches/SCCs.
Twelve offline preparation tests pass. Proof collection now writes selected-check
progress before later checks, while retaining the final failed/incomplete verdict.
Receipts are local-only under
`build-platform/workspace/build/storamic-checkpoint-next-02/`, qualification=false.

Next native implementation still requires `CVA6Cfg` gating/legality, a genuine
transaction protection-domain provider, real writer acknowledgements, descriptor
and reserved-capacity binding, and cache/reservation/device synchronization.
No CPU config, native activation, PMEM/DAX capability or Linux ABI is changed.
Physical flash/ECC/protection/energy, remote native stretched-response, aggregate
and Linux qualification remain open. See
`docs/03_cva6_design/storamic_checkpoint_service.md`.

### ST-025 Composed Control/Memory Endpoint

The new default-off endpoint composes the policy-bound control service, AXI
memory ingress and real reserved-media checkpoint backend. Its static
configuration/type/layout checks also choose a synthesized refuse-only branch
for unsupported configurations; inactive or illegal layouts instantiate no
model memories. Runtime policy/identity/protection/descriptor/synchronization
availability is explicit and cannot be replaced by an endpoint-generated
acknowledgement. Writer/job and resume acknowledgements remain separate inputs.

The integration lane exercises MMIO-triggered publication/restore, protected
result consumption, accepted-response draining, real writer/resume waits,
controller-reset discovery, active/idle provider loss, explicit recovery and
interrupted MMIO saves. A premature restore after provider return was refused:
metadata rediscovery readiness must be polled, not inferred from four elapsed
cycles. This is an updated driver/test obligation, not a weakened RTL check.

The component is not instantiated in the native backend. The new default-off
`CVA6Cfg.StoramicCheckpointEn` request is propagated through the builder and
native harness, with explicit defaults in all 37 tracked target packages and a
normalized-primary-role legality check. An unbound native request rejects at
elaboration and synthesizes the existing off/refusal profile, never legacy
volatile RAM. CPU permissions, maps, DTS/ISA discovery and native capability
advertisement remain unchanged. The next native increment must select the
endpoint through a legal optional configuration and connect genuinely qualified
privilege, persistent identity, protected capacity, health, all-writer and
cache/reservation/device providers. A qualified service input is not AXI PROT
alone. Preserve the VirtIO-job-before-DMA-adapter drain ordering.

The shim retains zero AWPROT/ARPROT in the default-off profile. Optional
transaction-carried origin now has an implementation through the scalar LSU,
store/WT queues and adapter; it is not qualified or bound as service authority.
The CPU's live privilege level at AXI remains insufficient. Next implementation
tasks must qualify that transport and establish a trusted-master route, then
bind CPU/job pause, cache/reservation/device synchronization and
descriptor/protection providers. Do not replace these dependencies with a new
flag or idle-only ACK.

The endpoint leaf passes 1,229/1,370/1,802 checks at 0/4/16-cycle response delay,
four rejecting oracles and disabled/illegal-layout cases. Inactive/illegal
formal safety and their oracles pass independently. The native configuration
lane passes 37 elaborations and six directed configuration/integration cases.
These are local source-frozen component results, not native system qualification.

Receipts and implementation/validation lanes remain separate under
`build-platform/workspace/build/storamic-checkpoint-endpoint-03/`.
No remote runtime, active run, shared cleanup or physical qualification is
changed by this integration candidate.

### ST-025C2B2 Origin Transport Candidate

`docs/03_cva6_design/storamic_transaction_origin.md` records the source, lifetime,
SoC encoding and remaining admission boundary. New behavior is requested only
by the existing default-off checkpoint flag. Unsupported CPU profiles, implicit
writers, cacheable traffic and atomics cannot acquire machine authority.
WUSER remains payload/AMO metadata.

Frozen component checks pass: shim 36 each off/on; LSU/store queue 52; complete
WT cache 88 each off/on; adapter 48 cases across origin/allocate profiles.
Rejecting oracles accompany each. A corrected direct-buffer formal harness
passes depth-8 safety, reaches two retirements and rejects the wrong pointer
assertion. Early cache synthesis has no latches or SCCs; 37 default-off target
packages elaborate. Earlier driver/harness failures are superseded, not promoted.
All attempts are retained under
`build-platform/workspace/build/storamic-origin-04/`.

Full-core configuration/default-netlist, synthesis, timing, compliance,
observability/DFT, remote/native and Linux gates remain open for this candidate.
No remote query/run, installation, shared cleanup or native activation occurs.

### ST-025C2B2C Route Preservation Candidate

The native route audit identifies crossbar-added master prefixes, but the
existing AXI-to-Lite bridge drops PROT. The new default-off
`g6lc_storamic_checkpoint_route` preserves a captured master/origin/shape/policy
decision and sticky epoch/readiness revocation across that real bridge.
It composes with the real checkpoint service in component tests; it is not
wired into the native harness or advertised as a protected software ABI.
The attach interlock and production defaults are unchanged.

Local `storamic-route-05/sim-r2` passes 837 checks each off/on, both rejecting
oracles and illegal ID-geometry rejection. `checks-r2` passes depth-16 safety,
four covers and an invalid-assertion oracle. Its only responder assumption is
the downstream AXI-Lite B hold contract; identities/origins/epochs/readiness
remain unrestricted. Coarse synthesis off/on is 220/291 RTLIL cells without
latches/SCCs. Four offline containment/evidence-preservation tests pass.
The interrupted `sim-release` and earlier unconstrained-responder proof attempt
remain incomplete/failed, not passing evidence.

See `docs/03_cva6_design/storamic_checkpoint_service.md` for port wiring,
policy ownership, clock/scan/timing notes and reproducible local commands.
Next dependencies remain full-CPU qualification, actual native service/master
binding and enabled-writer/descriptor/cache-reservation-device providers.
Physical, approved remote/aggregate/compliance and Linux gates remain pending.

### Real Mux Boundary Follow-Up

The isolated `storamic-interconnect-06/mux-r4` snapshot exercises the real
Pulp mux, physical ID insertion, AW-owner W FIFO and optional request spill
before the real route/service. Four off/on authorization/request-spill
profiles pass 669 checks each, including peer W without AW and response
ownership assertions, with four rejecting oracles and invalid-geometry refusal.
The updated direct route baseline and route-only depth-16 proofs/coarse
synthesis pass separately. Those proofs do not cover the mux or full CPU.
Earlier macro-closure, aggregate scheduling and W-first fixture failures are
retained. The fixture now tracks early accepted W beats instead of assuming
acceptance waits for its task to return.

This pass changes verification/tooling only: no production RTL timing, reset,
DFT, PMA/DTS/config or native capability change. Next is full-CPU source-frozen
default/enabled elaboration using the platform's existing resolved manifest
and tool context; do not hardcode a new target/tool selection or promote
preparation into execution. Actual policy/provider/writer bindings and all
remote/aggregate/physical/Linux dependencies remain open.

### Configured Full CPU Elaboration Diagnostic

The next lane reuses the platform's resolved target and canonical manifest.
`storamic-cpu-07/snapshot-r3` freezes 264 files / 276 hashed inputs for
`cv64a6_imafdc_sv39`. Local full-CPU hierarchy elaboration passes with origin
transport disabled/enabled; a deliberately unsupported enabled profile rejects
by its named wrapper assertion. Frozen/live identity and scoped tooling license
checks pass. No production RTL change is made.

This is elaboration, not CPU execution, default-netlist identity, native
crossbar composition, timing/DFT, aggregate or Linux qualification. Bare external
CPU ports are intentional and cannot establish runtime correctness. Next work
must execute privilege/provenance traffic and qualify the complete crossbar
path before native service/policy/provider admission changes.

### Protected-Target Crossbar And Profile Follow-Up

`storamic-crossbar-09/xbar-r5` passes 669 checks in each of four real-crossbar
authorization/request-cut profiles, four rejecting oracles and invalid-ID
geometry refusal. This is the protected target of a three-source/two-target
fixture. Its unused target is monitored never to be selected; neither its
atomic responses nor arbitrary native topology are qualified.

The scalar support predicate now also requires the I/O role, no accelerator
and `COPRO_NONE`. The actual Ara attachment can share the physical cluster
upstream path: that prefix alone is not scalar provenance. Native multi-core
and shared-master composition remain separately unqualified. This tightening
is compile-time-only, behind existing optional configuration, with no new
state, clocks, resets, runtime latency, ISA/CSR, PMA/DTS or Linux capability.
It has no new scan/PMU storage to bind; default-netlist identity, technology
timing/power, aggregate/compliance and physical gates are not inferred.

`storamic-profile-10/origin-r2` passes 54 positives and 54 rejecting oracles,
including 12 profile checks. The new regression rejects the prior predicate
on an attached accelerator. Queue/cache fixtures now state the legal scalar
I/O role explicitly. Fresh `storamic-cpu-07/elab-r4` repeats off/on full hierarchy
elaboration and unsupported-profile rejection; the scoped source/license audit
retains the upstream header. These results do not establish CPU execution.

The new real-CPU M/S/U/MPRV program fixture remains unexecuted. Configured
Verilator strict diagnostics stop compilation in both origin profiles.
Independent Yosys analysis finds two coarse cell-level SCCs; after mapping
only their cones and optimizing, zero SCCs remain. Full bit-blasting timed
out without a verdict. No scalar-feedback diagnostic is waived and no
functional CPU refactor is justified solely by the coarse report.

The dependency-ordered completion plan is `completion-plan.md`. In particular,
native policy lifetime must include upstream fabric ownership, not only the
route and endpoint holds. Genuine producer pause/drain, descriptors,
cache/reservation/device synchronization, physical protection, approved remote
integration and Linux gates remain open. Native activation remains refused.

### Debug-Issue Source Exclusion And Registration

The source audit found that debug-mode issue was not distinguished at LSU
capture. The existing `ex_stage` debug signal now reaches the LSU encoder;
debug-issued operations receive unknown origin irrespective of effective
privilege. The context is explicit in the encoder API, with no implicit trusted
debug default. Existing queued origins do not change on later debug transitions.
No native service binding or activation is added.

`storamic-debug-12/origin-r1` passes 54 positives and 55 rejecting oracles:
28 profile checks (all 16 privilege/virtual/debug combinations), shim 37
checks each off/on, queue 76, plus existing cache/adapter cases.
Fresh `storamic-cpu-07/elab-r5` passes off/on full hierarchy and unsupported
profile rejection. Runtime CPU/debug and configured strict scheduling gates
remain open.

The platform tests also exposed missing checkpoint sources in the testharness
Makefile and a package-after-module order in `Flist.storamic`. The two lists now
match at 23 entries with packages first. Seven Storamic platform tests and
typechecking pass. The full platform unit run records 291 passes, one skip and
one unrelated AI-overlay package/DTS consistency failure; no user-owned AI
artifacts are regenerated.

Debug exclusion adds only one local encoder qualifier in the existing
configuration-constant origin branch. There is no new state, tag width, clock,
reset, memory, pipeline stage, ISA/CSR, DTS range or Linux capability.
Default-off netlist equivalence, mapped timing/power, DFT and native debug/
policy synchronization remain unqualified. Actual configured nonsimulation
gates were interrupted without final invocation receipts. Eleven formal tasks
have individual PASS statuses; the complete 17-task suite and synthesis have
no final verdict. They did not execute the unsafe shared-cleanup simulation
smoke and do not qualify full aggregate/compliance.

### CPU Interpreter Diagnostic Follow-Up

The full-configured CPU interpreter attempt `storamic-cpu-interpreter-13/exec-r4`
remains incomplete, alongside the archived CXXRTL compilation timeouts. No
configured CPU instruction/debug execution qualification is claimed.

The test-only netlist wrapper now has a default-off `IntegerDiagnostic`
parameter that disables RVF/RVD through the existing user configuration builder.
It does not replace the actual CPU, scalar LSU, queues or cache with a shim.
`startup-int-r1` completes 40 interpreter cycles, including 33 post-reset
cycles, in each origin mode without an assertion failure. Its overall receipt
remains incomplete for qualification, with startup success reported separately;
it has not established full program completion or configured FPU behavior.

Generated RTLIL reuse now requires a recorded artifact digest and matching
source/wrapper/profile identity. Legacy receipts without that digest cause
regeneration rather than unverified reuse. The startup probe cannot satisfy the
normal program gate: that still requires completion, all five writes/four reads
and the rejecting origin oracle. These changes are MIT test/helper changes
only; no production state, timing path, PMA/PMP, DTS or capability changes.

### Configured CPU Instruction Execution

`storamic-cpu-interpreter-13/configured-execution-r1` passes the complete
six-case configured-target interpreter matrix: origin transport off/on,
response delays 0/16, four successful programs and two rejecting origin
oracles. The real configured `cv64a6_imafdc_sv39` CPU, CSR, scalar LSU, queues,
WT cache and FPU are retained. Each positive reaches software completion with
all five writes/four reads, including M/S/U and MPRV with MPP=S. No CPU
privilege or LSU/cache implementation is substituted by the host fixture.

The collector verifies source/ROM/model/script/log artifacts and consistent
source/tool/program identities, and requires full-profile generation receipts
for both CPU models. Four rejecting collector checks refuse partial, startup,
integer-only and out-of-workspace inputs. A separately altered RTLIL copy is
rejected before tool invocation; the original model remains unchanged.

Earlier interrupted/full-C++ attempts and the insufficient 1,000-cycle delayed
integer run remain archived. The configured delayed cases use the original
5,000-cycle budget and complete. Zero-initialized two-state interpretation does
not qualify four-state reset behavior, the FPU instruction set, default-netlist
identity or the unresolved strict Verilator scheduling gate. Real CPU debug
entry/exit and adversarial queued mode transitions remain open. Additional
MPRV coverage is recorded below. CPU AXI response delay is not native flash recovery qualification.
Native checkpoint admission remains refused.

### Extended MPRV Instruction Execution

`storamic-cpu-schedule-14/extended-execution-r1` passes six configured CPU
cases: origin off/on at response delays 0/16, with four successful programs
and two rejecting origin oracles. Every positive completes seven writes/six
reads. The added phases execute in M while MPRV selects MPP=U and MPP=M;
the earlier MPP=S phase remains. The same genuine configured CPU models are
reused with verified source, wrapper, RTLIL and tool identities.

The optional test-only host mode and firmware metadata require the extended
counts and all expected data bytes. The original default firmware is
byte-identical, its five-write/four-read gate remains separate, and a current
default-host execution passes. Six generator tests and nine collector tests
pass; the latter reject old counts, missing cases/model origins, disabled
extended checks, integer diagnostics and mismatched model sources.
A separate wrong-MPP=U oracle also rejects at the named third-write/two-read
observer. Its two complementary assertions retain the original `!failed`
contract while identifying that phase. An earlier collection attempt could
not obtain counters from the assertion-aborted VCD and remains archived,
not promoted.

These are two-state instruction/provenance results, not complete MPRV,
four-state reset, FPU ISA, debug, native, physical or Linux qualification.
Fresh strict Verilator diagnostics on frozen `snapshot-r6` still fail with
11 errors off and 12 on. A narrow workspace-only CSR isolation experiment
does not change those counts and supplies no basis for a production RTL fix.
That MPRV extension makes no production RTL, clock, reset, timing path, config,
DTS or capability changes.

### Configured M-Mode Debug Round Trip

`storamic-cpu-debug-15/debug-execution-r1` collects four full configured CPU
programs and two rejecting debug-origin oracles, origin off/on and response
delays 0/16. Each positive completes six writes/four reads, including three
debug writes/two debug reads and two CSR-value checks. Firmware reads the real
DCSR/DPC, updates DPC architecturally and executes DRET; post-return traffic
must carry the M origin. No CPU state is forced by the fixture.

The failing frozen baseline enters debug and saves DPC but fetches mtvec
instead of the halt vector. A workspace-only priority correction predicts
and restores the debug fetch and full round trip, then lands in
`core/fetch_B/g6lc_fetch_pkg.sv`. Debug redirect now wins its simultaneous
exception. Other non-debug priority behavior is exhaustively unchanged.
The corrected formal contract passes safety/induction and all nine covers;
the original selector rejects the new unrestricted combinatorial proof.

The first off/zero execution and the platform lint/synthesis invocation were
interrupted without final verdicts. A fresh off/zero retry completes; its
successfully generated, identity-pinned CPU model is linked separately by the
collector. The incomplete execution is not counted as a successful case.
The platform invocation is not an aggregate pass. Fresh strict scheduling
still fails with 11 errors off/12 on.

Scope is two-state M-mode external-request debug only. S/U/debug-MPRV,
single-step/breakpoint, virtualization/SMT and adversarial queued transitions
remain unqualified. No new state/clock/reset, native provider, PMA/PMP rule,
CSR encoding, DTS or capability is added. The existing selector priority
changes; physical timing/PPA and full aggregate/compliance remain open.

### Supervisor/User Debug Round Trips

`storamic-cpu-debug-privilege-16/collected-s-r1` and `collected-u-r1` pass
independent origin off/on, delay 0/16 matrices: eight complete programs and
four rejecting debug-origin oracles in total. Each positive retains all six
writes/four reads, debug three/two and two CSR checks. Test firmware installs
an unlocked all-address PMP entry, sets MPP/MEPC and executes real MRET into
S/U before requesting debug. DCSR must save S/U, DPC must point into that
entry, debug data remains unknown and post-DRET data must regain S/U tags.
No internal CPU state is forced; the configured FPU remains present.

The 2,000-cycle delay runs stop short, with two CSR checks and all debug data
checks complete. Their checkpoints trail the prior M run by about 536
cycles, matching added PMP/MRET setup. Unchanged 3,000-cycle retries pass.
The S origin-off zero-delay run hits its wall-time limit; complete
1,000-cycle zero retries pass for both S/U. Initial receipts remain archived;
failed/timeout cases are not counted.

Default M ROM bytes remain identical; the new host's M regression and the
legacy six-case collector both pass. Forty-one Python tests, seven platform
checks, typechecking and the ten-file MIT/source audit pass. All CPU inputs
and the full-CPU wrapper match the prior frozen identities.

This pass changes verification only: no production RTL/config/protection,
clock/reset/state, CSR/DTS capability, PMU/scan or silicon timing/PPA change.
PMP setup belongs to the fixture, not a production permission relaxation.
Evidence remains two-state external-request debug, not complete debug/ISA
qualification. Queued transitions, combined debug/MPRV, breakpoint/step,
virtualization/SMT, strict scheduling (11/12), native providers, physical,
aggregate/compliance and Linux gates remain open.

### Pending Firmware Traffic Across Debug Entry

`storamic-cpu-debug-queue-17/collected-r1` passes 20 configured CPU cases:
14 full six-write/four-read programs and six rejecting debug-origin oracles.
M covers AW/W/B holds, origin off/on and read delays 0/16; S/U add the
origin-enabled B boundary at delay 16. Each hold lasts 192 cycles, triggered
by actual offered/accepted firmware traffic. DCSR/DPC, unknown debug traffic,
DRET, resumed origins and all original counters remain checked.

Read-only Yosys output aliases expose actual CPU debug mode and protocol
signals after flattening the pinned CPU and verification host. They do not
drive stimulus, privilege or authorization. The collector permits the exact
instrumentation command list only, rejects forcing commands even with a
recomputed script digest, verifies all artifacts and samples pre-edge
handshakes against post-edge debug transitions.

Four zero-delay M AW/W cases complete the original response before entering
debug. Delayed-read M AW/W cases instead enter with the original address/data
still held, retaining firmware origin. All M/S/U B cases enter before the
firmware response. Total: ten actual pending-entry crossings, four observed
drain-order cases. The zero-delay observation is not a universal pipeline
drain rule. No RTL change follows from this interleaving difference.

Six named RTL origin oracles reject; six enabled-crossing trace oracles also
reject the false rule that live debug state relabels the prior transaction.
The latter are trace predicates, not RTL semantic mutants. Fifty-seven
Python tests, seven platform checks, typechecking and the nine-file MIT/
identity audit pass. CPU inputs, models, original host and wrapper remain
unchanged. No new production state, clock/reset, timing/PPA, scan/PMU,
PMA/PMP/config/CSR/DTS capability or native provider is introduced.

This remains two-state, tested-stage/profile entry evidence only. Debug
transactions pending across DRET, combined debug/MPRV, other queue classes,
breakpoint/step, virtualization/SMT, strict scheduling (11/12), native policy/
writer/synchronization, physical, aggregate and Linux gates remain open.

### Debug-Issued Response Across DRET

`storamic-cpu-debug-return-18/collected-r1` passes 18 configured CPU cases:
12 complete programs and six rejecting named debug-origin oracles. All M/S/U
profiles cover origin off/on and read delays 0/16. A separate firmware/host
gate requires seven writes/four reads, debug four/two and two CSR checks;
none of the earlier six-write gates or images changes.

The new debug write is issued after the final verification load/fence and
before DPC update/DRET, avoiding a test-created same-address read dependency.
Its response is withheld for 384 cycles. Actual read-only CPU-mode observation
confirms DRET occurs between that write's W handshake and B handshake in
every positive case. Its captured debug origin stays unknown; resumed traffic
has the expected M/S/U origin. Six enabled false-live-return trace oracles
reject relabeling that prior debug transaction as trusted firmware.

The collector checks firmware-generation metadata, exact seven-write counts,
complete profile coverage, canonical read-only scripts, original CPU model/
generation/source/tool identities and instrumented-netlist/VCD hashes. The
six RTL origin oracles reject the deliberate wrong expectation at the target
debug AW; the return-direction trace oracles are separate counterfactual
checks, not RTL semantic mutants. Seventy-six Python tests, seven platform
checks, typechecking and a scoped 12-file MIT/source audit pass. The preceding
queue corpus, original CPU inputs/models, hosts and wrapper are unchanged.

No production RTL/config/state/clock/reset, timing/PPA, scan/PMU, PMA/PMP,
ISA/CSR/DTS or native provider changes. This is two-state response-ownership
evidence, not a physical timeout, universal drain rule, privileged/debug ISA
compliance, FPU instruction test or complete queue qualification. Combined
debug/MPRV, remaining queue classes, breakpoint/step, virtualization/SMT,
strict scheduling (11/12), native owners/providers, physical, aggregate and
Linux gates remain open.

### Checkpoint Writer Model24

Default-off model composition now binds the endpoint to the actual VirtIO
writer and DMA bridge, retaining external upstream/resume/provider facts.
Ten selected frozen stages pass at `storamic-all-f8d457c509b4`, including six
simulation profiles and strict synthesis/refusal proofs; both synthetic-ACK
hardware mutants reject. The original boot-fixture, off-property, deadline and
IN-direction failures stay archived. The composed default32768 deadline covers
two CRC passes; the explicit8192 timeout still requires lock and real drain.
This does not change the native/system gates above. See
[checkpoint-writer-model.md](checkpoint-writer-model.md).

### Writer Reset/Error Model25

Eleven selected stages pass at `storamic-all-208113170860`; independent
`storamic-all-3eb75e609eb6` repeats reset profiles and the original coordinator
safety/covers/oracle. At response delays 0/4/16, a real MMIO reset during
accepted OUT/save propagates one producer error without checkpoint publication,
preserves the old generation and supports explicit restore/ring reinitialization.
CSync holds for 500 cycles after copy completion until external permission.
Both dropped-error and forged-resume hardware mutants reject; source-post and
live source identities match. No production RTL correction was justified.
This is a bounded C4/C5 component advance, not native owner/cache/fabric,
power-cut, physical, aggregate/compliance or Linux qualification. See
[checkpoint-writer-reset.md](checkpoint-writer-reset.md).

### Shared DMA Ownership26

Implemented trace-backed W/address ownership, stalled AW/AR retention and
bounded credit admission in the existing shared adapter. Original RTL puts
upstream payload at DMA address 0x9000; the fix rejects unowned W while
allowing W against a visible AW without waiting for AWREADY. A signed credit
tracks WLAST preceding its offered AW. Thirteen selected stages pass at
`storamic-all-ad66348d684f`, including all six new formal queries and
composed save/restore/reset. Exact-fixture original replay rejects all seven
profiles and produces a SAT counterexample. Generic active composition is
3085 cells (+41), four memories; off/invalid remain 93/no memories, all zero
latches/SCCs. No native/provider, CPU/cache/fabric, physical or aggregate
qualification follows. See [dma-ownership.md](dma-ownership.md).

### Policy Writer27

Default-off model composition now binds the manager to actual writer pause,
MMIO seal and endpoint/DMA ownership, while upstream queue/route/maintenance
holds and all authority/provider/resume facts remain external. Ten selected
stages pass at `storamic-all-518de1685e41`; both exact-fixture wiring mutants
reject, all source/post and 22 simulator PGO identities verify. Active
composition3156 cells (+71 over writer), four memories; off/invalid93/no
memories, all zero latch/SCC. Active provider loss retains the owner and
requires explicit common reset/rediscovery in the tested recovery path;
there is no automatic provider/queue revival. See
[policy-writer-model.md](policy-writer-model.md) and the bounded
[native inventory](native-provider-inventory.md). Native C3-C6 remain open.

### CPU Retirement Defaults29

Fresh CPU28 diagnostics with the pinned repository compiler distinguish a
packed-FP representation limit from four two-port retirement latch errors.
The minimal assignment-completeness correction now passes public one-/two-port
simulation, nine formal queries and strict generic synthesis in the seven-stage
snapshot `storamic-all-c9e274ae2823`. Generic cell counts are 797/1231, with
zero memories/latches/SCCs. Original RTL rejects the unchanged public fixture
at the expected four latch errors. All 157 source identities match; nine
simulator profile-use builds verify, while two intentionally illegal config
models retain explicit no-profile refusal evidence.

The full-type prototype remains separate from the public minimal-type fixture.
The configuration sweep covers 37 packages, not 37 executing/synthesized CPUs.
No new state, clock/reset, permission or software ABI is added. The unwaived
FP-representation/defaults probe still reports 28 scheduling errors off/on;
older local-tool 11/12 counts are historical. No vendor waiver or FP disabling
is introduced. C0, native providers/cache/fabric, physical, aggregate/compliance
and Linux gates remain open. See [cpu-commit-defaults.md](cpu-commit-defaults.md).

### Native C2 Topology And Source Closure30

The `native-c2` stage now builds the full `ariane_testharness` from a
frozen, manifest-hashed source tar uploaded per run (no shared build tree),
with Verilator/gcc/libfesvr identities recorded. Qualifying run
`storamic-84f9f5d16c0b` (runner exit 0, verdict pass) covers the bounded
profile: primary probe-on and probe-off C2 firmware with exact
`STORAMIC_C2_TOPOLOGY slv=3 mst=11 idx=10 idw=4 idws=6` and
`STORAMIC_C2_NATIVE` counts (probe-on `src_ok 9/14`, probe-off `0/0`,
identical functional counts, `max_lid=1`), IO-role virtio positive and
negative (port-2 `m2_aw=m2_ar=0`, `beats2>0`, negative tohost=16), a
default-config elaboration with no `i_storamic_route`/monitor instance, and
mutants m1–m5 all rejected — m5 is a derived-width monitor `LocalIdWidth`
mutant (`floor(log2(max_lid))`=0) killed by `ar_unmatched`.

Port-1 debug-SBA native traffic is now exercised. A real DMI System Bus
Access probe lives in `preload_aware_dtm_t::reset()` (`g6lc_tb.cpp`,
armed by `+storamic_sba_probe`): it reads `sbcs`, requires `sbversion==1`
and `sbaccess64`, then issues one SBA read and one SBA write through
`dm_top` (`sbcs`/`sbaddress0/1`/`sbdata0`, 64-bit `sbaccess=3`) targeting
the reserved, unserved Storamic window (`0x50008000`/`+8`), and prints
`STORAMIC_SBA_PROBE reads=1 writes=1 rd_sberror=0 wr_sberror=0`. The SBA
cases (`c2-po-sba`, `c2-qf-sba`) and mutant `m6-trustedmaster-sba` run
**without** `+debug_disable`: that plusarg gates `debug_req_core` to 0 in
`ariane_testharness.sv`, so fesvr `producer_thread()`'s `halt(0)` spins
forever and `htif_t::run()`→`reset()` is never reached — the earlier
"fesvr does not dispatch the hooks" reading was wrong; DMI itself is live
through `SimDTM`→`debug_tick` regardless. With debug enabled the probe
fires and the run still reaches `SUCCESS` via the independent
rvfi/tohost exit; fesvr's tohost polling only touches non-window
addresses, so port-0/port-1 Storamic counts stay exact
(`p1_ar=p1_aw=m1_ar=m1_aw=1`, `done_w=11 done_r=19`, `err_resp=4` — two
firmware plus two SBA DECERR — `src_ok` unchanged at `9/14` probe-on and
`0/0` probe-off, `pending=0 violations=0`). `rd/wr_sberror` read 0
because `dm_sba.sv` maps bus-error responses to `sberror` only for
invalid `sbaccess>3` (bus-error→`sberror` is an explicit TODO), so the
AXI DECERR is scored by the monitor but invisible to the DMI field. The
`-DSTORAMIC_DELAY_EARLY` spin ELF is retained: the probe's multi-step DMI
sequence runs on fesvr's producer thread concurrent with the sim and
needs the firmware to stay alive past tohost-exit. Mutant m6 is killed
non-vacuously (`source_ok_value` fatal with the SBA line present), not by
a port-0-only fatal. Route component
sim 12/12 and formal 4/4 pass at `storamic-a3b5c579d314`; the remote unit
suite passes 19 files/235 tests at `storamic-unittests-dbd29dbb5935`.

A `native-c2-wide` stage (`run_native_c2.run_wide`) extends C2 past the
bounded profile. **A1 latency:** a `` `G6LC_XBAR_LATENCY`` `` bench knob
(`` `ifdef`` → `axi_pkg::xbar_latency_e'(...)`, default `NO_LATENCY`,
byte-identical) sweeps every other `xbar_latency_e` member; all six modes
reach `SUCCESS` with baseline-identical window counts and the monitor stays
latency-agnostic (`max_outstanding ≤ MaxMstTrans`). **A2 targets:** a
`STORAMIC_C2_PROFILE` line fingerprints the elaborated `C2_CLUSTER_CFG`
(`ooo/harts/cores/l2/l3/rvh/wt/ckpt/supported`) per case so a mis-selected
`make target=` cannot pass silently — this caught a real plumbing bug:
`base_env` pinned `TARGET_CFG` to the baseline, so `ifndef TARGET_CFG` never
took `target=` and every wide target elaborated the baseline package while
the C++ `G6LC_TB_*` defines still grepped `$(target)`; `ensure_model` now
aligns `TARGET_CFG` with the requested target. That same plumbing bug —
not a `g6lc_tb.cpp` hierarchy gap — was the earlier `no-existing-flow`
reading: with `TARGET_CFG` pinned to baseline the SV side elaborated the
baseline package (no SMT/cluster generates) while the C++ `G6LC_TB_*`
defines still grepped `$(target)`, so the public-signal macros referenced
members absent from the baseline hierarchy and the tb C++ failed to
compile. Once `TARGET_CFG` tracks `target=`, all four alternate targets
build and qualify: `g6lc64_smt2` (`harts=2 l2=1`), `g6lc64_smt2_l3`
(`harts=2 l2=1 l3=1`), `g6lc64_server_math` (`cores=2 l2=1 rvh=1`,
HwPrefetch) and `g6lc64_ooo` (`ooo=1`) each run the c2 firmware probe-off
to `SUCCESS` with `p0==m0`, `done==m0`, `src_ok=0/0`, `pending=0
violations=0`, and each dies `STORAMIC_C2_ORIGIN_PROBE_UNSUPPORTED`
probe-on (`supported=0` for all four — no supported-alternate probe-on-ran
case exists). **A3 port-2:** the virtio ring's `in_window` check
(`g6lc_storamic_virtio_ring.sv`) faults an out-of-window descriptor address
into `DEVICE_NEEDS_RESET` (status bit `0x40`) before any port-2 DMA — the
measured, asserted contract is tohost low byte `29` with `status&0x40`,
`m2_aw=m2_ar=0`, `src_ok=0`, `violations=0`, `pending=0`. Mutant m7 removes
BOTH that ring check and the blk `win_ok` in one mutant so nothing
downstream masks it. **Primary virtio-blk `tohost=126`:** root cause
confirmed by the new permanent `C2TR AW`/`AWV` monitor trace — the ST-025
power-cut oracle writes `CTRL_BASE+0x3000` (`0x50003000`); in the primary
role the stick RAM is system memory, so the cut clears the live array and
the next main-memory AW never completes. `storamic_virtio_blk.c` now
compiles the durability-after-cut block out under `#ifndef STORAMIC_PRIMARY`
(cut survival is the C5/C6 checkpoint flow); `virtio-prim-pos`/`neg` cases
assert SUCCESS / `FAIL_IN_DATA` tohost=16 on the probe-off primary model.
Evidence of record: `native-c2-wide` qualifying run `storamic-a6d19cf81d55`
(sims identical to `storamic-0af4518fca44`, whose only defect was a
probe-on judging order fixed in `_a2_probeon`), `native-c2` rerun
`storamic-a46b25ee1349` (verdict pass, port-1 SBA exercised, m1–m6
killed), remote unit suite `storamic-unittests-d595e36baab9` (19 files /
267 tests). Native admission stays refused until C3–C6.

### CPU Pause/Drain Provider (C4 step 1, slice C)

The `cpu-pause` stage is now a permanent registered stage
(`run_cpu_pause.py` / `tb_g6lc_storamic_cpu_pause.sv` /
`g6lc_cpu_pause_program.py`): a real configured `cva6`
(`StoramicCheckpointEn=1`, `origin_supported`) drives
`g6lc_storamic_cpu_pause` → `g6lc_storamic_axi_gate` → a bench AXI memory at
response delay 0/16. Oracles: o1 no downstream AW/AR/W valid while
`paused_o`; o2 bench memory equals an RVFI-retire committed-store reference
(`cva6_rvfi` `mem_wmask`/`mem_addr`/`mem_wdata`, AMO/SC included) sampled
while paused; o3 `error_o` never; o4 final signature identical to a
never-paused reference; a bounded watchdog reports a stuck drain with the
false term named. The program adds a 12-store-per-iteration burst (mixed
sb/sh/sw/sd to a dedicated `Data+0x600` lane set, values from the loop
counter) that saturates the `DEPTH_COMMIT=4` store-buffer commit queue so
several committed stores sit without AW-valid across a B return — the
pressure that makes the `no_st_pending_commit` drain term observable.

Two real core defects were found by this stage and fixed in `core/` (not
the bench): the **AMO-head commit orphan** (`core/cva6.sv` — `commit_stage`
asserts `amo_valid_commit_o` only under `!halt_i`, so a pause with an AMO in
`AMO_WAIT` orphaned the ack; halt now begins only when the commit head is
not an AMO) and the **`load_unit` WAIT_PAGE_OFFSET fall-through**
(`core/load_unit.sv` — a non-cacheable narrow store still speculative let a
wider same-lane load re-issue to the D$ after one cycle in the in-order
single-hart config; now holds `WAIT_PAGE_OFFSET` while
`page_offset_matches_i`). The OoO/SMT fall-through path is unaudited and
logged in `AGENTS-todo.md`; the hyp8 tree was not ported.

Evidence of record: `cpu-pause` qualifying run `storamic-a5e1324652e8`
(verdict pass; 12 positives seeds{1,7}×delay{0,16}×stall{0,24/8,48/8} all
sig `d17673a511d1877b`, 1463–2616 pauses; mutants k1–k5 all killed —
k1 o2-dirty, k2/k3 o3-error_o, k4 timeout-deadlock, k5 trap; directed
`+nopause` load_unit regression passes fixed RTL at delay 0/16 and is
rejected on the k5 copy at both, proving the defect is pause-independent).
Core-RTL regression on the same tree `storamic-72a94e83a5b7` passes all
five stages (`core-scc` 0 SCC/0 latch; `cpu-strict-pins` observed==pinned,
no new UNOPTFLAT; `cpu-origin`, `cpu-debug`, `native-c2` incl. m1–m6).
Remote unit suite totals recorded in the run receipt. This qualifies the
CPU-origin pause/drain handshake only — DMA/VirtIO/debug writers, C3/C5
composition and native admission remain open; native stays refused until
C3–C6.

## Native C3-C6 composition in the bounded profile

Scope: one hart, in-order, write-through cache, primary role, checkpoint build
(`G6LC_STORAMIC_CKPT`). Design of record: `native-composition.md`; CPU side:
`cpu-pause-provider.md` (C4 pause/drain, C5 resync on release).

What is bound, with no fixture acknowledgement:

- **C3** `g6lc_storamic_native_providers`: one discovery slot reading a real
  descriptor transaction; presence, synchronized power-good, identity,
  descriptor binding against the model geometry and resume capability feed the
  five provider facts; one policy update per mapping generation.
- **C4** CPU pause sequencer plus AXI gate, debug-master AXI gate, VirtIO
  `quiesce`/`inflight`; all three reported to the endpoint as producers.
- **C5** core resync on release (D-cache flush, I-cache invalidate, squash to
  the commit head, `commit_step_i` in the frontends) and reservation clear in
  `g6lc_axi_lrsc`; `restore_resume_safe` is computed from the owners.
- **C6** `g6lc_storamic_native_ckpt` (policy + endpoint) behind
  `g6lc_storamic_attach` with `NativeBound`; the refusal now applies only to
  `CheckpointRequested && !NativeBound`.
- **C6b** `g6lc_storamic_boot_recovery`: after a power cycle the endpoint
  comes up locked on its checkpoint and only accepts `RESTORE` with every
  producer paused, so the hart cannot issue it. The agent holds the pause,
  issues `RESTORE`/`CONSUME` on the ordinary control port, and fails closed.

Evidence of record (remote testharness, frozen snapshot, runner identity
check): see the run tags in `completion-plan.md` row C3-C6. `native-ckpt`
cases: boot, save/restore flow at response delay 0 and 2, negative firmware
oracle, debug SBA command refused at the route, presence drop, power-good
drop, hot swap to another identity, cold recovery and its negative oracle, a
VirtIO job in flight across `SAVE`; mutants n1-n8 each killed by its named
symptom.

Findings made on the way:

- `resync_squash` was used before its declaration in `core/cva6.sv`
  (Verilator accepted it, the `core-scc` slang front end did not); the
  declaration moved, and a sim-only resync trace block was removed from the
  core.
- Withdrawing the stick is caught three ways (provider facts, presence,
  captured module identity). The "synthetic providers" mutant had to freeze
  all three before a `SAVE` completed on a withdrawn stick.
- A debug-master command is refused at the checkpoint route, not by the
  endpoint policy; the oracle scores the port-1 error responses.

Still open (not claimed):

- Profiles outside the bounded one (multi-hart, out-of-order, L2/L3 caches,
  AI/APU writers) stay refused by `origin_supported`.
- Device state is not checkpointed: after a restore, software must
  re-initialize the VirtIO device (shown by the `virtio-inflight` case).
- The media under the endpoint is the flash model: persistence across the
  bench power cycle is model persistence. P0/P1 (real PHY, flash part,
  hold-up energy) and V0/L0 are untouched.
- Debug `sberror` still reads 0 for the refused 64-bit SBA access
  (`dm_sba.sv`), as recorded for C2.
- hyp8 port: nothing of C3-C6 is ported; work list in `hyp8-port-ledger.md`.

## Non-checkpoint fixes: load ordering, AI island storage, debugger error

Three defects outside the checkpoint path, each elaborated only with a
Storamic role so that builds without one are unchanged. Outside-folder edits
are listed in `hyp8-port-ledger.md` section 5a and section 4.

- **`load_unit` on in-order multi-hart builds.** A load whose page offset
  matched an older, not yet committed store that could not be forwarded (a
  non-cacheable load, or a partially covered one) was re-issued after one
  cycle and read the device or cache before the store arrived. Reproduced on
  `g6lc64_smt2` with `storamic_lu_hazard.c`: a 64-bit load of CLINT
  `mtimecmp` right after a store to it returns the old value. `LuSmtHold`
  keeps the load in `WAIT_PAGE_OFFSET` while the match can still be an older
  store and releases it once the load is the commit head and only speculative
  entries match (those are retained or younger entries that never clear).
  The out-of-order path was audited and needs no change.
- **VirtIO storage with the AI island DMA port.** Under
  `G6LC_AI_DRAM_ISLAND_PORT` the device was reported unusable. The wide island
  DMA has its own DRAM port, so crossbar port 2 now carries the Storamic DMA,
  time-shared with the APU compositor DMA when that is present. The
  checkpoint profile still refuses the island port.
- **Debugger `sbcs.sberror`.** The vendored debug module ignores SBA bus
  errors. `g6lc_storamic_dmi_sberror` at the DMI boundary reports them as
  `sberror = 2`, blocks further SBA triggers while set and clears on W1C. The
  `riscv-dbg` submodule is untouched.

Evidence: remote stage `native-fixes` (`run_native_fixes.py`): the hazard
firmware passes on `g6lc64_smt2`, `g6lc64_ooo` and the island-port baseline
with a Storamic role; the mutant that removes `LuSmtHold` is killed; virtio-blk
positive and negative cases pass with the island port, including on
`g6lc64_smt2_ai` where the island is really present; the shim is present in
every Storamic build and absent from every build without a Storamic role. The
SBA probe in `native-c2` and `native-ckpt` now requires `rd_sberror=2
wr_sberror=2 blocked_sberror=2 cleared_sberror=0` with the port-1 access
counts unchanged. Run tags are in `completion-plan.md`.

Known and left as is: without a Storamic role `g6lc64_smt2` still fails the
hazard firmware (tohost 33). That run is part of the stage as the isolation
witness and is logged in `AGENTS-todo.md` for the SMT owners.

## Checkpoint widening W0 + W1: refusal closure and single-core L2/L3 (2026-11-22)

Scope: single-hart, single-core, in-order WT core with L2 (flop tags) and L2+L3
(SRAM tags, inclusive, posted writes, write-update, L2+L3 prefetchers, CMO).
Outside-folder edits are tracked in `hyp8-port-ledger.md` section 5b.

- **W0 refusal closure (`config_pkg.sv`).** `g6lc_storamic_origin_supported` now
  requires `NrCores <= 1`, `!AiCfg.MatrixEn`, and `!ServerPrefetchEn`, closing
  multi-core, AI-island, and server-prefetcher configs until their own steps
  qualify.
- **W1 L2/L3 drain and resync (`g6lc_l2_tag`, `g6lc_l2_top`, `g6lc_l3_top`,
  `g6lc_cluster`).**
  - Bypass `AxPROT` is now captured and forwarded on `S_BYPASS_AR`/`S_BYPASS_AW`
    (cacheable line fills keep `3'b000`), so CPU control-page commands retain
    their origin across L2 and L3.
  - During pause, L2/L3 prefetchers are quiesced (`l2_quiesce_i`); once core 0
    drains, new L2 slave AR/AW acceptance is blocked (`l2_block_slv_i`) so
    in-flight L2/L3 writes, fills, and reads drain monotonically to full
    `l2_idle_o` / `l3_idle_o`.
  - On pause release, `g6lc_cluster` holds core 0 paused while L2 and L3 walk
    all sets (`0..NUM_SETS-1`, 1 set/cycle, in parallel across both flop and
    SRAM tag arrays), then releases core 0 to run its C5 L1 resync.
  - Every non-Storamic build ties the new inputs to `0` so it is unchanged.
- **Harness / runner fixes.** `run_native_c2.Ctx.__init__` now pins
  `CVA6_REPO_DIR`/`CVA6_HOME` to the extracted snapshot so `Flist.cva6` cannot
  inherit `/opt/testharness/repo`. Backfilled the 11 `RVZimop..RVZabha: bit'(0)`
  fields missed by `89d3dadd0` across the 30 older `core/include/*_config_pkg.sv`
  packages. Re-validated `storamic_tools.json` against the installed PGO
  Verilator `350e57f2` (`storamic-tools37-validate`).

Evidence: remote run `storamic-c53a18704013` (`origin-profile` +
`native-ckpt-l2l3`, runner identity check): 7/7 cases pass (`l2-flow` 128 L2
hits, `l2-oracle-expect-b` tohost 16, `l2-cold-recovery` 137 L2 hits / 1
preload, `l2-virtio-inflight` 354 L2 hits, `l3-flow` 128 L2 / 3 L3 hits,
`l3-cold-recovery` 138 L2 / 3 L3 hits / 1 preload, `l3-debug-refused` with
`sberror=2`), all 3 mutants killed (`w1-no-l2-inval` tohost 16, `w2-no-l3-inval`
tohost 16, `w3-no-l2-prot` tohost 2 with 0 commands issued).

