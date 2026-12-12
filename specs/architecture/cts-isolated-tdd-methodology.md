# Remote Isolated CTS-0..CTS-5 Verification & Rust 3D-Engine TDD Methodology

**Purpose.** Defines the closed-loop, test-driven architecture and execution methodology connecting:
1. The **pinned Khronos Vulkan CTS** (`specs/VK-GL-CTS` @ `vulkan-cts-1.4.6.2` = `f6a29701`) and all **31 `specs/architecture/cts-*.md`** decompositions (98 must-pass lists = **3,247,552 cases**, 762 `vkt*.cpp` source files, gates **CTS-0..CTS-5**).
2. The **isolated synchronous SystemVerilog test suite** under `verif/apu/sv/` (**1,290 proportionally distributed isolated tests**, zero `--timing`, instantiating live LibreCore APU RTL engines alongside canonical Vulkan 1.4 / Venus contract checkers).
3. The **selectable Rust reference** under `verif/apu/rust/` (`g6lc-apu-cts-ref`). Host Vulkan probes run separately from the architectural evaluator. The remote comparison checks counts and FNV-1a-64 digests, not raw frame bytes or APU driver conformance.
4. **Custom Lua 5.4 Verilator optimizations** (`verif/apu/verilator/apu_cts_isolated_perf.lua`) and compiler enhancements (`tools/verilator/src/V3Case.cpp`, `build-platform/scripts/verilator-patches/0002-v3case-64bit-table-8k.patch`) tuned from `agents/guides/AGENTS-verilator-performance.md` to maximize isolated simulation speed without altering cycle accuracy.

## Acceptance ledger for plan-96c6986262437fe2

The manifest predicts cohorts by name. A prediction, including
`LIVE_RTL_VERIFIED`, never substitutes for a checked transaction.
A synthetic error code is not a device verdict.

### Planning baseline after ordered replay

The P passes overlap the W workstreams. Equal-weight engineering estimates
are P1-P6 **56%** (75, 80, 55, 40, 50, 35) and W1-W10 **28%**
(45, 55, 50, 55, 20, 10, 0, 25, 15, 5). Use only the latter for the
broader objective. These estimates are not counts of passing CTS cases.

| Checkpoint | Target | Required evidence before promotion |
|---|---:|---|
| A: functional closure | ~45% | P1-P5 correctness, object lifetime, tile load/store and resolve, format conversion, matching stock guest model/RTL slices |
| B: scalable hardware | ~65% | P6/W5 memory concurrency and isolation, Storamic drain, pipeline and capacity sweeps with equal-work frame results |
| C: advanced graphics | ~85% | W6-W9 stock-visible matrix, RT, geometry and scheduling results plus synchronized desktop presentation |
| D: release | 100% | W10 pinned full-device QPA, Ubuntu UE and CS2 traces and all physical release gates |

Start W9 PCI discovery and queue/reset in parallel with A, followed by
DRM/KMS ownership, dma-buf/sync-fd and X11/Wayland presentation tests.
Retain all original exit criteria. FO4 reduction is not a milestone.

### Track-specific acceptance

| Track | Evidence and next acceptance test |
|---|---|
| P1 / W1 | Scanner and RTL share capability IDs. Bounded ordered pixel interlock is opt-in; public discovery remains off. Check remaining stage/type rules and actual guest discovery. |
| P2 / W3 | Plain 32-bit scalar and vector OpCopyMemory passes the wave bench. Exercise multi-row copies, phi/select and divergent execution next; opcode acceptance is insufficient. |
| P3 | High VkFormat aliases are rejected. Separate linear, optimal and buffer masks drive queries; image creation shares the tiling gate. Six byte-channel formats admit linear transfers only. Validate actual pitches, codecs and copy/readback for each path next. |
| P4 / W4 | Dynamic line width recording covers 1, 2 and 64. Compare actual raster coverage across static/dynamic state and attachment formats. |
| P5 / W2 | Native IPC exercises diagnostic submissions. Still need stock guest triage, synchronization, lifetime and reset evidence. |
| P6 / W4 / W8 | `verif/tb/apu/run-apu-tile.sh` checks eight attachments, VRS replication, box filtering, HiZ, lock and discard. Integrate tile load/store, sample storage and shader ordering before claiming render-pass behavior. Measure wave issue, outstanding traffic and frame bandwidth on the integrated path. |
| W5 | Require context isolation, replay, sparse residency, cache visibility and pause/drain stress. |
| W6 / W7 | Require actual cooperative operations and BVH traversal/query outputs, not host probes or unsupported cohorts. |
| W8 | Geometry, tessellation, mesh/task and indirect scheduling need end-to-end output and retirement checks. |
| W9 | Require stock x86 virtio-pci, DRM/KMS, dma-buf and sync-fd presentation, resize and reset. |
| W10 | Require release-profile deqp-vk QPA results, application traces and physical qualification. None follows from isolated parity. |

### Narrow subgroup wave regression

Compile `verif/tb/apu/subgroup_ref.rs` with `rustc --edition 2021` and
pass the executable path to `corev_apu/apu/tools/shader/narrow_probe.py`.
The generator validates SPIR-V 1.4 under Vulkan 1.2 before comparing the
independent Rust results with the interpreter. Use the full shwave leaf
to compare those outputs against RTL. Out-of-range relative shuffles test
the local self-lane fallback, not Vulkan-defined results.

The old binary returned the scope constant 3 for BroadcastFirst and
failed 640 comparisons across two checkers. Run `narrow-9276c6ecc7`
on `ovh_calltorch` passed all 785 cases (114,548 checks, including all
60 narrow dispatches). The operand ID and row-cache index decoders now
skip the scope word together. This adds opcode selection logic but no
registers, memories, ports, clock or reset changes. The interpreter
captures peer values before any lane retires. Divergent loops and
clustered operations still require independent tests.

`ballot-440a3a7574` extends this to 788 cases and 115,106 checks. Invoke
`ballot_probe.py` with the same Rust executable for three vote and ballot
modules. The eight- and five-invocation waves cover inclusive and exclusive
prefix counts and a vote whose vector components disagree only in word one.
AllEqual uses the existing operand type read to bound component comparison;
prefix counts mask the input to the existing population tree. This verifies
integer vectors, not floating-point equality corner cases or divergent loops.

Run `scan-8a50373add` passed 791 cases and 115,664 checks, including
273 new Rust-checked output words. The integer fold restarts at fixed
lane boundaries and selects the last prefix within each cluster. The
floating fold broadcasts the source into existing per-lane accumulators
and qualifies writes by prefix or cluster membership. The optional size
is a constant ID, not a literal. No new clocks, ports or memory arrays.
The integer prefix select and float write-enable paths need physical
review. Inputs are small exact integers; floating rounding and NaN
behavior are not qualified by those vectors.

`quad-ad562b2016` passed 794 cases and 116,300 checks. Three eight-lane
dispatches compare 312 words against Rust and the model. The optional
rotation size takes the third existing operand slot. A masked add drives
the existing lane mux; quad votes gate inactive lanes. No new clock,
reset, state, memory port, AXI traffic class, scan or DTS change. The
mask-to-mux path needs synthesis review. Full compute quads do not test
fragment helper participation or divergent control flow.

`loop-70f1d02a14` passed 797 cases and 116,456 checks. The prior model
matched peers by static PC, mixing iterations (seed 2 first result 9455
instead of 5033). Structured wave jobs now defer merge/continue labels
and yield one lane instruction per Venus budget step. The same remote
RTL matched Rust across three loops without a hardware correction.
This tests the local reconvergence policy, not universal Vulkan ordering.

### Fragment helpers

Remote `helper-39438062ae` passed 800 cases and 121,299 checks.
`ballot_probe.py` compiles `fs_helper_quad.frag` and checks 246 SSBO
words against Rust. The graphics scoreboard now reads SSBO expectations
before output records. Initial helper masks of zero, mixed and all-set
produce pre/post-demote atomic counts of 40/30, 27/20 and 0/0. Quad
participation is the local policy, not a portability guarantee.

Native fragment execution maps caller and synthetic helper bits into
screen-quad order, batches masks in windows of at most 64 records, and
marks helpers discarded for writeback. A reversed sparse input of 18
records produces 72 lanes but only 17 visible stores per phase. Missing
pixels in standalone record streams still borrow a neighbour's varyings;
duplicate coordinates in those streams are refused. Native filled triangle
draws instead form quads per primitive before discarding edge equations.
They evaluate uncovered lanes at pixel centres using the same flat,
no-perspective or perspective equations. Explicit derivatives, implicit
texture LOD and quad operations request this path. The native limit is
1,024 expanded records. Undefined reciprocal-W interpolation faults.

Before correction a one-pixel scissor returned (0,0,0) instead of
(1,2,1.5) for the three derivative channels, and overlapping triangles
faulted. Both pass in the host draw/raster tests, including opposite
windings and masked writeback. This is not RTL raster evidence.

Remote raster leaf `edge-cc37da844c` failed all eight FragCoord.w
comparisons and 355 stale RG8 rejection checks. `edge-96ccba232e`
passed 83 cases, 61,876 checks and 2,854,412 cycles after separating
inverse clip W from varying normalization and checking encoded R8/RG8
XOR against distinct destination bytes. The latter checks replace
rejection, not a count of 355 independent RTL defects. The shader stub
exposes FS input memory and ROP writes, not integrated derivative execution.

### Native logic operations

The native writeback table omitted COPY_INVERTED, shifting codes 12..14
and rejecting SET. Inputs 0x33 and 0x55 pack all four Boolean input pairs
twice: the expected result is the operation number repeated in both
nibbles. All 16 now pass. Native replay admits R8/RG8 UNORM alongside
RGBA/BGRA UNORM for logic operations. Integer R32 and RGBA8 writeback
support does not imply integer render-pass admission. Blend plus logic
remains refused. Quick CI: 1,167 Venus model tests and 36 bench tests;
no new RTL or device CTS result.

### Ordered fragment baseline

`ilbase-3d06493825` ran the new work on the previous unordered wave
binary using the existing helper vector slots: 158 failed comparisons
against the model and Rust, not 158 distinct hardware defects. Ordered
`ilwave-8118661db3` passed 803 cases, 128,658 checks, 4,300,466 cycles.
Each 64-record case serializes 16 overlapping quads, preserving derivatives;
cycles were 16,527 / 16,459 / 16,317. The three 68-word Rust expectations
include the history before each surviving non-atomic update.

`ilmod-70255c9971` lacked the flist; `ilmod-0de37c2894` lacked 66 table
fixtures. With both present `ilmod-9089ec0f45` passed 118 cases and
2,029,499 checks. The default scanner and RTL reject modes 5366..5371.
This is not execution of SPIR-V interlock instructions. See
`docs/03_cva6_design/apu_ordered_quads.md` for limits.

### Ordered pixel SPIR-V leaf

`ilspv-c9852f9747`: 806 cases, 136,027 checks, 4,359,485 cycles.
The `PIXEL_INTERLOCK` variant passes Vulkan 1.2 `spirv-val` and runs with
no work override. Three 64-fragment batches with different helper masks
match 204 Rust SSBO words (13,851 / 13,763 / 13,581 cycles). Five
mutations fail commit before valid slot reuse. `iloff-ed58a241d7`:
default-off 118 cases, 2,029,499 checks. Quick CI passed 1,168 Venus
tests, 36 bench tests and 20 Storamic modules. These are single-batch
leaf checks, not guest interlock discovery, device CTS or silicon signoff.

### Interlock fault drain and visibility

Remote `ildrain-27ea6fb5f5` exposed 24 premature-ready observations:
12 cycles each after timing out an accepted SSBO read and write inside
the region. `ildrain-322e41b7b8` passes 806 cases, 136,155 checks and
4,369,858 cycles after the drain and FS tail acknowledgement fixes.
The three interlock vectors split at records 4, 28 and 60 with no reload;
check four prefix accumulators at each completion and the continuous Rust
history after the suffix. `CYC fs_interlock_*` reports the suffix only.
The three ordered discard vectors delay the last flag response by 16 cycles.
Quick APU and Storamic CI passed. This does not test SoC resource lifetime,
multi-core visibility, device CTS or a fabric that never responds.

### Ordered raster routing

`ilrast-263a35ab57` hit a Verilator 5.008 testbench cast error; separate
primitive and vertex loops avoid the cast. `ilrast-fcc8128c89`: 91 cases,
62,908 checks, 2,862,278 cycles. Seventeen overlapping triangles produce
64+4 records with lane 0 live per quad, distinct primitive markers and
1,023 untouched pixels. Seven incompatible draws refuse. Shader is a stub.

`ilvg-38ddce864a` staging cancelled; `ilvg-e92880730f` exposed missing
scanout pins. `ilvg-d4ee61c9fd` exposed five self-driven command selectors
and inferred chain decode latches. Restoring slot functions and continuous
chain decode gives zero diagnostics in `ilvg-f90642949d` (opt-in main
fixture, default WorkSink=0 fixture, disabled fixture). This is lint only;
real virtqueue replay, synthesis and physical qualification remain open.

### Live ordered virtqueue replay

Stock Verilator 5.008 needed full inlining for the unpacked decoder port.
`vqdraw-cac3dc2959` stopped on Xfer inheriting a Venus-only grant.
`vqdebug-61b87456c5` traced BeginRenderPass 133 returning as payload
address 2241; the draw lost its submission. `vqstamp-faa987bfdc` passed
15 CmdRec cases / 1785 checks after stamping `imm[7]` rather than word 15.
Its remaining page mismatch (58 vs 42) came from the model's 64 KiB
reservation instead of 128 KiB. Only the expected page count changed.

Exclude the missing-file compute result in `vqcheck-98e7e3de81`.
`vqguard-250174931f` rejects missing tape, missing expectations and empty
files. Regenerated controls and live ordered tape passed:

| Tape | Cases | Checks | Cycles |
|---|---:|---:|---:|
| ue_gpos_interlock_1 | 27 | 17329 | 806811 |
| ue_gpos_tri_1 | 26 | 17175 | 807151 |
| ue_gpos_fsubo_1 | 27 | 17248 | 811819 |
| ue_cpos_bufcopy_1 | 33 | 1066 | 717229 |

G1/G2 use the same integer oracle here, not two independent references.
Cycles include system initialization and teardown, not shader throughput.
APU and Storamic quick gates passed. Aggregate verification was dry-run only.

`vqfault-c479f5bfd9` (remote Verilator 5.008, opt-in ordered mode):
`ue_gpos_interlock_refill_1` passed 31 cases / 17610 checks / 969413
cycles. One pinned FS hit, one miss, one successful refill, four batches.
The two 17-token histories end at `9154ec58` and `dc125df1` without reset.
`ue_gpos_interlock_recover_1` passed 28 cases / 17452 checks / 853319
cycles. The original two fence mismatches in `vqrecover-3ad6a3d3e0`
were an oracle error: a returned fault is not a hung executor. Separately,
the raster failure path discarded PC/wave. The new gate compares the
sticky context-4 record to the original FS completion after the retry.
The base ordered control passed 17329 checks. Quick CI passed; aggregate
verification was dry-run only. No guest CTS or synthesis claim.

`vqdelay-245960f645`: the strengthened read recovery control passed
17453 checks, observing 513 drain cycles. The new delayed B-response
case stopped at cycle 775111 on a combined lifetime assertion. Isolate
ready, raster completion, slot validity and pins before assigning cause.
After token 1 commits, expect accumulator `7e4b17c0`, then `8481c659`
after the retry; do not reset the SSBO or assume store rollback.

`vqprobe-affdf7fb4c` (remote Verilator 5.008, opt-in ordered mode)
discriminated the abort: shader stayed busy and pinned with 506 B-response
cycles remaining while raster reported `rs_done`. Root cause: `S_FIN_OK`/
`S_FIN_BAD` waited only on the raster write-behind queue, not the shader
wave's post-fault drain. The wave now exports `mem_drain_o` through shcore
and shcluster, and raster finish waits for `!wq_v_q[0] && !sh_drain_i`.
`ue_gpos_interlock_write_1` passes 17,453 checks / 853,458 cycles; the
recover (17,453 / 853,319), base ordered (17,329 / 806,811) and refill
(17,610 / 969,413) vectors plus tri, fsubo and bufcopy controls all pass.
Local Verilator 5.020 leaves: `tb_g6lc_apu_rast` 91 cases / 62,908 checks,
`tb_g6lc_apu_shcore` 11 cases / 1,075 checks, shcluster lint clean. This
closes delayed-response lifetime on the integrated path; multi-core drain
aggregation and a never-responding fabric remain open.

### Memory copy wave regression

`copy-b2c094339e` on `ovh_calltorch` exercised actual ShaderCore dispatch
through `g6lc_apu_shwave`, not the isolated digest runner. OpCopyMemory
resolves two pointer operands, checks their shared pointee via the existing
type port, and stages the whole source before changing to destination stores.
It reuses writeback and operand registers, not an extra SRAM port. Two FSM
states separate store setup and fault retirement. The extra mux into operand
one and the load completion select need physical review. The existing shader
enable, reset, scan, instruction and LSU counters, fault PC and wave apply.
No new ISA, DTS, clock or memory interface. Plain 32-bit integer/float
scalars and vectors are bounded to Function, Private, Workgroup and
StorageBuffer, with Uniform and PushConstant additionally readable.
Optional memory operands and other pointees fault at execution. The three
directed single-invocation programs took 225, 289 and 215 dispatch cycles
(scalar, vec4, unsupported Volatile); these are not per-instruction timings.

The tile check reproduced 451 mismatches in `tile-635bce704b/red`
on `ovh_calltorch`; `tile-1703946c8b` passed with the repaired RTL.
The clear depth contributes until the last pixel of a quad is written.
Non-comparable writes block culling until clear; stale maxima can only
reduce culling. The coverage reduction reuses init bits, adding a 16-bit
reduction per quad and a clear comparison, no new memory or clock.
Default-off elaboration and the existing dirty/reject/valid outputs remain.
No CPU ISA, device tree, reset or scan interface changes. Physical timing,
power, SRAM mapping, DFT and full integration remain unqualified.

The isolated runner keeps `sources.sha256`, logs and JSON under a unique
remote directory (run `apu-cts-isolated-3d0c9fc7ee59` for this revision).
Every repeat checks live counts; the resolve scoreboard checks valid and
data even on the last edge. This is not a qualification build manifest.

---

## 1. Guiding References & Spec-to-Verification Lineage

Every artifact in `verif/apu/` traces directly back to authoritative repository specifications and external reference repositories:

| Reference | Path | Role in Methodology |
|---|---|---|
| Khronos Vulkan CTS (pinned) | `specs/VK-GL-CTS/external/vulkancts/mustpass/main/vk-default/` & `modules/vulkan/**/vkt*.cpp` | Ground-truth case census (3,247,552 cases across 98 lists) and C++ test factory API extraction (762 `vkt*.cpp` files) |
| Architectural CTS decompositions | `specs/architecture/cts-*.md` (31 files) & `specs/architecture/README.md` | Owns the 104 `LOGIC` cards, 53 `EXCEPTION` cards, CTS-0..CTS-5 gate ladder, and `CTS-P1`/`CTS-P2`/`CTS-P3` invariants |
| Performance, Area & Scalability | `specs/architecture/performance-area-scalability.md` | Defines W1.5 counter denominators, SKU geometry knobs (`g6lc_apu_sku_pkg.sv`), and Pareto admissibility (`Reorder, never drop`) |
| APU Reference Cross-Validation | `specs/AGENTS-apu-ref.md` | Maps `SPIRV-Headers`, `SPIRV-Registry`, `venus-protocol`, `VK-GL-CTS`, and `UnrealEngine` onto LibreCore APU RTL engines |
| APU Engine Interplays | `corev_apu/apu/AGENTS-impl-interplays.md` & `architecture/uncore/apu-vulkan-engine.md` | Defines the Venus-only transport boundary, hardware module ownership, and CTS-0..CTS-5 acceptance gates (§13.5) |
| Verilator Performance Analysis | `agents/guides/AGENTS-verilator-performance.md` & `verif/regress/remote/apu_vgsys_perf.lua` | Callgrind-grounded compiler/codegen bottleneck analysis (`V3Const`, `V3Case`, `V3ClkSkip`, `V3Prio`, PGO, I1 cache layout) |
| Engineering & Evidence Discipline | `AGENTS-coding-philosophy.md` & `AGENTS-rt-learning-philosophy-AGI.md` | Correctness before performance (§2.1), verification parity (§2.4), no fabricated passes (RT-P1/RT-P3/RT-T5) |
| Remote Execution Gateway | `verif/regress/remote/testharness_proxy.py` & `verif/apu/tools/run_cts_remote.py` | Authorized persistent SSH ControlMaster + rsync transport to remote builder `ovh_calltorch` |

---

## 2. Separation of Concerns: Venus Transport Plane vs. Vulkan 1.4 Execution Plane

A foundational rule of this verification architecture (enforcing `release-contract-architecture.md` and `specs/AGENTS-apu-ref.md`) is that **transport bugs must never mask graphics/compute semantic bugs**, and **unimplemented Vulkan 1.4 extensions must never corrupt Venus wire framing**.

Every test in `verif/apu/cts_manifest.json` explicitly tags one of three disjoint planes:

| Plane | Enum | Share (1,290 tests) | Architectural Boundary Under Test | Owning RTL / Rust Module |
|---|---|---:|---|---|
| **Venus Transport** | `PLANE_VENUS_WIRE` (`0`) | 331 (25.7%) | `VK_MESA_venus_protocol.xml` framing, command/reply word lengths, `vn_device_profile.toml` ROM honesty, handle/ObjTab lifetime, ring head/tail, scanout/UUID/dma-buf | `g6lc_apu_vn{dec,front,rep,pump}`, `g6lc_apu_vgctl`, `verif/apu/rust/src/venus_codec.rs` |
| **Vulkan 1.4 Core** | `PLANE_VULKAN_CORE` (`1`) | 787 (61.0%) | SPIR-V 1.6 / GLSL ALU/SFU/Int64/FP64/DotProduct, subgroups/reconvergence, compute/memory-model, clipping/raster/blend/depth/stencil/VRS/FSI/HiZ, texture/BC1–BC7, renderpass/query, sync, tess/geom/RT/sparse/WSI | `g6lc_apu_sh*`, `g6lc_apu_rast`, `g6lc_apu_xfer`, `g6lc_apu_{bc_dec,tex_unit,tile_buf,tess_unit,alu64,storamic_mem}`, `verif/apu/rust/src/vk_ffi.rs` |
| **End-to-End Join** | `PLANE_VENUS_VULKAN_JOIN` (`2`) | 172 (13.3%) | Full Venus encode → decode → Vulkan execution → reply/fence retirement seam across `vnpump`/`cmdexec`/`doneq` | `g6lc_apu_vgtop`, `g6lc_apu_vgsys`, `g6lc_apu_doneq`, Rust `subgroups/mod.rs` |

Because the runner accepts `--plane venus|vulkan|join|all` (in Rust) and `--plane-mask <bitmask>` (in SV), developers can isolate a Venus transport regression independently of Vulkan shader/raster semantics, or vice versa.

---

## 3. Proportional Coverage Allocation Across All 31 `cts-*.md` Subgroups (CTS-0..CTS-5)

To guarantee that isolated test effort tracks the real Khronos Vulkan 1.4.6.2 obligation set while still exercising every small high-leverage subgroup (such as `info`, `clipping`, `device-group`, `dynamic-state`, `fragment-operations`, `descriptor-indexing`, `multiview`, `geometry-tessellation`):

1. **Deterministic Allocation Formula** (implemented in `verif/apu/tools/gen_cts_suite.py`):
   $$\text{alloc}(g) = 12 + \operatorname{round}\!\left(920 \times \frac{\text{mustpass\_cases}(g)}{\sum_{k=1}^{31} \text{mustpass\_cases}(k)}\right)$$
   This maps **100% of all 98 `vk-default` lists (3,247,552 cases)** across all **31 `specs/architecture/cts-*.md`** files into **1,290 isolated tests** (floor `12` guarantees every `LOGIC` + `EXCEPTION` card and all three planes receive coverage even for 18-case groups, while `pipeline` 35.8% receives 341 tests, `wsi/shader-object/xfb/ycbcr` 14.6% receives 147, `api` 10.1% receives 105, etc.).
2. **Stratified Must-Pass Sampling:** Within each subgroup, `gen_cts_suite.py` partitions the real `dEQP-VK.*` case names by level-3 prefix (`dEQP-VK.<mod>.<subgrp>.<leaf>`) and round-robins across every bucket, every `LOGIC`/`EXCEPTION` card, and the scanned `vkt*.cpp` source files so no major feature axis (formats, view types, blend/stencil/depth ops, subgroup ops, dynamic states, tessellation spacing, sync scopes) is starved.
3. **Honest 3-State Status Taxonomy (`CTS-P1` Compliance):**
   - `LIVE_RTL_VERIFIED (0)`: Mechanism is present in current APU RTL and exercised live by instantiated RTL modules/packages in `tb_g6lc_apu_cts_runner.sv`.
   - `TRUTHFUL_NOT_SUPPORTED (1)`: Feature is truthfully absent from `vn_device_profile.toml` (`VK_ERROR_FEATURE_NOT_PRESENT`, e.g., ray tracing, sparse/protected, mesh shader, video, ASTC/ETC2/YCbCr, cooperative vector); verifies honest refusal rather than silent no-op.
   - `IMPL_GAP_GUIDED (2)`: Target Vulkan 1.4 contract that is **not yet closed in full RTL**; the test executes deterministically, logs the gap against its `LOGIC`/`EXCEPTION` card and owning RTL module, and **guides the next RTL implementation pass** without blocking unrelated subgroup regressions.

---

## 4. Canonical 64-Byte Outcome Contract & Byte-Identical SV ↔ Rust Parity

Both `verif/apu/sv/g6lc_apu_cts_pkg.sv` (SystemVerilog) and `verif/apu/rust/src/digest.rs` (Rust) produce an identical little-endian 64-byte record per executed test:

```text
Offset   Size   Field
0x00     4 B    test_id           (u32 LE, 0..1289)
0x04     4 B    meta              ({gate[7:0], subgroup_id[7:0], plane[7:0], exec_kind[7:0]})
0x08     4 B    vk_result         (i32 LE: 0=VK_SUCCESS, -2=OOM, -8=FEATURE_NOT_PRESENT)
0x0C     4 B    status_code       (u32 LE: 0=LIVE_RTL_VERIFIED, 1=TRUTHFUL_NOT_SUPPORTED, 2=IMPL_GAP_GUIDED)
0x10    32 B    words[0..7]       (8 x u32 LE canonical architectural result words)
0x30     8 B    fnv1a_64          (FNV-1a-64 over bytes 0x00..0x2F, offset 0xCBF29CE484222325, prime 0x100000001B3)
0x38     8 B    expected_fnv1a_64 (golden contract digest stored in both SV ROM & Rust table)
```

Aggregate digests fold each executed test's `fnv1a_64` (8 bytes LE) sequentially into a per-subgroup 64-bit FNV-1a accumulator (`subgroups[1..31].fnv1a64`) and a full-suite accumulator (`suite_fnv1a64`).

### 4.1 Real Local 3D Engine Validation (`verif/apu/rust/src/vk_ffi.rs`)

The Rust reference does not stop at software arithmetic — it dynamically binds the host Vulkan 1.4 C ABI (`vulkan-1.dll` on Windows, `libvulkan.so.1` on Linux, zero external crate dependencies) and runs live hardware/ICD verification transactions:
1. **Physical Device & Limits Audit (`CTS-0 / info`):** Creates a Vulkan 1.4 `VkInstance`, queries `VkPhysicalDeviceProperties` and `VkPhysicalDeviceLimits`, verifying device identity and mandatory core minima (`maxImageDimension2D`, `maxComputeWorkGroupInvocations`, `timestampPeriod`).
2. **Transfer, Barrier & Query Execution (`CTS-1 / api, memory, sync, query-pool`):** Allocates host-visible coherent `VkDeviceMemory`, creates a `VkQueryPool(TIMESTAMP)`, records `vkCmdFillBuffer(suite_digest_lo32)` → `vkCmdPipelineBarrier(TRANSFER_WRITE→TRANSFER_READ)` → `vkCmdCopyBuffer` → `vkQueueSubmit` → `vkWaitForFences`, and verifies mapped readback matches the exact digest word.
3. **Live SPIR-V Compute Pipeline Execution (`CTS-1 / compute, glsl, spirv-assembly, binding-model`):** Loads a valid SPIR-V compute shader (`VkShaderModule`), binds an SSBO descriptor set (`VkDescriptorSetLayout` → `VkPipelineLayout` → `VkComputePipeline` → `VkDescriptorPool` → `VkDescriptorSet`), executes `vkCmdDispatch(1,1,1)` on the live GPU/Lavapipe shader cores, and verifies the GPU-computed XOR transformation on host readback.
4. **Cross-Host Byte-Identical Check (`--compare-sv <sv.json>`):** Asserts `sv.suite_fnv1a64 == rust.suite_fnv1a64` and `sv.subgroups[k].fnv1a64 == rust.subgroups[k].fnv1a64` for all `k ∈ 1..31` across:
   - Local Windows host GPU (`Intel Arc 140V`, Vulkan 1.4.356)
   - Remote Linux builder (`ovh_calltorch`, Mesa `llvmpipe`, Vulkan 1.4.318)
   - Stock Verilator `v5.008` SV binary
   - Lua-optimized `g6lc` Verilator SV binary

---

## 5. Remote Execution & Custom Lua Verilator Optimization Workflow

### 5.1 Remote Execution Pipeline (`verif/apu/tools/run_cts_remote.py`)

```text
Local Repo (verif/apu/ + corev_apu/apu/ leaves + g6lc_tuning_{policy,driver})
    │
    ▼  testharness_proxy.Remote (persistent SSH ControlMaster + rsync)
Remote Builder: ovh_calltorch (EPYC 4244P znver4, 12c, 125 GiB, GCC 16.2.0, Lua 5.4.7)
    ├─► Step 1: Lua 5.4.7 evaluates verif/apu/verilator/apu_cts_isolated_perf.lua
    │           via g6lc_tuning_policy.py --plan-vlt-flags
    ├─► Step 2: Build & benchmark (A) Stock Verilator v5.008 (baseline kcyc/s + bin KB)
    ├─► Step 3: Build & benchmark (B) g6lc Verilator + Lua flags + -O3 -march=native
    │           (2,000 sweeps = 2.582M cycles, verifying V3ClkSkip + V3Case stats)
    ├─► Step 4: Build & run Rust g6lc-apu-cts-ref against live Mesa Lavapipe Vk 1.4
    └─► Step 5: Assert 100% 31-subgroup byte-identical parity (A == B == Rust) + log speedup
```

### 5.2 Why the Isolated SV Bench Unlocks Verilator Optimizations Blocked on Legacy Benches

Per `agents/guides/AGENTS-verilator-performance.md` and `verif/regress/remote/apu_vgsys_perf.lua`, legacy `tb_g6lc_apu_*` benches hit two structural Verilator bottlenecks:
1. **`--timing` disables `V3ClkSkip`:** `tb_g6lc_apu_cts_runner.sv` is authored **purely synchronously** (no `#delays`, no `--timing`), driven by a tight C++ clock loop in `cts_runner_main.cpp`. This enables `-fclock-skip-sink` to defer idle RTL leaf evaluations (`Clock skip sink groups >= 1`).
2. **Large stimulus/oracle `case` trees bloat I1 cache:** Structuring `cts_dispatch_rom.svh` as pure 11-bit constant-result `case` functions allows `tools/verilator/src/V3Case.cpp` (`-fcase-table`) to lower them into O(1) static `ConstPool` arrays. Widening `kCaseTableMaxIndexWidth` (`12 → 13`, 8,192 entries) and `kCaseTableMaxValueWidth` (`32 → 64`, `VL_QUADSIZE` `QData`) in `0002-v3case-64bit-table-8k.patch` extends O(1) table lowering to 64-bit digest/capability/address ROMs as well.
3. **Custom Lua 5.4 policy (`verif/apu/verilator/apu_cts_isolated_perf.lua`):** Combines `--x-initial-fast`, `--x-assign-fast`, `--inline-mult-500`, `--output-split-cfuncs-2000`, `-fcase-table`, `-fprio-oracc`, `select_clock_skip("sink", "opportunistic")`, sentinel DFG probes, and `assert-guard-hoist` (registered in `g6lc_tuning_policy.py` & `g6lc_tuning_driver.lua`).

---

## 6. Test-Driven Development (TDD) Promotion Loop for APU RTL

Every Vulkan 1.4 RTL increment follows a strict 6-step TDD cycle driven by `verif/apu/`:

1. **Select Gap Cohort:** Query `verif/apu/cts_manifest.json` for `IMPL_GAP_GUIDED` tests in the target subgroup (`--subgroup <slug> --plane vulkan` or `--plane venus`).
2. **Trace Spec & CTS Source:** Read the cited `LOGIC`/`EXCEPTION` card in `specs/architecture/cts-<slug>.md` and the cited `vkt*.cpp` file in `specs/VK-GL-CTS/external/vulkancts/modules/vulkan/`.
3. **Implement RTL Mechanism:** Add the missing hardware mechanism in `corev_apu/apu/` under `ApuCfg` legality/FO4/synth discipline (`AGENTS-coding-philosophy.md` §0, §2).
4. **Wire Live RTL Check in `verif/apu/sv/tb_g6lc_apu_cts_runner.sv`:** Instantiate or stimulate the real RTL module/package on the matching `exec_kind` vectors and assert bit-accurate agreement against the canonical 64-byte outcome record (plus negative control for `EXCEPTION` cards).
5. **Promote Status & Regenerate:** Update `LIVE_RTL_TOKENS` / classification rules in `verif/apu/tools/gen_cts_suite.py` so the verified vectors promote from `IMPL_GAP_GUIDED` → `LIVE_RTL_VERIFIED`, regenerating `cts_manifest.json`, SV `.svh` packs, and `cases_generated.rs` in lockstep.
6. **Verify Local + Remote Parity:** Run Verilator `-Wall --lint-only` on all touched `corev_apu/apu/` tops, run local Rust Vulkan 1.4 GPU verification (`cargo run --release`), and execute `python3 verif/apu/tools/run_cts_remote.py` on `ovh_calltorch` confirming:
   - `mismatch = 0`, `live_rtl_pass == live_rtl_checks`
   - `PARITY_ALL_31_SUBGROUPS = PASS` across Stock SV, Lua-tuned SV, Remote Lavapipe Rust, and Local GPU Rust
   - No throughput regression on the Lua-tuned Verilated binary.

---

## 7. Evidence Honesty Boundary

- Passing `verif/apu/` isolated SV + Rust parity proves **architectural contract agreement, live isolated RTL leaf correctness, and Venus-vs-Vulkan boundary separation** at multi-million cycles/sec — it is a **fast TDD accelerator**, NOT a substitute for full-device `deqp-vk` execution (`CTS-0..CTS-5` `.qpa` logs harvested by `corev_apu/apu/tools/cts_ledger.py`) or OpenROAD physical STA.
- Every `IMPL_GAP_GUIDED` → `LIVE_RTL_VERIFIED` promotion requires an actual RTL mechanism + live RTL assertion in `tb_g6lc_apu_cts_runner.sv`; never reclassify a gap without exercising the real RTL.
