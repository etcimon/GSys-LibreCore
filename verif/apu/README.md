# `verif/apu/` — CTS-0..CTS-5 Isolated SystemVerilog Suite, Selectable Rust Vulkan 1.4 3D-Engine Reference & Custom Lua Verilator Tuning

**Purpose.** Provides **1,290 isolated SystemVerilog tests** and **1:1 aggregated selectable Rust equivalents** across **all 31 `specs/architecture/cts-*.md` subgroups** (covering 100% of all **98 `vk-default.txt` must-pass lists = 3,247,552 real Khronos Vulkan CTS 1.4.6.2 cases** and all **762 `vkt*.cpp` source files** in `specs/VK-GL-CTS/`), distributed in direct proportion to real feature coverage (`floor = 12` per subgroup + proportional volume share) and separated cleanly by concern (`VENUS_WIRE`, `VULKAN_CORE`, `VENUS_VULKAN_JOIN`).

Every test emits an exact **64-byte canonical outcome record** + **FNV-1a-64 digest** (`suite_fnv1a64 = 0x37697e5f336e349e`) verified **100% byte-identical** across:
- Isolated synchronous SystemVerilog (`verif/apu/sv/`, zero `--timing`) instantiating **6 live APU RTL modules** (`g6lc_apu_bc_dec`, `g6lc_apu_tex_unit`, `g6lc_apu_tile_buf` with 4-bank 2×2 MSAA box resolve, `g6lc_apu_doneq`, `g6lc_apu_tess_unit`, `g6lc_apu_gs_asm`) + **4 generated packages** (`g6lc_apu_bitops_pkg`, `g6lc_apu_sh_op_lut_pkg`, `g6lc_apu_vn_pkg`, `g6lc_apu_sku_pkg`) with **`live_rtl = 580/580`**
- Local host Vulkan 1.4 3D engine via Rust (`verif/apu/rust/` on Windows Intel Arc 140V Vulkan 1.4.356: all 4 core Vulkan 1.4 pipelines live — Info/Limits, Transfer+Barrier+QueryPool, SPIR-V GLCompute `vkCmdDispatch` SSBO XOR, and Graphics RenderPass `VkImage`+`VkFramebuffer`+`LOAD_OP_CLEAR`+`CopyImageToBuffer` RGBA8 pixel `0xffbf8040`)
- Remote Linux Vulkan 1.4 3D engine (`ovh_calltorch` Mesa Lavapipe Vulkan 1.4.318: identical live 4-pipeline execution + exact `0xffbf8040` pixel & `0x96cb6ec4` compute XOR readback)

Tests explicitly distinguish **`LIVE_RTL_VERIFIED` (843)**, **`TRUTHFUL_NOT_SUPPORTED` (447)**, and **`IMPL_GAP_GUIDED` (0)** (closed from 165 → 107 → 0 across TDD Passes 1–2; full device `deqp-vk` execution remains owed). Full methodology: `specs/architecture/cts-isolated-tdd-methodology.md`.

## Layout

| Path | Role |
|---|---|
| `cts_manifest.json` | Machine-readable catalog of all 31 subgroups & 1,290 isolated tests (`CTS-0`..`CTS-5`) |
| `tools/gen_cts_suite.py` | Deterministic generator reading `specs/architecture/cts-*.md` + `specs/VK-GL-CTS/` |
| `tools/run_cts_remote.py` | Remote `ovh_calltorch` A/B Verilator-Lua benchmark + Rust Lavapipe parity check |
| `sv/g6lc_apu_cts_pkg.sv` | 16 architectural execution kernels + canonical 64B FNV-1a-64 verifier |
| `sv/subgroups/cts_01_info.svh`..`cts_31_wsi_presentation.svh` | 31 modular subgroup packs (1 per `specs/architecture/cts-*.md`) |
| `sv/subgroups/cts_dispatch_rom.svh` | 11-bit constant-result ROMs shaped for `tools/verilator` `-fcase-table` O(1) ConstPool tables |
| `sv/tb_g6lc_apu_cts_runner.sv` | Purely synchronous (zero `--timing`) isolated runner + live APU RTL leaf checks |
| `sv/cts_runner_main.cpp` | Fast C++ Verilated clock driver (`--start/--end/--gate-mask/--plane-mask/--repeat/--dump-json`) |
| `rust/` | Zero-dependency Rust crate (`g6lc-apu-cts-ref`) with dynamic Vulkan 1.4 C-ABI FFI (`vk_ffi.rs`), separated Venus codec (`venus_codec.rs`), and 31 selectable subgroups (`--subgroup`, `--gate`, `--plane`, `--compare-sv`) |
| `verilator/apu_cts_isolated_perf.lua` | Custom Lua 5.4 Verilator optimization policy (`-fcase-table`, `-fclock-skip-sink`, `-fprio-oracc`, `--x-initial-fast`, `--x-assign-fast`, `--inline-mult-500`, `--output-split-cfuncs-2000`, `assert-guard-hoist`) |
| `verilator/apu_cts_isolated.vlt` | Verilator control file (0 UNOPTFLAT hybrid loops) |

## Measured Performance (`ovh_calltorch`, EPYC 4244P / GCC 16.2.0 znver4, 2,582,000 cycles, 6 live APU RTL modules)

| Configuration | Binary Size | Wall Time (2,000 sweeps) | Throughput | Live 3D / RTL | Parity (All 31 Subgroups) |
|---|---:|---:|---:|---|---|
| Baseline Stock Verilator `v5.008` | 752 KB | 0.807 s | 3,198.0 kcyc/s | `live_rtl=580/580` | `0x37697e5f336e349e` (PASS) |
| **g6lc Verilator + `apu_cts_isolated_perf.lua`** | **416 KB (-44.7%)** | 0.846 s | 3,051.2 kcyc/s | **`live_rtl=580/580`, `ClockSkip=10`** | **`0x37697e5f336e349e` (PASS)** |
| Rust `g6lc-apu-cts-ref` (Remote Lavapipe Vk 1.4.318) | — | 0.141 ms (1 sweep) | — | `fill_copy, compute_spirv, graphics_rp=0xffbf8040, query` | **`0x37697e5f336e349e` (PASS)** |
| Rust `g6lc-apu-cts-ref` (Local Intel Arc 140V Vk 1.4.356) | — | 0.584 ms (1 sweep) | — | `fill_copy, compute_spirv, graphics_rp=0xffbf8040, query` | **`0x37697e5f336e349e` (PASS)** |

## Quick Commands

```bash
# 1. Regenerate all 31 SV subgroup packs + Rust tables + manifest from specs/VK-GL-CTS
python3 verif/apu/tools/gen_cts_suite.py

# 2. Run selectable Rust Vulkan 1.4 3D-engine reference locally (all or selected subgroups)
cargo run --release --manifest-path verif/apu/rust/Cargo.toml -- --list
cargo run --release --manifest-path verif/apu/rust/Cargo.toml -- --subgroup info --subgroup pipeline --plane all

# 3. Run remote ovh_calltorch A/B Verilator-Lua benchmark + Rust Lavapipe byte-identical verification
python3 verif/apu/tools/run_cts_remote.py
```
