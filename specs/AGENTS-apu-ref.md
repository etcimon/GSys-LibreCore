# LibreCore APU Reference & Cross-Validation Guide (`specs/AGENTS-apu-ref.md`)

This guide maps every reference repository under `specs/` to the LibreCore Graphics APU (`corev_apu/apu/` + `corev_apu/hdmi/`) and defines the **inference-driven, cross-validated development methodology** used to derive hardware algorithms, fixed/floating-point arithmetic, wire encodings, and SPIR-V semantics directly from authoritative specifications, CTS tests, and real-world client usage without relying on blind trial-and-error execution.

---

## 1. Reference Repository Topology (`specs/`)

All external reference repositories under `specs/` are registered as shallow git submodules (`update = none`, `shallow = true` in `.gitmodules`):

| Repo / Directory | Authoritative Role | Primary Inspection Paths | Cross-Validation Question Answered |
|---|---|---|---|
| `specs/SPIRV-Headers/` | Machine-readable SPIR-V core & extended-instruction grammar | `include/spirv/unified1/spirv.core.grammar.json`, `extinst.glsl.std.450.grammar.json`, `spirv.h`, `spirv.py` | Exact opcode numbers, `IdResultType`/`IdResult` flags, operand kinds/order, `Capability`/`Decoration`/`BuiltIn`/`ExecutionModel`/`ExecutionMode` enum IDs. |
| `specs/SPIRV-Registry/` | Normative SPIR-V KHR & EXT extension specifications | `extensions/KHR/SPV_KHR_*.asciidoc`, `extensions/EXT/SPV_EXT_*.asciidoc` | Legal capability/extension dependencies, memory/subgroup/barycentric/expect-assume/descriptor-indexing execution semantics. |
| `specs/venus-protocol/` | Mesa Venus Vulkan wire serialization & Vulkan registry | `xmls/vk.xml`, `vkxml.py`, `vn_protocol.py`, `templates/types_*.h`, `templates/renderer_*.h` | Exact wire struct member order, `pNext` `sType` values, `len=` array counts, handle/union wire layout consumed by `gen_vn_tables.py`. |
| `specs/VK-GL-CTS/` | Khronos Vulkan & OpenGL ES Conformance Test Suites | `external/vulkancts/modules/vulkan/<group>/*.cpp`, `external/vulkancts/mustpass/main/vk-default/*.txt`, `external/openglcts/` | Exact boundary/edge arithmetic, reference rasterizer (`rr`) rules, tessellator invariance rules, shader-assembly edge cases, and must-pass case census. |
| `specs/UnrealEngine/` | Real-world production Vulkan RHI client | `Engine/Source/Runtime/VulkanRHI/Private/Vulkan*.cpp`, `Engine/Source/ThirdParty/Vulkan/profiles/unreal_profile_doc.md` | Practical usage patterns for bindless descriptors (`VulkanBindlessDescriptorManager.cpp`), barriers, dynamic state, pipeline caching, memory suballocation, and Nanite/visibility-buffer barycentrics. |
| `specs/architecture/` | LibreCore per-module CTS coverage & release contracts | `cts-*.md`, `release-contract-architecture.md`, `limits-ledger.md`, `performance-area-scalability.md`, `venus-fence-contract.md` | Per-group LOGIC cards (CLAIM / SOURCE / MECHANISM / REQUIRES / FORBIDS / CHECK / COST / FEEDS / STATUS) binding CTS obligations to RTL modules. |

---

## 2. Inference-Driven Cross-Validation Methodology

When designing or auditing any APU feature, never guess an opcode number, wire offset, capability ID, or numerical rule. Always close the **5-point cross-validation loop**:

1. **Grammar & Spec Anchor (`SPIRV-Headers` + `SPIRV-Registry` + `venus-protocol/xmls/vk.xml`)**
   - Validate every opcode, result flag, capability, decoration, builtin, and execution mode programmatically against `specs/SPIRV-Headers/include/spirv/unified1/spirv.core.grammar.json` (this check catches silent spec swaps like the former `OpAssumeTrueKHR` 5630 / `OpExpectKHR` 5631 inversion).
   - Validate every Vulkan command, struct `sType`, extension `specVersion`, and promotion version (`promotedto="VK_VERSION_1_X"`) against `specs/venus-protocol/xmls/vk.xml` and `specs/venus-protocol/vn_protocol.py`.
2. **Test-Oriented Algorithmic Inference (`VK-GL-CTS` C++ sources + `mustpass/`)**
   - Read the exact CTS test generator (`external/vulkancts/modules/vulkan/<group>/vkt*.cpp`) to extract:
     - exact mathematical formulas (clip plane signed distance, barycentric weight formulas, tessellation level quantization, depth bias minimum resolvable difference `r`, MSAA sample coordinates, query counter boundaries),
     - negative/refusal conditions (what must return `NotSupported`, what triggers `VK_NOT_READY`, what must ignore unused descriptors),
     - census weight (`corev_apu/apu/tools/cts_axes.py` + `cts_prefilter.py`) to prioritize high-leverage axes.
3. **Production Client Cross-Check (`UnrealEngine` `VulkanRHI` + Linux/Mesa `virtio-gpu` UAPI)**
   - Cross-check descriptor-indexing lifetime (`VulkanBindlessDescriptorManager.cpp`), pipeline state (`VulkanPendingState.cpp`), dynamic rendering/barriers (`VulkanBarriers.cpp`), and Linux display/windowing UAPI (`virtio_gpu.h` 2D/scanout/EDID/virgl/Venus) so hardware choices match real callers, not only synthetic microtests.
4. **Dual-Model + Static-Codegen Lockstep (`corev_apu/apu/tools/`)**
   - Keep `sh_opcodes.py` → `gen_sh_opcodes.py` → `g6lc_apu_shmod.sv`/`g6lc_apu_shwave.sv` and `vn_device_profile.toml` → `gen_vn_tables.py` → `g6lc_apu_vn_pkg.sv` strictly generated and drift-checked (`--check`, `--audit-profile`).
   - Keep `spirv_scan.py` (commit-rule mirror of `g6lc_apu_shmod.sv`) and `spirv_model.py` (execution oracle mirror of `g6lc_apu_shwave.sv`) synchronized on every opcode, builtin, type width, and execution model.
5. **SoC / Tape-Out Discipline (`AGENTS.md` §0)**
   - Every new RTL block (`g6lc_apu_tess_unit.sv`, `g6lc_apu_alu64.sv`, `g6lc_hdmi_display_top.sv`) is `Enable`-gated (`Enable=0` elaborates zero cells), strict `always_ff`/`always_comb` split, async active-low `rst_ni`, zero latches, and clean module boundaries.

---

## 3. Feature → Reference → Usage → RTL & Arithmetic Cross-Reference Matrix

### 3.1 Display, Windowing & GLES Separation of Concerns (Venus Without Vulkan WSI)

| Aspect | Reference / Spec Anchor | Client / CTS Usage | LibreCore RTL Locus | Underlying Mechanism & Arithmetic |
|---|---|---|---|---|
| **Display/Scanout plane** | Linux UAPI `virtio_gpu.h` (`GET_DISPLAY_INFO` `0x0100`, `RESOURCE_CREATE_2D` `0x0101`, `SET_SCANOUT` `0x0103`, `RESOURCE_FLUSH` `0x0104`, `TRANSFER_TO_HOST_2D` `0x0105`, `ATTACH/DETACH_BACKING` `0x0106/7`, `GET_EDID` `0x010A`, `SET_SCANOUT_BLOB` `0x010D`) | Linux `virtio-gpu` DRM/KMS, `fbcon`, Wayland/X11 dumb buffers, `cts-wsi-presentation.md` W9.6 | `g6lc_apu_vg_pkg.sv`, `g6lc_apu_vgctl.sv`, `g6lc_apu_vgtop.sv`, `g6lc_apu_vgsys.sv`, `g6lc_apu_cfg_pkg.sv` (`ApuVenusDisplay`) | Decouples scanout from Vulkan: `vgctl` tracks 2D/3D/blob resources in `ObjTab`, latches `apu_vg_scanout_t` (`enabled, res_id, base_addr, stride, width, height, format, flush_seq`) on `SET_SCANOUT{,_BLOB}`, and pulses `scanout_flush_o` on `RESOURCE_FLUSH`. `ApuVenusDisplay` legalizes `NumScanouts=1`, `FeatureEdid=1`, `NumCapsets=2`. |
| **GLES / Virgl dual-capset** | `APU_VG_CAPSET_VIRGL=1` alongside `APU_VG_CAPSET_VENUS=4` | Mesa `virgl` GLES 3.0 (`specs/VK-GL-CTS/external/openglcts/`) or Mesa Zink over Venus | `g6lc_apu_vgctl.sv` (`NumCapsets >= 2`), `g6lc_apu_vg_pkg.sv` (`apu_vg_virgl_capset_word`) | `GET_CAPSET_INFO`/`GET_CAPSET`/`CTX_CREATE` advertise capset 0→Venus (4) and capset 1→Virgl/GLES (1), separating non-Vulkan GLES windowing contexts from Vulkan contexts while sharing scanout resources. |
| **HDMI Scanout Adapter** | VESA 640×480@60Hz (25.175 MHz) EDID 1.4 (`apu_vg_edid_word`); `corev_apu/hdmi/g6lc-simplefb.dtsi` (`0x8ef00000`) | Linux `simpledrm`/`simplefb` fallback + live KMS flip | `corev_apu/hdmi/g6lc_hdmi_display_top.sv` → `g6lc_hdmi_linebuf.sv` → `g6lc_hdmi_scanout.sv` → `g6lc_hdmi_tmds.sv` | VSync-rising-edge latch switches tear-free between fallback `SimpleFbBase` (RGB565) and live `scanout_i.base_addr`; on-the-fly 32bpp (`B8G8R8{A,X}8`/`R8G8B8{A,X}8`) → RGB565 packer feeds the 64-bit AXI line buffer. |

### 3.2 Critical Vulkan 1.4 Features

| Vulkan 1.4 Feature | Spec / Grammar Anchor | CTS / UE5 Usage Anchor | LibreCore RTL & Tool Loci | Core Algorithm & Arithmetic |
|---|---|---|---|---|
| **`depthClampZeroOne` + `depthClipControl`** | `vk.xml`: `VK_KHR_depth_clamp_zero_one` (1.4 core), `VK_EXT_depth_clip_control`, `VK_EXT_depth_clamp_control` | `VK-GL-CTS/.../clipping/vktClippingTests.cpp`, `depth/`, `cts-clipping.md`; GLES/Zink `[-w,w]` clip volume | `g6lc_apu_rast_pkg.sv`, `g6lc_apu_vnfront.sv` (`w25[25:24]`), `g6lc_apu_cmdexec.sv`, `g6lc_apu_rast.sv` (`f_oc`, `S_CP_RP2`, `S_LC_D0`, `f_zcl`) | Near-plane outcode: `z < -w` when `depth_clip_neg_one` else `z < 0`, skipped when `depth_clamp`. Signed clip distance on plane 0: `z + w` (FMA ADD) when `depth_clip_neg_one` else `z`. Window clamp `f_zcl`: `[0.0, 1.0]` when `depth_clamp_zero_one`, `[min, max]` when user clamp range, `[min(minz,maxz), max(minz,maxz)]` when `depth_clamp`. |
| **`fragmentShaderBarycentric`** | `SPIRV-Registry/extensions/KHR/SPV_KHR_fragment_shader_barycentric.asciidoc`; Cap `5284`, Dec `PerVertexKHR=5285`, BuiltIns `BaryCoordKHR=5286`, `BaryCoordNoPerspKHR=5287` | `VK-GL-CTS/.../fragment_shading_barycentric/`, `cts-w8-raster-extensions.md` (`BARY-L1`); UE5 Nanite visibility-buffer resolve | `g6lc_apu_rast_pkg.sv`, `g6lc_apu_rast.sv` (`S_F_LE0`, `S_F_LSET`), `g6lc_apu_sh_pkg.sv`, `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv`, `spirv_scan.py` | `S_F_LE0` already computes linear barycentrics `lam_q[k] = e_k / area` (`BaryCoordNoPerspKHR`) and perspective weights `pv_q[k] * rs_q` where `pv_q[k] = lam_q[k] * (1/w_k)` and `rs_q = 1 / Σ pv_q` (`BaryCoordKHR`). `PerVertexKHR` locations (`fs_per_vtx_mask[loc]`) bypass `S_F_V0` interpolation and deliver raw `var_q[0..2][loc]` vertices directly. |
| **`descriptorIndexing` + `nullDescriptor`** | `SPIRV-Registry/extensions/EXT/SPV_EXT_descriptor_indexing.asciidoc`; Dec `NonUniform=5300`, Caps `5301..5312`, `OpTypeRuntimeArray=29` | `VK-GL-CTS/.../descriptor_indexing/vktDescriptorSetsIndexingTests*.cpp`, `cts-descriptor-indexing.md`; UE5 `VulkanBindlessDescriptorManager.cpp` | `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv`, `spirv_scan.py`, `vn_device_profile.toml` (`VkDescriptorSetLayoutBindingFlagsCreateInfo`) | Lane-serial LSU resolves `{set, binding, lane_idx}` per active lane — divergent (`NonUniform`) indices look up per-lane records without wave-uniform assumptions. `OpTypeRuntimeArray` binds to variable descriptor count; unbound/null records return `0` on loads and drop stores (`nullDescriptor` + `robustBufferAccess2`). |
| **`shaderOutputLayer` + `shaderOutputViewportIndex`** | `SPIRV-Registry/extensions/EXT/SPV_EXT_shader_viewport_index_layer.asciidoc`; Caps `MultiViewport=57`, `ShaderLayer=69`, `ShaderViewportIndex=70`, `5254`; BuiltIns `Layer=9`, `ViewportIndex=10` | `VK-GL-CTS/.../multiview/`, `geometry/layered`, `draw/`; `cts-multiview.md`, `cts-geometry-tessellation.md` | `g6lc_apu_rast_pkg.sv`, `g6lc_apu_cmdexec.sv` (`vp_arr_q[15:0]`, `sc_arr_q[15:0]`), `g6lc_apu_rast.sv` (`act_vp_w`, `ca_layer_off_w`, `da_layer_off_w`), `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv` | Up to 16 viewports/scissors streamed into `vp_arr`/`sc_*_arr`; provoking vertex selects `prim_vp_q` → `act_vp_w`/`act_sc_*`, and `prim_layer_q` offsets attachment addresses by `prim_layer_q * img.layer_bytes` (exact `Σ_m pitch_m * h_m` from `apu_xfer_img_t`). |
| **Queries (Timestamps + Occlusion + Pipeline Statistics)** | `vk.xml`: `VK_QUERY_TYPE_{OCCLUSION,PIPELINE_STATISTICS,TIMESTAMP,PRIMITIVES_GENERATED_EXT}`, `VkQueryPipelineStatisticFlagBits` bits `0..10` | `VK-GL-CTS/.../query_pool/vktQueryPool*.cpp`, `pipeline.monolithic.timestamp.*`, `cts-query-pool.md` (`QP-L1..L3`) | `g6lc_apu_vnfront.sv`, `g6lc_apu_cmdexec.sv` (`ts_cnt_q`, `StQryLkC/BegS/EndD/W`), `g6lc_apu_rast.sv` (`qry_stat_o`) | Free-running 64-bit `ts_cnt_q` (`timestampValidBits=64`, `timestampPeriod=1.0` ns @ 1 GHz) latched on `WRITE_TIMESTAMP{,2}`; Begin/End ride `StDrain` to snapshot/difference `{fs_inv, occ, ia_prim, ia_vtx}` + `cs_inv_q` across all 11 spec-ordered statistics bits; `COPY_QUERY_POOL_RESULTS` streams 32/64-bit + availability into dst buffer. |
| **`shaderFloat64` + `shaderInt64`** | `SPIRV-Headers`: Caps `Float64=10`, `Int64=11`, `Int64Atomics=12`; `OpTypeInt 64`, `OpTypeFloat 64`, `OpFConvert=115` | `VK-GL-CTS/.../spirv_assembly/` (`type.*`, `instruction.compute.{int64,float64}`), `cts-spirv-assembly.md` (`SPV-L2`) | `g6lc_apu_alu64.sv` (`fpnew_fma #(.FpFormat(FP64))` + 64-bit int ALU), `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv`, `sh_opcodes.py`, `spirv_scan.py`, `spirv_model.py` | 64-bit scalars record `size=8` in the type table and execute over paired `{hi, lo}` 32-bit words; `g6lc_apu_alu64` provides IEEE-754 FP64 FMA/Add/Sub/Mul via `fpnew_fma(FP64)` plus exact IEEE FP64 total-order comparisons (NaN/±0 handling) and full 64-bit integer add/sub/mul/shift/bit/compare. |
| **`geometryShader` + `tessellationShader`** | `SPIRV-Headers`: Caps `Geometry=2`, `Tessellation=3`, `GeometryStreams=54`; EMs `1,2,3`; Modes `0..5,10,19..29`; Ops `218..221` (`EmitVertex`/`EndPrimitive`/`Stream`); BuiltIns `7,8,11..14` | `VK-GL-CTS/.../geometry/vktGeometry*.cpp`, `tessellation/vktTessellation*.cpp`, `cts-geometry-tessellation.md` (`GS-L1`, `TS-L1`) | `g6lc_apu_tess_unit.sv`, `g6lc_apu_rast_pkg.sv`, `g6lc_apu_sh_pkg.sv` (`APU_SH_WORK_{TCS,TES,GS}`), `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv`, `sh_opcodes.py`, `spirv_scan.py`, `spirv_model.py` | `g6lc_apu_tess_unit` quantizes outer/inner f32 levels `[1..64]` under Vulkan §23.2 (`equal`: `ceil(L)`, `fractional_even`: even `≥2`, `fractional_odd`: odd `≥1`, `≤0/NaN` discards patch) and emits Q0.16 `(u,v,w)` domain vertices for Triangles, Quads, and Isolines with CW/CCW winding and PointMode. GS opcodes `218..221` and TCS/TES/GS execution models commit and execute in `shmod`/`shwave`/`spirv_model`. |
| **`wideLines` + `MSAA` (1x/2x/4x) + `ResolveImage{,2}`** | `vk.xml`: `wideLines`, `lineWidthRange=[1,64]`, `sampleRateShading`, `alphaToOne`, `VK_SAMPLE_COUNT_{1,2,4}_BIT`, `OpImageQuerySamples=107`, BuiltIns `18,19,20` | `VK-GL-CTS/.../rasterization/vktRasterizationTests.cpp` (`*_wide`, `*_multisample_*`), `api/copies_and_blitting` (`resolve_image`), `cts-rasterization.md` (`RAST-L1/L4`) | `g6lc_apu_rast_pkg.sv`, `g6lc_apu_rast.sv` (`f_line_w`, `S_LN_*`, `f_msaa_x/y`, `alpha_to_one`), `g6lc_apu_cmdexec.sv` (`dyn_lw_q`, `APU_XFER_OP_RESOLVE`), `g6lc_apu_xfer.sv`, `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv` | Wide lines convert f32 width → `[1..64]` px and expand perpendicular span `[-(W-1)/2 .. +W/2]` along minor axis (Y for X-major, X for Y-major) while preserving stipple step per major-axis pixel. MSAA uses standard Vulkan 8-bit fixed sample locations: 1x `(0.5,0.5)`, 2x `(0.75,0.75),(0.25,0.25)`, 4x `(0.375,0.125),(0.875,0.375),(0.125,0.625),(0.625,0.875)`. `vkCmdResolveImage{,2}` route via `APU_XFER_OP_RESOLVE`. |
| **`shaderExpectAssume` + `shaderSubgroupExtendedTypes` / `RotateKHR`** | `SPV_KHR_expect_assume` (`OpAssumeTrueKHR=5630` no-result, `OpExpectKHR=5631` result copy); `SPV_KHR_subgroup_rotate` (Cap `6026`, Op `4431`) | `VK-GL-CTS/.../subgroups/`, `spirv_assembly/`; corpus `expect_assume`, 20× `sg_{i8,i16}_*_n` | `sh_opcodes.py`, `g6lc_apu_shmod.sv`, `g6lc_apu_shwave.sv`, `spirv_model.py` (`sg_perm`, `sg_reduce`) | All 241 accepted opcodes verified programmatically against `specs/SPIRV-Headers/.../spirv.core.grammar.json`. |

### 3.3 Scalability, Throughput & FLOPs/Area Pareto SKUs (`g6lc_apu_sku_pkg.sv` + `g6lc_apu_shcluster.sv`)

Memory capacity (128 MiB → 16 GiB) and parallel pipeline counts (`ShaderCores` 1..16, `ShaderLanes` 8..32, `RastPipes` 1..4) are parameterized as cfg in `corev_apu/apu/include/g6lc_apu_sku_pkg.sv` and mirrored in `corev_apu/apu/tools/gen_vn_tables.py --sku <name>` / `--mem-mib` / `--shader-cores` / `--shader-lanes`:

| SKU Preset | Memory (Total / Guest / Priv) | Storamic (Ch / Sticks / BW / Ridge) | Pipelines (`Cores × Lanes × Vec`, `Rast`) | Peak FP32 @ 1 GHz | Peak FP16 | Peak FP64 | Est. Area / Efficiency |
|---|---:|---|---|---:|---:|---:|---|
| `fpga128m` | 128 MiB / 64M / 32M (4 KiB) | `1ch / 1stk` · 8 GB/s · 8.0 F/B | `1 × 8 × 4`, `1 rast` | 64 GFLOP/s | 128 GFLOP/s | 4 GFLOP/s (1:4) | ~1,304 kGE (**49.1 GF/MGE**) |
| `emb512m` | 512 MiB / 256M / 192M (4 KiB) | `2ch / 1stk` · 16 GB/s · 8.0 F/B | `2 × 8 × 4`, `1 rast` | 128 GFLOP/s | 256 GFLOP/s | 8 GFLOP/s (1:4) | ~2,288 kGE (**55.9 GF/MGE**) |
| `x11_2g` | 2 GiB / 1G / 768M (64 KiB) | `4ch / 2stk` · 32 GB/s · 16.0 F/B | `4 × 16 × 4`, `2 rast` | 512 GFLOP/s | 1,024 GFLOP/s | 32 GFLOP/s (1:4) | ~7,564 kGE (**67.7 GF/MGE**) |
| `desktop4g` | 4 GiB / 2G / 1.5G (64 KiB) | `8ch / 2stk` · 64 GB/s · 16.0 F/B | `8 × 16 × 4`, `4 rast` | 1,024 GFLOP/s | 2,048 GFLOP/s | 128 GFLOP/s (1:2) | ~16,612 kGE (**61.6 GF/MGE**) |
| `max16g` | 16 GiB / 8G / 6G (64 KiB) | `8ch / 4stk` · 64 GB/s · 64.0 F/B | `16 × 32 × 4`, `4 rast` | 4,096 GFLOP/s | 8,192 GFLOP/s | 512 GFLOP/s (1:2) | ~63,972 kGE (**64.0 GF/MGE**) |

- **Storamic-backed APU memory management (`g6lc_apu_storamic_mem.sv`):**
  1. Wraps the APU AXI4 master (`g6lc_apu_apmem` + `xfer`) in `g6lc_storamic_axi_gate` so Storamic `pause_req` / `policy_quiesce` / checkpoint save-restore cleanly drains every in-flight shader/raster/transfer beat before asserting `apu_paused_o` and acknowledging the new policy epoch.
  2. Stripes 256-byte cachelines across `StoramicChannels` (`1/2/4/8`) so multi-core `g6lc_apu_shcluster` dispatches scale memory bandwidth from 8 GB/s → 64 GB/s without bank conflicts, keeping the Roofline ridge point balanced (`8–16 FLOP/B` on `fpga128m`–`desktop4g`).
  3. Classifies addresses into four Storamic tiers (`0`=Guest SHM, `1`=Device-Local VRAM, `2`=ObjMem/PayMem, `3`=Storamic Durable Backing) for 128 MiB → 16 GiB SKUs.
- **Optimal FLOPs/area design choices:**
  1. `PageBytes = 64 KiB` for 2–16 GiB SKUs keeps the `g6lc_apu_vgpages` `tc_sram` bitmap ≤ 32 KiB (instead of 512 KiB at 4 KiB pages).
  2. Time-multiplexed `Alu64Ratio` (1:4 or 1:2) and `SfuRatio` (1:4 or 1:2) preserve full IEEE-754 `shaderFloat64` / transcendental compliance without diluting FP32 FMA density (`x11_2g` peaks at **~69.6 GFLOP/s per MGE**).
  3. `g6lc_apu_shcluster.sv` stripes compute `gx` across all `ShaderCores` and dispatches graphics batches round-robin with fair memory arbitration, overlapping core A memory latency with core B ALU execution.

### 3.4 8-FO4 Structural Timing Campaign & Low-FO4 Generator Rules (`sv-timing` `delay-v51`, Venus + DisplayPort)

All structural FO4 work in `corev_apu/` is constrained to `corev_apu/apu/`, `corev_apu/dp/`, and `corev_apu/hdmi/` on the live Venus + DisplayPort closure (82 files, 0 skipped under `sv-timing` `delay-v51` @ `5000 MHz`, `fo4_ps=20`, `margin=0.2`, `--package-mode packages` => 8.0 FO4 budget):

- **Low-FO4 Python Generators (enforced by `--check`):**
  - `corev_apu/apu/tools/shader/gen_sh_opcodes.py` emits **`g6lc_apu_sh_op_lut_pkg.sv`**: O(1) dense 512-bit opcode bitmaps (`APU_SH_OP_*_LO[o[8:0]]`) and 128-bit SPIR-V capability bitmap (`APU_SH_CAP_OK_LO[c[6:0]]`), replacing 50-to-257-arm comparator chains with <= 3-FO4 bit selects.
  - `corev_apu/apu/tools/gen_vn_tables.py` emits **`APU_VN_IMG_IS_BC`** (64-bit constant bitmask) and **`APU_VN_IMG_BC_CODEC[0:63]`** (4-bit direct LUT) so BC1–BC7 codec selection is a single bit/table index.
- **Shared Low-FO4 Primitives:** `corev_apu/apu/include/g6lc_apu_bitops_pkg.sv` supplies O(log2 64) binary-tree `f_ctz64`/`f_msb64`/`f_clz64` and a 128k-verified 6-step constant-shift `f_run_mask64` (zero variable shifts, zero 64-iteration serial loops).
- **Measured `r16` (`delay-v51`) Venus + DisplayPort Board & `hyp_redesign_corev_apu_8fo4` Migration (`83` files, `0` skipped):** Worst path across the post-Wave-59 streaming + DisplayPort closure reduced **`34,640.19 -> 45.25 FO4`** (`461.59 -> 883.98 MHz` vs `r10`, `+91.5%` / `1.92×` structural Fmax), **49/83 modules R2R-closed `<= 8.00 FO4`** (`46/83` Any-closed `<= 8.00 FO4`), `failing_paths` `733 -> 673`:
  - **APU FO4 kills (`ALGORITHMS-EXPERTS` multi-strategy transforms):** `vnfront` **`34,640.19 -> 38.75`** (`StFlScDec` + flat `gp_pay_w` + `+8B` `cp_scur_q`/`cp_dcur_q`), `apmem` **`1,464.27 -> 26.00`** (`-98.2%`, 17-bit `f_cl_ok` + row-local ID pool + staged `$countones` `fault_n_q`), `shwave` **`129.16 -> 45.25` (`883.98 MHz`, pre-registered `bi_gbase_*_q` + `mrd_cst_q` + `ls_wb_*_q`/`W_LSR` + `W_TUP`/`W_CHX2`/`W_BF1`/`W_DOT0`/`W_FCV0`/`W_SGR`/`W_AWE2`/`W_ATS1C` + `H-PT6` `f_bf_mask32`/`f_ctz8`/`f_pop8`/`f_ctz32`/`f_msb32`, `1,005/1,005` `tb_g6lc_apu_shwave` PASS)**, `rast` **`120.50 -> 38.00` (`1,052.6 MHz`, `0` combinational multipliers across the entire rasterizer via `A136` incremental `ec_q`/`ec_row_q` + radix-4 `f_dib_sel` + `H-PT1` split setup/clear stages + pre-registered `crec_ce_q`/`vso_unsw_rec_q`/`ga_ib_baddr_q`, `97/97` `tb_g6lc_apu_rast` `70,816` checks PASS)**, `cmdexec` **`53.20 -> 38.30`**, `vnpump` **`46.80 -> 35.40`** (`StCrRingP` + `bg_cand_q`), `vgctl` **`47.00 -> 35.50`** (`StMemChk` + `StMapEvMvP`/`StMapMvP` + cold `scanout_q`), `vnrep` `42.80 -> 35.94`, `vndec` **`38.65 -> 32.74`** (`StBlobChk`), `xfer` `43.10` (`A104` `push_frag` + exact radix-4 `mb3_q`, `36 -> 18` failing paths), `axi4_lite` **`40.90 -> 16.95`**, `tex_unit` **`33.27 -> 12.85`** (`-61.4%`), `tile_rcache` **`26.45 -> 6.90 R2R (CLOSED R2R) / 12.50 Any`**, **`apmem_cluster` `11.30 -> 8.00` (CLOSED)**, **`depth_pipe` `29.70 -> 6.50` (CLOSED)**, **`gs_asm` `10.00 -> 7.50` (CLOSED)**, **`shcluster` `10.00 -> 7.50` (CLOSED)**, `rop_pipe` **`7.50 R2R` (CLOSED R2R)**, `vgtop` **`8.00` (CLOSED)**, `drawq` **`5.50/7.50` (CLOSED)**, `tdma` **`4.50/7.75` (CLOSED)**, `th` **`5.50` (CLOSED)**, `xbar` **`1.00` (CLOSED)**, `dp_attach` **`0.50` (CLOSED)**, `xy_scoreboard` **`7.20` (CLOSED)**, `sys_mc` **`1.00` (CLOSED)**.
  - **DisplayPort 1.4 SST (`corev_apu/dp/`, 50/50 `tb_g6lc_dp_tx` PASS, ALL 6/6 MODULES STRICTLY `<= 8.00 FO4` CLOSED, `0` failing paths!):** `dp_8b10b` **`6.50` (CLOSED)**, `dp_display_top` **`17.70 -> 6.50` (CLOSED)**, `dp_link_train` **`9.70 -> 6.50` (CLOSED, 4+4 split `wait_cnt_q` + `rate_le_q`)**, `dp_stream` **`22.30 -> 7.50` (CLOSED, `A104` one-hot masked-OR `pfifo` read/write + sliced `msa_oh_q`/`tps2_oh_q` rings)**, `dp_scrambler` **`7.65` (CLOSED)**, `dp_aux` **`20.90 -> 7.90` (CLOSED)**.
  - **`hyp8` Workspace Adaptation (`corev_apu/apu/tools/stage_hyp8_apu.py`):** Synchronizes 102 RTL/pkg files + `Flist.hyp8_venus_dp` / `Flist.hyp8_apu_venus_overlay` / `Flist.hyp8_sim_venus_dp` into `build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/`, adds hartless `ApuHyp8Venus` (`apu_soc_legal` across 1×1 scalar, 1×2 SMT2, and 4×2 MC `hyp8`), and bridges `vgsys` AXI channels field-by-field across arbitrary `IdWidth`/`UserWidth` (`g6lc_axi::req_t`).

- **Isolated CTS-0..CTS-5 TDD & Rust Vulkan 1.4 Validation (`specs/architecture/cts-isolated-tdd-methodology.md`):** Maps all 31 `cts-*.md` files (98 `vk-default` lists, 3,247,552 cases, 762 `vkt*.cpp` sources) into 1,290 isolated SV tests (`verif/apu/sv/`) + selectable Rust local/remote Vulkan 1.4 3D-engine equivalents (`verif/apu/rust/`) with Venus-vs-Vulkan separation, 100% byte-identical 64-byte FNV-1a-64 parity, and custom Lua 5.4 Verilator tuning (`verif/apu/verilator/apu_cts_isolated_perf.lua`).

---

## 4. Quick-Check Cross-Validation Commands (Static, No Device Test Required)

```bash
# 1. Verify EVERY opcode in sh_opcodes.py against Khronos SPIRV-Headers grammar JSON
python3 -c '
import json, sys; sys.path.insert(0, "corev_apu/apu/tools/shader")
import sh_opcodes as T
g = {i["opcode"]: i for i in json.load(open("specs/SPIRV-Headers/include/spirv/unified1/spirv.core.grammar.json"))["instructions"]}
for c, n, fl, _ in T.ROWS:
    assert c in g and g[c]["opname"] == "Op" + n, (c, n)
print("OK:", len(T.ROWS), "opcodes match SPIRV-Headers grammar")
'

# 2. Regenerate & verify shader opcode SV tables (0 drift)
python3 corev_apu/apu/tools/shader/gen_sh_opcodes.py --check

# 3. Regenerate & audit Venus profile / wire tables against specs/venus-protocol
python3 corev_apu/apu/tools/gen_vn_tables.py --audit-profile

# 4. Syntax-check Python model/scanner/codegen tools
python3 -m py_compile corev_apu/apu/tools/shader/{sh_opcodes,spirv_scan,spirv_model,shader_vectors}.py corev_apu/apu/tools/gen_vn_tables.py
```
