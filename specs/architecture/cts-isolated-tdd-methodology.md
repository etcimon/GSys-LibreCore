# Remote Isolated CTS-0..CTS-5 Verification & Rust 3D-Engine TDD Methodology

**Purpose.** Defines the closed-loop, test-driven architecture and execution methodology connecting:
1. The **pinned Khronos Vulkan CTS** (`specs/VK-GL-CTS` @ `vulkan-cts-1.4.6.2` = `f6a29701`) and all **31 `specs/architecture/cts-*.md`** decompositions (98 must-pass lists = **3,247,552 cases**, 762 `vkt*.cpp` source files, gates **CTS-0..CTS-5**).
2. The **isolated synchronous SystemVerilog test suite** under `verif/apu/sv/` (**1,290 proportionally distributed isolated tests**, zero `--timing`, instantiating live LibreCore APU RTL engines alongside canonical Vulkan 1.4 / Venus contract checkers).
3. The **aggregated selectable Rust Vulkan 1.4 3D-engine reference** under `verif/apu/rust/` (`g6lc-apu-cts-ref`), executing live Vulkan 1.4 hardware/ICD transactions on both the local host GPU and the remote Linux builder while enforcing **100% byte-identical 64-byte outcome frames and FNV-1a-64 digests** against the Verilated SV suite.
4. **Custom Lua 5.4 Verilator optimizations** (`verif/apu/verilator/apu_cts_isolated_perf.lua`) and compiler enhancements (`tools/verilator/src/V3Case.cpp`, `build-platform/scripts/verilator-patches/0002-v3case-64bit-table-8k.patch`) tuned from `agents/guides/AGENTS-verilator-performance.md` to maximize isolated simulation speed without altering cycle accuracy.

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
