# Guide: SoC / tape-out readiness (cross-cutting)

For the Hyp8 FP MAC, run the `hyp8_fp_widen.ys` combinational miter as
well as the `fp_mac` pipeline bench. Require the 272 rate checks from
`desc_island` for PMU changes; a reset-only proof cannot check the quotient.
Keep module-local FO4, cross-module estimates and physical STA separate.
For MC8 see [AI and MC8 qualification](../../verif/regress/remote/hyp8/AI_MC8.md).
Check the runtime executable identity as well as the driver. Prefetch enables
are not traffic, and a firmware image is not an eight-hart boot witness.

For APU pixel ordering, run both default-off module rejection and opt-in
ShaderCore retirement checks. A leaf result does not establish primitive
order at the raster producer or memory visibility across work records.
See `docs/03_cva6_design/apu_ordered_quads.md` before integrating.
On watchdog faults, distinguish completion from quiescence: an accepted
untagged memory request may still be draining while the engine is busy.
Use the uncore `apu_cfg_t` legality gate for `OrderedQuadsEn`. Test both
residency hits and refills before treating raster ordering as integrated.
`vqfault-c479f5bfd9` covers the same ordered FS handle across eviction
and one delayed AXI read. Check the sticky PC/wave separately from fence
success; do not infer that accepted stores can be rolled back.
The DMA-only Xfer configuration must clear `OrderedQuadsEn`, scanouts and
EDID along with Venus. Retain parent device grants and DMA bounds.
For the raster depth-prefetch and fine-tile cuts, verify engagement before
claiming benefit: `DepthPipeEn` arms only on clean early-Z fragments
(`!fs_late`, no bias/MSAA, empty write queue, no coordinate hazard) so a
depth-less streaming draw legitimately reports `dpipe=0`. `TileFineEn`
repartitions ownership to 8 px tiles at `PipeCount>=4`; it keeps all eight
pipes busy but makes per-pipe FS batch counts distribution-dependent, so a
batch-count equality check is not a valid correctness gate under that mode.

This is the detailed expansion of **`AGENTS.md` section 0**, the prime directive. Unlike the four
domain guides (branch prediction, L2/L3, RAM, speculation), this guide is **cross-cutting**: it binds
*every* implementation change regardless of domain. Read `AGENTS.md` sections 0 and 4 first.

Governing idea: CVA6 is manufacturable IP. Functional correctness against the RISC-V spec (the rest of
`agents/`) is necessary but not sufficient. A feature is only complete when it also closes timing, is
config-optional, is verified + testable, is observable, is power/area/security-aware, and is documented.
**Treat every change as if the SoC tapes out in 3-6 months.** Repairing a badly integrated feature after
the SoC is frozen costs 3-10x and can move an MPW prototype from the ~$10-30k range into $100k+ and
multi-month delay.

---

## 0. The sanctioned seams (add features here, not inside a pipeline stage)

| Seam | Where | Use it for |
|---|---|---|
| **Config struct** | `core/include/config_pkg.sv` (`cva6_cfg_t`, `check_cfg`) + `core/include/cv{32,64}a6*_config_pkg.sv` | Making any feature optional and legal-checked |
| **CVXIF coprocessor** | `core/cvxif_fu.sv`, `core/acc_dispatcher.sv`, ports `core/cva6.sv:337-340` | Custom instructions / compute without touching the core pipeline or its verification |
| **Tech cells (PDK swap)** | `vendor/pulp-platform/tech_cells_generic/src/rtl/{tc_sram.sv,tc_clk.sv}`, `.../src/tc_pwr.sv` | All memory arrays, all clock gating, power/isolation cells |
| **NoC / memory port** | `noc_req_o/noc_resp_i` (`core/cva6.sv`), `core/cache_subsystem/*axi_adapter.sv`, `corev_apu/` | L2/L3, external memory, SoC integration |
| **Observability** | `core/cva6_rvfi_probes.sv`, `core/perf_counters.sv`, `core/trigger_module.sv` | Trace, PMU events, debug triggers |

For the frozen AI workload-policy compartment, open
`architecture/ai-matrix/README.md` §10–§11 before touching
`corev_apu/ai_island/g6lc_ai_policy_codec.sv` or `g6lc_ai_policy_steer.sv`.
`AiCfg.PolicyCodecEn`, `PolicyBenefitEn` and `IslandFpEn` remain off in production;
there is no production policy top instance. Standalone verification does not
promote a new GEMM dataflow. Integration must bind a real descriptor-metadata
producer and consumer, tuple limits, exact-zero authorization, per-context flush,
tile/bank/tail/address validation and island PMU strobes, then measure with real
RTL memory traffic. I3-before-I2 ordering is unchanged. The `ai-policy-codec` suite
runs Verilator through the remote proxy; its explicit
`--synth-only --yosys <existing-yosys>` mode runs local Yosys without Verilator.
Native-trace replay and future-array scheduling gains are not hardware MAC/s;
use each matching synthesis/formal report for its area/assertion counts.

For the experimental AI timing overlay, see
[AI-island timing and ownership](../../docs/03_cva6_design/ai_island_hyp_timing.md).
The r31–r39 caller check exposed an inactive GEMM skid capturing descriptor
responses from a broadcast AXI response. Request selection and response
qualification must describe the same owner; buffering changes when a client
can accept data even when its functional state is idle. The recorded local
FO4 values remain structural screening, with incomplete composition across
generated arithmetic levels, rather than physical timing evidence.

The r40/r41 follow-up repeats focused gates (completed-result oracle,
policy caller, 16 remote cases), adds a cancellation regression (stale
multiplier completion after abort), and leaves the aggregate gate open.
Source record: `analysis/subcode-gemm-r40-r41-plan.md` and
`subcode-gemm-r40-r41-results.json` in the AI overlay. No physical
synthesis, DFT, area or power qualification is claimed.

Rule of thumb: if a change forces edits deep inside `issue_read_operands.sv`, `scoreboard.sv`, or a
cache controller, ask whether it could instead live behind CVXIF or a config gate. The core pipeline is
the most expensive place to re-verify.

---

## 1. Synthesizability & timing closure (highest priority)

**Code reality.**
- Single reset strategy: **asynchronous, active-low**, `always_ff @(posedge clk_i or negedge rst_ni)`
  — pervasive (131+ occurrences), canonical example `core/cva6_fifo_v3.sv:207-213`.
- Strict `always_ff` / `always_comb` separation is the house style; do not mix.
- The **only** sanctioned latch in the design is inside the ICG cell `tc_clk_gating`
  (`vendor/pulp-platform/tech_cells_generic/src/rtl/tc_clk.sv:47-49`). Do not introduce `always_latch`.
- Sim-only constructs (`initial`, `assert`, `$fatal`, delays) are fenced with `//pragma translate_off`
  / `//pragma translate_on` — e.g. `core/cva6.sv:1884-1889`, `tc_clk.sv:113-117`.

**Do.**
- Keep combinational cones short; pipeline complex new units (FPU-like, vector, accel) instead of
  extending a critical path. Note any new critical or high-activity net.
- Reuse `clk_i`/`rst_ni`. A new clock or async reset requires explicit CDC and reset-synchronizer
  analysis and review — it is not a casual addition.

**Don't.**
- No `initial`-block logic, `force`/`release`, `#delay`, or unbounded loops in the synthesizable path.
- No new `always_latch`; no combinational feedback; no gated clock built by hand (use `tc_clk_gating`).

---

### AI scalar/native-format readiness snapshot

`architecture/ai-matrix/numeric-formats-datapath.md` and the root implementation /
test maps separate the landed software and scalar primitive from array work:

- `g6lc_ai_fp_mac` + `g6lc_ai_fp_pkg` have exact FP8/FP16/BF16 widening and serial
  FP32 RNE multiply then add (no FTZ, fusion or reassociation). **Measured scalar
  only:** FpPipeRegs 1/2/3/5 give accept-to-visible latency 4/6/8/12 and initiation
  interval 6/8/10/14 cycles. Do not multiply this into a floating-array rate.
  Generic synthesis reports 8,234 cells / 428 sequential / zero latches and zero
  cells disabled; 17 widening properties + 8 control assertions (12-step control
  bound) are not induction, full arithmetic proof, physical area or STA. Remote scalar tests
  retain an audited existing-vendor lint baseline, not blanket lint closure.
- `ai-native-eval` is host/B3 functional interop, not guest execution or RTL
  timing. `ai-desc-formats` verifies helpers **and the actual descriptor engine**:
  illegal modes fail before operand fetch; legacy INT + EW=1 uses effective INT4
  for both grant and GEMM handoff. The parse guard is small combinational logic,
  with no added state, clock, reset, DTS or capability. Live grant/PE masks are
  still 3 (INT8/INT4); software fixtures and the default-off scalar primitive do
  not establish floating GEMM or ISA F/D conformance. This increment adds neither
  fused requantization nor non-GEMM arithmetic; existing spine operations are unchanged.
- Software safety covers invalid C/done destinations, device-overlay rejection
  and sticky completion errors. Floating GEMM loaders/array integration and
  full-system grant validation are still required. For stateful FP integration,
  audit `testmode_i` through the wrapper/vendor boundary; a port alone is not
  scan/ATPG closure. No new clock/reset domain is claimed.
- **Open sign-off blockers:** prior full-core `alu` range-select and issue/commit
  declaration-order errors; two moved-core-type branding failures; DFT/test-mode
  audit, PDK STA, physical area/power and full compliance. Package/standalone
  greens and recorded historical SoC runs do not constitute a fresh full-SoC pass.

## 2. Configuration & parameterization

**Code reality.** Every module elaborates against one `config_pkg::cva6_cfg_t CVA6Cfg`; feature bits
and enums (`cache_type_t`, `bp_type_t`, `vm_mode_t`) gate everything (see `AGENTS.md` section 4 table).
Legality lives in `check_cfg(...)`. 13 target packages instantiate concrete configs
(`core/include/cv{32,64}a6*_config_pkg.sv`).

**Do.**
- Add a `cva6_cfg_t` field for the feature; add a `check_cfg` assertion for its legal range and for
  mutual-exclusion with incompatible features (pattern: `CvxifEn` vs `EnableAccelerator`,
  `core/cva6.sv:850-852,1886`).
- Default the field **off** so minimal configs still elaborate and synthesize. Pass structural types
  via `parameter type ...` injection.
- Document the field's area/power/timing impact where it is declared.

**Don't.** Hard-code sizes, addresses, or feature enables in a module — it forces a full-core
re-verify and re-synth and defeats minimal-config builds.

---

## 3. Verification, compliance & DFT (in lockstep, never after)

**Code reality.** Verification tree under `verif/`: `verif/core-v-verif/` (UVM env + libs, incl.
`lib/sim_libs/cluster_clock_gating.sv`), `verif/regress/`, `verif/sim/`, `verif/tb/`, `verif/tests/`,
`verif/env/`. Scan/DFT is already threaded: register files take `test_en_i` (tied `1'b0` in-core,
`core/issue_read_operands.sv:924,940,986,1002`); FIFOs take `testmode_i` to bypass the clock gate
(`core/cva6_fifo_v3.sv:29`); the ICG cell exposes `test_en_i` (`tc_clk.sv:41`).

**Do.**
- Add directed tests and coverage for the feature; keep the RISC-V compliance regression green; update
  formal properties if the touched block has them.
- Propagate `test_en_i` / `testmode_i` through any new stateful logic so scan chains and ATPG coverage
  are preserved. Plan MBIST for any new SRAM instance.
- Run gate-level / power-aware checks after synthesis for anything non-trivial.

**Don't.** Merge RTL "to be verified later." Post-synthesis or on-silicon bugs are the most expensive
class of defect.

---

## 4. Physical-design / backend friendliness

**Code reality.** The PDK-swap boundary is `tech_cells_generic`: `tc_sram.sv` (SRAM macro), `tc_clk.sv`
(ICG/mux/buffer), `tc_pwr.sv` (power/isolation). The clock gate carries an `IS_FUNCTIONAL` parameter
(`tc_clk.sv:31-37`): `1` = required for function, `0` = power-only and may be mapped to a feedthrough.

**Do.**
- Route every memory array through `tc_sram` and every gate through `tc_clk_gating`; a foundry swaps
  these for compiled macros / library cells.
- Give large blocks (vector unit, matrix engine, accelerator) their own placement region, clock-gate
  enable, and power-domain plan. Keep hierarchy clean (sparing use of `keep_hierarchy`).
- Watch fan-in/fan-out; flag routing hotspots; establish an early synth→timing feedback loop.

**Don't.** Instantiate raw flop arrays for memories, bake a specific vendor cell into RTL, or create
wide high-fanout broadcast nets across the core.

---

## 5. Ecosystem & software compatibility

**Code reality.** The SoC-visible contract is the `.dts` ↔ config ↔ spec triple (`AGENTS.md` section 6).
CSRs live in `core/csr_regfile.sv`; ISA discovery is via config bits → `misa`/ISA string. Custom compute
belongs on **CVXIF** (`core/cvxif_fu.sv`, `core/acc_dispatcher.sv`).

**Do.**
- Give any new instruction/CSR a real encoding and a discovery mechanism; update the `.dts` bindings and
  note OpenSBI/Linux/toolchain (GCC/LLVM)/debugger impact.
- Keep new behavior behind a capability/config bit so existing binaries do not break.
- Prefer CVXIF for custom extensions; publish the opcode/behavior/discovery if it is bespoke.

**Don't.** Add opcodes or CSRs that silently change decode, or that require firmware/DT changes without
documenting them.

---

## 6. Debug, trace & observability

**Code reality.** RVFI probes `rvfi_probes_o` (`core/cva6.sv:336`) built by
`core/cva6_rvfi_probes.sv` / `core/cva6_rvfi.sv`; debug via `debug_req_i` (`core/cva6.sv:334`) and
`core/trigger_module.sv`; PMU in `core/perf_counters.sv`.

**Do.** Expose new architectural state to RVFI; make new units visible to debug triggers; add a PMU
event for the feature; keep exception and mispredict/flush paths precise.

**Don't.** Add hidden state that trace/debug cannot observe — it becomes un-diagnosable on silicon.

---

## 7. Power, area & security

**Do.** Budget area/power from early synthesis reports; add functional clock-gating (and power-only
gates with `IS_FUNCTIONAL==0`), retention/isolation cells via `tc_pwr` for new domains; honor the
protection model (PMP `core/pmp/`, PMA/region rules validated in `check_cfg`) whenever a change touches
memory permissions, address masking, or privilege.

**Don't.** Leave a new block always-on, or bypass PMP/PMA checks for a "fast path."

---

## 8. Documentation & reproducibility

**Do.** Update `docs/03_cva6_design/` (pipeline docs), this or the relevant `agents/guides/*` file, and
any synthesis/P&R constraints or scripts. Record the area/power/timing impact so physical-design,
software, and verification partners can integrate without rediscovery.

---

## Practical workflow when adding a feature

1. **Model first** — behavioral/FPGA prototype to lock semantics.
2. **Config-gate** — add the `cva6_cfg_t` field + `check_cfg` assert (default off).
3. **RTL at a seam** — implement behind the gate; prefer CVXIF/`tech_cells_generic`; keep `always_ff`/
   `always_comb` split and the async-active-low reset.
4. **Verify + DFT in parallel** — directed tests, compliance regression, coverage/formal; thread
   `test_en_i`/`testmode_i`; plan MBIST for new SRAM.
5. **Observe** — RVFI probes + PMU event + debug-trigger visibility.
6. **Synthesize early and often** — fix timing/area incrementally; note critical/high-activity nets.
7. **Ecosystem** — `.dts`/OpenSBI/Linux/toolchain in step; capability bit for new instructions.
8. **Document** — design docs, guide, constraints; record area/power/timing.

## Cost-driver quick reference

| Anti-pattern | Consequence |
|---|---|
| Hard-coded values vs `CVA6Cfg` | Full-core re-verify/re-synth; +30-100% eng time |
| Broken module boundaries / stage coupling | Timing-closure and floorplan pain, extra P&R spins |
| Verification/compliance/DFT skipped | Late (post-synth / silicon) bugs, very expensive |
| High fanout / long comb paths / no early synth | P&R respins, larger die, worse power, un-routable |
| New instr/CSR w/o encoding, discovery, docs | Breaks OpenSBI/Linux/toolchain; software delay |
| Over-scoped OoO / wide vector / heavy speculation | 3-10x effort, project risk |
| Advanced node without PDK access / analog plan | Mask cost blowup, design won't close |
| Undocumented changes | Communication overhead, repeated mistakes |

## Invariants (must remain true after any edit)

- Minimal configs still elaborate and synthesize; the feature is off by default.
- No new latch (outside `tc_clk_gating`), no new clock/async-reset without CDC review.
- All memory via `tc_sram`, all gating via `tc_clk_gating`; `test_en_i`/`testmode_i` preserved.
- Compliance regression green; new directed tests + a PMU event + RVFI visibility present.
- `.dts` ↔ config ↔ spec remain aligned; new instructions gated by a discoverable capability bit.

Storamic writer-model example: actual VirtIO job/error and DMA observations may
be composed with a checkpoint endpoint, but external CPU/cache/fabric/provider
and resume acknowledgements must not be synthesized from local idle wires.
Keep DMA pause distinct from the MMIO control seal; let accepted jobs finish
before the real store flush. See
`../../g6lc_storamic/architecture/checkpoint-writer-model.md` for selected
proof/simulation/synthesis evidence and all still-open native/silicon gates.

The reset/error follow-up explicitly exercises cancellation through real MMIO,
requires one error without false checkpoint completion, and rebuilds guest/
device queue state after restore. Test resume refusal at CSync after copy
completion, not only during an inherently busy copy. Keep external providers
external; successful uncached-model tests do not supply cache/coherence or
physical qualification. See
`../../g6lc_storamic/architecture/checkpoint-writer-reset.md`.

The DMA ownership example adds another integration obligation: an AXI
arbitration change cannot abandon stalled VALID offers or reassign tagless W
to a new master's AW. Track accepted/visible address ownership and capacity,
and test slaves with independent AW/W acceptance and legal VALID-dependent
READY. The correction adds eleven scalar common-clock flop bits and 41 generic
active-model cells, no array/domain/stage; strict synthesis reports zero
latches/SCCs. It does not close physical timing/power or scan/ATPG. See
`../../g6lc_storamic/architecture/dma-ownership.md`.

Policy/writer27 supplies model orchestration, not native providers. The
existing manager's state and writer share clock/reset/test seams; the wrapper
adds no bespoke state/domain/stage. Generic active cost is +71 cells, no
additional memories, zero latch/SCC. Inactive status and illegal-model
admission are explicitly refused. Full timing/power/scan/aggregate and native
identity/cache/fabric obligations remain open. See
`../../g6lc_storamic/architecture/policy-writer-model.md`.

### APU primitive delivery checks

Exercise `APU_RAST_SCALE=1` via `verif/tb/apu/run-apu-rast.sh` on the
harness. Compare equal widths and report active owners as well as cycles.
The 32x32 target only exercises four of eight owners. Use a separate
multi-primitive backpressure case to validate `PrimEarlyEn`; a single
covering triangle cannot certify retries. Check same-edge full pop/push,
end-of-batch delivery, clip lifetime and faults before promoting any preset.

For pixel streaming, run the indexed two-instance raster case as well as
the spatial sweep. A new combiner write must not mask a previously accepted
varying response. Check shared and dedicated apertures, held request and
color payloads, helper suppression and final drain. Timing review points:
queued edge selection into the casts, shared color pack into the combiner
and request selection into the aperture. The contexts are local registers,
not new SRAMs or clock domains. No ISA, device-tree or capability change.

For `DepthPipeEn`, drive a dedicated early-Z draw (`+scale_depth=1`, plain
`depth_test`, no `fs_late`/bias/MSAA) and read `dpipe=`/`rcache=` on
`STREAM_PIPE`; the plain spatial sweep has no depth attachment and reports
zero. Confirm `S_DZ_RD` consumes prefetched/cached hits and `S_FIN_OK/BAD`
drain `!dpipe_busy`. For `TileFineEn`, run the spatial sweep at
`RastPipes=8` (including `TileBufEn=1`) and require `active=8` on 32x32
plus bit-exact 97-case corpus and `case14` batch-split parity (presentation
and commit in `S_FLUSH`/`S_VS_ISS` must stay decoupled so a closing launch
gate never strands `shv_q`). For `RopBlendEn`, `BatPipeEn`, `TileRcacheEn`
and `ExtDmaChannels`, exercise `+scale_blend=1`, `+scale_batches=1`
(`consumer_barrier_cyc=0`), `tb_apu_cfg_throughput`, `Flist.apu_soc` lint
on `g6lc_apu_sys_mc`/`g6lc_apu_sys`, and Yosys `check -assert` + zero-latch
checks (`snoop*_pend_i` on `g6lc_apu_tile_rcache` must stay purely
registered so ready-to-hit cones never form combinational loops).

For `sv-timing` 8-FO4 screening across Venus APU + DisplayPort (`corev_apu/apu/`
and `corev_apu/dp/`), run `sv-timing analyze --package-mode packages --target-mhz 5000`
(`8.0` FO4 @ 20 ps, 0.2 margin, 0 skipped files): never introduce blocking
`automatic` locals inside monolithic `always_ff` FSMs (`APU-PT-01`), keep
`g6lc_apu_apmem` unpacked-port `rq_v` classification inside pure `function
automatic` helpers (preserving Verilator evaluation order), keep `g6lc_apu_rop_blend`
registered across `Blend0/Blend1` so `u_rop_blend` never stitches combinationally
into `g6lc_apu_rast`, and verify DisplayPort (`verif/tb/dp/run-dp-tx.sh`, 50/50
checks) alongside `verif/regress/opensbi-linux-boot.sh` (Venus-only runs in the
OpenSBI root domain at MMIO `0x40001000`, PLIC 9, with zero firmware-hart
domain split). To stage and verify the Venus APU + DisplayPort closure in the
`hyp8` redesign workspace (`build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4`),
run `python corev_apu/apu/tools/stage_hyp8_apu.py --sync && python corev_apu/apu/tools/stage_hyp8_apu.py --check`
and lint `Flist.hyp8_venus_dp` with `-Werror-PINMISSING -Werror-IMPLICIT` across
scalar (`g6lc64_hyp8`), SMT2 (`+define+G6LC_HYP8_SMT2`), and multicore
(`g6lc64_hyp8_mc`) using the hartless `ApuHyp8Venus` preset (`g6lc_apu_sys_mc`
adapts `vgsys` AXI channels field-by-field so differing `IdWidth`/`UserWidth`
never misalign packed struct fields; `r16` board closes all 6/6 DisplayPort
modules + `apmem_cluster` + `depth_pipe` (`49/83` R2R-closed `<= 8.00 FO4`) and
cuts global worst path to `45.25 FO4` / `883.98 MHz`).
