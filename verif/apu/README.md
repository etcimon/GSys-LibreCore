# `verif/apu/` — CTS-0..CTS-5 Isolated SystemVerilog Suite, Selectable Rust Vulkan 1.4 3D-Engine Reference & Custom Lua Verilator Tuning

**Scope.** The generator samples 1,290 architectural vectors across 31 subgroups from a census of 3,247,552 must-pass names. It does not run those Khronos tests. Venus wire, Vulkan core and join vectors can be selected independently.

Current aggregate `0xa1e3a3dc9264e3a2`: stock and tuned SV agree with the Rust evaluator across 31 subgroup counts and digests. The four host Vulkan probes are separate smoke tests, not per-vector GPU execution. Live RTL checks are side checks, not the source of the aggregate.

Legacy manifest labels (`LIVE_RTL_VERIFIED`: 839, `TRUTHFUL_NOT_SUPPORTED`: 451, `IMPL_GAP_GUIDED`: 0) are **name-based guidance**, not observed verdicts. Only 379 non-unsupported vectors triggered a live side check. Four fragment-interlock vectors moved to unsupported because execution is not wired. See `specs/architecture/cts-isolated-tdd-methodology.md`.

Run `bash verif/tb/apu/run-apu-tile.sh` through the remote proxy with a new `APU_TILE_OUT`, `rustc` (edition 2021) and Verilator. The Rust pixel model supplies 2,048 reads and 512 RGBA8 quad averages. This is a spatial filter, not proof of per-sample MSAA storage or render-pass resolve.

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

## Historical Performance (previous suite `0x37697e5f336e349e`, not current coverage)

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

# 3. Run remote stock/tuned Verilator and Rust subgroup digest checks
python3 verif/apu/tools/run_cts_remote.py
```
