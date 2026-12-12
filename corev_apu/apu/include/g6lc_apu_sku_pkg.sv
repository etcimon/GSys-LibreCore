// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// LibreCore Graphics APU Scalability & Pareto SKU Configuration Package.
// Parameterizes memory capacity (128 MiB .. 16 GiB) and parallel pipeline
// counts (ShaderCores 1..16, ShaderLanes 8..32, RastPipes 1..4) as cfg so
// FLOPs, cycles/op, and FLOPs/area scale cleanly from FPGA bring-up SKUs
// to multi-TFLOP/s X11/Vulkan 1.4 desktop SKUs.
//
// Sizing contract (specs/architecture/performance-area-scalability.md §4):
//   - Peak FP32 FLOPs/cycle = 2 * ShaderCores * ShaderLanes * ShaderVec (FMA=2)
//   - Peak FP16 FLOPs/cycle = 2 * Peak FP32 (packed 2x16b per 32b lane)
//   - Peak FP64 FLOPs/cycle = (2 * ShaderCores * ShaderLanes) / Alu64Ratio
//     (shared 1:Alu64Ratio fpnew_fma(FP64) maximizes FP32 FLOPs/mm^2 while
//      preserving full IEEE-754 shaderFloat64 compliance)
//   - PageBytes = 4096 for <= 1 GiB, 65536 for 2..16 GiB so the tc_sram
//     vgpages bitmap remains <= 32 KiB even at 16 GiB total aperture.

package g6lc_apu_sku_pkg;

  typedef struct packed {
    int unsigned MemTotalMiB;       // Total APU aperture/VRAM (128 .. 16384 MiB)
    int unsigned GuestWindowMiB;    // Host-visible / mappable SHM window (MiB)
    int unsigned PrivArenaMiB;      // Device-local private arena (MiB)
    int unsigned PageBytes;         // Allocator page granularity (4096 or 65536)
    int unsigned ShaderCores;       // Parallel g6lc_apu_shcore pipelines (1,2,4,8,16)
    int unsigned ShaderLanes;       // Physical SIMT lanes / subgroupSize (8,16,32)
    int unsigned ShaderVec;         // SIMD vector width per lane (4 = vec4)
    int unsigned MaxWaves;          // Resident waves per ShaderCore (16,32,64)
    int unsigned RastPipes;         // Parallel raster/ROP tile pipelines (1,2,4)
    int unsigned Alu64Ratio;        // 1:N shared FP64/Int64 unit ratio (1,2,4)
    int unsigned SfuRatio;          // 1:N shared transcendental SFU ratio (2,4)
    int unsigned FmaPipeRegs;       // Pipeline registers per FMA (1 or 2 for 8-FO4)
    int unsigned StoramicChannels;  // Storamic memory channels (1,2,4,8 -> BW scaling)
    int unsigned StoramicSticks;    // Storamic sticks/tiers (1..4)
    bit          StoramicCkptEn;    // Enable Storamic quiesce/checkpoint AXI gate
    int unsigned ClockMHz;          // Target SoC clock frequency (MHz)
  } apu_sku_cfg_t;

  // ---- Shipped Pareto SKU Presets (FPGA -> Embedded -> X11 -> Desktop) ----
  // 1. FPGA bring-up (128 MiB, 1 core x 8 lanes x vec4 = 64 GFLOP/s @ 1 GHz)
  localparam apu_sku_cfg_t ApuSkuFpga128M = '{
    MemTotalMiB:      128,
    GuestWindowMiB:   64,
    PrivArenaMiB:     32,
    PageBytes:        4096,
    ShaderCores:      1,
    ShaderLanes:      8,
    ShaderVec:        4,
    MaxWaves:         16,
    RastPipes:        1,
    Alu64Ratio:       4,
    SfuRatio:         4,
    FmaPipeRegs:      1,
    StoramicChannels: 1,
    StoramicSticks:   1,
    StoramicCkptEn:   1'b1,
    ClockMHz:         1000
  };

  // 2. Embedded X11/GLES/Vulkan 1.4 (512 MiB, 2 cores x 8 lanes = 128 GFLOP/s)
  localparam apu_sku_cfg_t ApuSkuEmb512M = '{
    MemTotalMiB:      512,
    GuestWindowMiB:   256,
    PrivArenaMiB:     192,
    PageBytes:        4096,
    ShaderCores:      2,
    ShaderLanes:      8,
    ShaderVec:        4,
    MaxWaves:         16,
    RastPipes:        1,
    Alu64Ratio:       4,
    SfuRatio:         4,
    FmaPipeRegs:      2,
    StoramicChannels: 2,
    StoramicSticks:   1,
    StoramicCkptEn:   1'b1,
    ClockMHz:         1000
  };

  // 3. Optimal FLOPs/Area X11 Workstation (2 GiB, 4 cores x 16 lanes = 512 GFLOP/s)
  localparam apu_sku_cfg_t ApuSkuX11_2G = '{
    MemTotalMiB:      2048,
    GuestWindowMiB:   1024,
    PrivArenaMiB:     768,
    PageBytes:        65536,
    ShaderCores:      4,
    ShaderLanes:      16,
    ShaderVec:        4,
    MaxWaves:         32,
    RastPipes:        2,
    Alu64Ratio:       4,
    SfuRatio:         4,
    FmaPipeRegs:      2,
    StoramicChannels: 4,
    StoramicSticks:   2,
    StoramicCkptEn:   1'b1,
    ClockMHz:         1000
  };

  // 4. Counter-Strike 2 / Source 2 Desktop Integrated Graphics (4 GiB,
  //    8 cores x 16 lanes = 1.024 TFLOP/s FP32 / 2.048 TFLOP/s FP16 /
  //    4.096 TOPS Int8 Dot, 4 rast + 16x16 tile SRAM + quad BC1-BC7 tex,
  //    8-ch Storamic = 64 GB/s)
  localparam apu_sku_cfg_t ApuSkuDesktop4G = '{
    MemTotalMiB:      4096,
    GuestWindowMiB:   2048,
    PrivArenaMiB:     1536,
    PageBytes:        65536,
    ShaderCores:      8,
    ShaderLanes:      16,
    ShaderVec:        4,
    MaxWaves:         32,
    RastPipes:        4,
    Alu64Ratio:       2,
    SfuRatio:         4,
    FmaPipeRegs:      2,
    StoramicChannels: 8,
    StoramicSticks:   2,
    StoramicCkptEn:   1'b1,
    ClockMHz:         1000
  };
  localparam apu_sku_cfg_t ApuSkuCs2_4G = ApuSkuDesktop4G;

  // 5. High-Throughput APU SKU (16 GiB, 16 cores x 32 lanes = 4.096 TFLOP/s)
  localparam apu_sku_cfg_t ApuSkuMax16G = '{
    MemTotalMiB:      16384,
    GuestWindowMiB:   8192,
    PrivArenaMiB:     6144,
    PageBytes:        65536,
    ShaderCores:      16,
    ShaderLanes:      32,
    ShaderVec:        4,
    MaxWaves:         64,
    RastPipes:        4,
    Alu64Ratio:       2,
    SfuRatio:         2,
    FmaPipeRegs:      2,
    StoramicChannels: 8,
    StoramicSticks:   4,
    StoramicCkptEn:   1'b1,
    ClockMHz:         1000
  };

  // ---- Derived byte extents & page counts ---------------------------------
  function automatic logic [63:0] apu_sku_total_bytes(input apu_sku_cfg_t s);
    return 64'(s.MemTotalMiB) << 20;
  endfunction

  function automatic logic [63:0] apu_sku_guest_bytes(input apu_sku_cfg_t s);
    return 64'(s.GuestWindowMiB) << 20;
  endfunction

  function automatic logic [63:0] apu_sku_priv_bytes(input apu_sku_cfg_t s);
    return 64'(s.PrivArenaMiB) << 20;
  endfunction

  function automatic int unsigned apu_sku_managed_pages(input apu_sku_cfg_t s);
    logic [63:0] q;
    q = (apu_sku_guest_bytes(s) + apu_sku_priv_bytes(s)) / 64'(s.PageBytes);
    return q[31:0];
  endfunction

  function automatic int unsigned apu_sku_guest_pages(input apu_sku_cfg_t s);
    logic [63:0] q;
    q = apu_sku_guest_bytes(s) / 64'(s.PageBytes);
    return q[31:0];
  endfunction

  // ---- Analytical Throughput (FLOPs/cycle, GFLOP/s) & Area (kGE) ----------
  function automatic int unsigned apu_sku_fp32_flops_per_cyc(input apu_sku_cfg_t s);
    return 2 * s.ShaderCores * s.ShaderLanes * s.ShaderVec;
  endfunction

  function automatic int unsigned apu_sku_fp32_gflops(input apu_sku_cfg_t s);
    return (apu_sku_fp32_flops_per_cyc(s) * s.ClockMHz) / 1000;
  endfunction

  function automatic int unsigned apu_sku_fp16_gflops(input apu_sku_cfg_t s);
    return 2 * apu_sku_fp32_gflops(s);
  endfunction

  function automatic int unsigned apu_sku_fp64_gflops(input apu_sku_cfg_t s);
    return ((2 * s.ShaderCores * s.ShaderLanes) * s.ClockMHz) / (1000 * s.Alu64Ratio);
  endfunction

  // Analytical area proxy in kGE (for Pareto FLOPs/area comparison):
  //   per FP32 FMA unit ~18 kGE, per shared FP64 unit ~52 kGE, per SFU ~24 kGE,
  //   per-core control/LSU/RF glue ~160 kGE, per RastPipe ~140 kGE, fixed front/xfer ~180 kGE.
  function automatic int unsigned apu_sku_est_kge(input apu_sku_cfg_t s);
    int unsigned fma32_kge, fma64_kge, sfu_kge, core_kge, rast_kge;
    fma32_kge = s.ShaderCores * s.ShaderLanes * s.ShaderVec * 18;
    fma64_kge = (s.ShaderCores * s.ShaderLanes * 52) / s.Alu64Ratio;
    sfu_kge   = (s.ShaderCores * s.ShaderLanes * 24) / s.SfuRatio;
    core_kge  = s.ShaderCores * (160 + (s.MaxWaves * 4));
    rast_kge  = s.RastPipes * 140;
    return 180 + fma32_kge + fma64_kge + sfu_kge + core_kge + rast_kge;
  endfunction

  // Efficiency metric: FP32 GFLOP/s per MGE (higher = better FLOPs/area)
  function automatic int unsigned apu_sku_gflops_per_mge(input apu_sku_cfg_t s);
    int unsigned kge;
    kge = apu_sku_est_kge(s);
    return (kge == 0) ? 0 : ((apu_sku_fp32_gflops(s) * 1000) / kge);
  endfunction

  // Peak Storamic memory bandwidth (GB/s at 8B/beat per channel) & Roofline ridge point (FLOP/B)
  function automatic int unsigned apu_sku_storamic_bw_gbs(input apu_sku_cfg_t s);
    return (s.StoramicChannels * 8 * s.ClockMHz) / 1000;
  endfunction

  function automatic int unsigned apu_sku_roofline_ridge(input apu_sku_cfg_t s);
    int unsigned bw;
    bw = apu_sku_storamic_bw_gbs(s);
    return (bw == 0) ? 0 : (apu_sku_fp32_gflops(s) / bw);
  endfunction

  // ---- Legality check (enforced at elaboration) ---------------------------
  function automatic bit apu_sku_legal(input apu_sku_cfg_t s);
    if (s.MemTotalMiB < 128 || s.MemTotalMiB > 16384) return 1'b0;
    if (s.GuestWindowMiB < 32 || s.PrivArenaMiB < 16) return 1'b0;
    // Leave at least 32 MiB for static ObjTab/ObjPay/cmdrec carve
    if (s.GuestWindowMiB + s.PrivArenaMiB + 32 > s.MemTotalMiB) return 1'b0;
    if (s.PageBytes != 4096 && s.PageBytes != 65536) return 1'b0;
    if ((apu_sku_managed_pages(s) % 64) != 0) return 1'b0;
    if ((apu_sku_guest_pages(s) % 64) != 0) return 1'b0;
    if (!(s.ShaderCores == 1 || s.ShaderCores == 2 || s.ShaderCores == 4 ||
          s.ShaderCores == 8 || s.ShaderCores == 16)) return 1'b0;
    if (!(s.ShaderLanes == 8 || s.ShaderLanes == 16 || s.ShaderLanes == 32)) return 1'b0;
    if (s.ShaderVec != 4) return 1'b0;
    if (!(s.RastPipes == 1 || s.RastPipes == 2 || s.RastPipes == 4)) return 1'b0;
    if (!(s.StoramicChannels == 1 || s.StoramicChannels == 2 ||
          s.StoramicChannels == 4 || s.StoramicChannels == 8)) return 1'b0;
    if (s.StoramicSticks < 1 || s.StoramicSticks > 4) return 1'b0;
    if (s.Alu64Ratio == 0 || s.SfuRatio == 0 || s.ClockMHz == 0) return 1'b0;
    return 1'b1;
  endfunction

endpackage
