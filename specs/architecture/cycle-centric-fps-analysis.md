# Cycle-Centric Graphics Pipeline Analysis & FPS Scaling Architecture

> **Status:** Active architectural analysis (2026-12-21). Companion to
> `specs/architecture/performance-area-scalability.md` (§1–§23) and
> `architecture/uncore/apu-perf-tuning.md`.
>
> **Methodological boundary:** This document uses `sv-timing` strictly as a
> **structural execution-path and serialization-topology analyzer** (register-to-register
> FSM bundling, cross-module port bridges, and `P10` valid/ready handshake locks).
> **FO4 reduction, register relocation, and frequency-closure tuning are explicitly
> excluded from the optimization objective.** Every design scheme here targets
> **intrinsic cycle count reduction** (`C_frame`) so that `FPS = f_clk / C_frame`
> rises from the logic of the pipeline's calculations and concurrency structure at a
> fixed clock frequency. `sv-timing` outputs are structural IR observations, never
> static timing analysis (STA) sign-off.

---

## 1. Evidence Provenance & Honesty Tags

Every quantitative figure in this document carries one of four provenance tags so
measured silicon-model numbers are never conflated with projections:

| Tag | Meaning | Primary Source |
|---|---|---|
| `[MEASURED RTL]` | Cycle-exact Verilator simulation counters on bit-exact checked RTL | `verif/tb/apu/run-apu-rast.sh` (97 cases, 70,816–70,817 checks), `verif/tb/apu/run-apu-perf.sh` |
| `[SV-TIMING STRUCTURAL]` | Read-only structural IR path, FSM bundle, cross-module bridge, and `P10` handshake-lock counts | `sv-timing analyze` (`ir-v6`, `delay-v51`, no `--correct` / no FO4 rewrite) |
| `[ANALYTICAL MODEL]` | Calibrated frame-cycle equation parameterized to current RTL | `corev_apu/apu/tools/apu_fps_model.py` (`1920×1080` / `2560×1080`, 500k tris, 2.5× overdraw, 64 FS insts @ 1 GHz) |
| `[PROJECTED SCHEME]` | Extrapolated cycle reduction from proposed architectural schemes (`CS-1`..`CS-7`) | Derived from intrinsic op-count & Little's Law bounds in §7 |

---

## 2. Structural Execution-Path Audit via `sv-timing` (Excluding FO4 Reduction)

Running read-only `sv-timing analyze` across the 12 core graphics-pipeline RTL modules
(`corev_apu/apu/g6lc_apu_{vgctl,vnfront,cmdexec,rast,shcluster,shcore,shwave,apmem,tex_unit,tile_buf,rop_wc,mmu}.sv`;
`1,137` paths, `4` cross-module port-bridged paths) exposes a sharp structural divide
between **four monolithic single-FSM sequencers** and **six lean streaming engines**.

### 2.1 Module Execution-Topology Table `[SV-TIMING STRUCTURAL]`

| Module | RTL Lines | FSM States (`S_`/`W_`*) | IR Nodes | IR Regions | Dominant Sequential Bundle (`independent_lhs_bundle` / `plain`) | `P10` Handshake Locks | Structural Role & Serialization Diagnosis |
|---|---:|---:|---:|---:|---|---:|---|
| `g6lc_apu_vgctl` | 1,933 | ctl-FSM | 662 | 83 | 560 nodes (`lhs=84`, `writes=560`) | **45** | VirtIO-GPU control queue, EDID, scanout flush; serialized per command |
| `g6lc_apu_vnfront` | 9,179 | vn-FSM | 3,303 | 64 | **3,133 nodes** (`plain` reg→reg) | 9 | Venus wire decoder; single command-at-a-time decode FSM |
| `g6lc_apu_cmdexec` | 5,707 | exec-FSM | 1,994 | 88 | **1,752 nodes** (`lhs=460`, `writes=1,752`) | **23** | Draw/dispatch record assembly; serializes ~57 memory reads per draw |
| `g6lc_apu_rast` | 7,046 | **256** | 2,651 | 77 | **2,526 nodes** (`lhs=275`, `writes=2,526`) | **19** | **Primary FPS wall:** Clear, Vtx, Clip, Setup, Scan, Interp, Early-Z, FS launch, ROP all share **one `st_q`** |
| `g6lc_apu_shcluster` | 568 | — | 92 | 69 | 8 nodes (`makespan=10`, `cycles=1`, `deps=0`) | 0 | Clean 1-cycle multi-core dispatcher; not a local bottleneck |
| `g6lc_apu_shcore` | 788 | — | 190 | 41 | 96 nodes (`lhs=19`, `writes=96`) | 8 | Wave slot container + SRAM arbitration wrapper |
| `g6lc_apu_shwave` | 11,160 | **275** | 3,373 | 138 | **2,476 nodes** (`lhs=454`, `writes=2,476`) + 119-arm `int_alu` | **207** | **Secondary FPS wall:** wave-serial SPIR-V FSM, lane-serial LSU/TX/SFU, 207 handshake-locked paths |
| `g6lc_apu_apmem` | 1,118 | 17 | 328 | 77 | 93 nodes (`plain`) + 59-node bundle | **60** | 8-port NR1 burst arbiter; 1-outstanding-per-port `P10` lock caps multi-core scaling |
| `g6lc_apu_tex_unit` | 297 | — | 95 | 28 | 14 nodes (`lhs=6`) | 20 | Lean 2-way texture cache + BC1–BC7 decoder (**not yet wired into `shwave` `W_TX*`**) |
| `g6lc_apu_tile_buf` | 266 | — | 63 | 36 | 11 nodes (`lhs=4`) | 20 | Lean 16×16 tile SRAM + 4×4 HiZ reject (wired when `TileBufEn=1`) |
| `g6lc_apu_rop_wc` | 262 | 5 | 59 | 7 | 32 nodes (`lhs=11`) | 4 | Lean 16× NR1 burst write-combiner (**not yet wired into `rast` `S_ROP_*`**) |
| `g6lc_apu_mmu` | 425 | 8 | 146 | 7 | 95 nodes (`lhs=15`) | 0 | Lean 2-level TLB + page-table walker |

### 2.2 Cross-Module Execution Boundaries (`sv-timing` `cross_module_paths[]`) `[SV-TIMING STRUCTURAL]`

`sv-timing` identified 4 port-bridged cross-module feedback seams where cycle-level
stalls propagate directly across module boundaries:

1. **`g6lc_apu_rast.u_tile_buf → g6lc_apu_rast.reg1/D`** via `tb_hiz_rej_w`, `px_rdata_o`, `px_rvalid_o`, `fsi_granted_o`, `res_valid_o`: couples tile-buffer early-Z rejection directly into `rast`'s monolithic `st_q` next-state transition.
2. **`g6lc_apu_shcore.i_wave → g6lc_apu_shcore.out0`** via `mem_re_o`/`mem_we_o`/`mem_addr_o`/`ot_req_valid_o`/`prog_addr_o`: every wave memory and texture request exits through a single handshake-locked port.
3. **`g6lc_apu_shcluster.i_core{,0} → g6lc_apu_shcluster.out0`** via `core_wready`/`m_re`/`m_we`/`m_addr`: all `ShaderCores` arbitrate onto a single shared requester port into `g6lc_apu_apmem`.

### 2.3 Key Structural Insight (Without FO4 Tuning)

`sv-timing` proves **why** simple parameter widening hits a ceiling:
- **Monolithic time-multiplexing:** `g6lc_apu_rast` (`256` states, `2,526` IR nodes in one `always_ff` bundle) cannot scan quad `N+1` while interpolating pixel `N` or retiring ROP pixel `N-1`. Every stage pays **additive serial cycles** instead of **pipelined max-stage makespan**.
- **Pervasive `P10` single-outstanding handshake locks:** `g6lc_apu_shwave` (`207` locks) and `g6lc_apu_apmem` (`60` locks) expose memory round-trip latency directly in the execution CPI rather than hiding it under multi-outstanding credits or wave switching.
- **Orphaned streaming accelerators:** `g6lc_apu_tex_unit` (`95` nodes) and `g6lc_apu_rop_wc` (`59` nodes) are already built, lean, and verified in isolation, yet the hot paths in `g6lc_apu_shwave` (`W_TX*`) and `g6lc_apu_rast` (`S_ROP_*`) still execute through their monolithic FSMs.

---

## 3. Adapted Call-Stack Cycle Notation (`G6LC cyc-stack`)

To reason about graphics pipeline throughput with the precision of Linux `perf report --call-graph`
while remaining faithful to RTL state machines and parameter scaling, we define
**`G6LC cyc-stack`** notation.

### 3.1 Grammar

```text
<incl_pct>% (<self_pct>%)  [cy=<incl_cy> | self=<self_cy> | ops=<N> | cpi=<cy/op> | lock=<tags>]
  └─ <module>::<stage_or_fsm>(@<param_expr>)
```

- **`incl_pct%` / `cy=<incl_cy>`**: Inclusive fraction and cycle count of the parent frame (this stage plus all callees/wait loops it blocks on).
- **`(self_pct%)` / `self=<self_cy>`**: Exclusive cycles spent inside this stage's own combinational/FSM transitions (excluding downstream waits).
- **`ops=<N>` / `cpi=<cy/op>`**: Operation count (draws, triangles, quads, fragments, pixels, instructions, bursts) and intrinsic cycles per operation.
- **`@<param_expr>`**: The `apu_cfg_t` parameter(s) governing this node's cycle denominator or skip factor (e.g., `@ClearBurstBeats=8`, `@ShaderCores=4*ShaderLanes=8`).
- **`lock=<tags>`**: Structural serialization reason(s), mapped from `sv-timing` and RTL inspection:
  - `FSM:mono` — serialized on a single shared state register (`st_q` / `wst_q`).
  - `P10:lock` — 1-outstanding valid/ready handshake stall (no latency hiding).
  - `MEM:rt` — memory/AXI round-trip latency exposed on critical path.
  - `FP:div` — non-pipelined floating-point reciprocal/divider latency (~14–16 cy).
  - `LANE:ser` — loops serially over `0..ShaderLanes-1` instead of SIMT-parallel.
  - `ARB:Nto1` — `N` requesters contending on 1 downstream memory/arbiter port.

### 3.2 Fundamental Cycle Equations

1. **Frame Rate Identity (Fixed Clock):**
   $$\mathrm{FPS} = \frac{f_{\text{clk}}}{C_{\text{frame}}}$$
2. **Serial Monolithic Aggregation (Current `g6lc_apu_rast`):**
   $$C_{\text{frame}}^{\text{serial}} = C_{\text{cmd}} + C_{\text{clr}} + C_{\text{vtx}} + C_{\text{setup}} + C_{\text{scan}} + C_{\text{interp}} + C_{\text{frag}} + C_{\text{rop}} + C_{\text{sync}}$$
3. **Decoupled Pipelined Makespan (Target Architecture `CS-1..CS-7`):**
   $$C_{\text{frame}}^{\text{pipe}} = C_{\text{cmd,ovh}} + \max\!\left(C_{\text{vtx}},\, C_{\text{setup}},\, C_{\text{scan}},\, C_{\text{interp}},\, C_{\text{frag}},\, C_{\text{rop}},\, C_{\text{mem,bw}}\right) + C_{\text{drain}}$$
4. **Parallel Work Partitioning with Shared-Port Cap (Amdahl + Little's Law):**
   $$C_{\text{stage}}(P) = \max\!\left(\frac{W_{\text{par}}}{P} + W_{\text{ser}},\; \frac{B_{\text{stage}}}{BW_{\text{port}}},\; \frac{N_{\text{req}} \cdot L_{\text{rt}}}{O_{\text{max}}}\right)$$
   where $P$ is parallel width (`ShaderCores`, `RastPipes`, `InterpFmaLanes`), $B_{\text{stage}}$ is byte traffic, $BW_{\text{port}}$ is arbiter bandwidth (`8 B/clk` per AXI beat), $L_{\text{rt}}$ is memory round-trip latency, and $O_{\text{max}}$ is max outstanding requests per port (`1` today under `P10:lock`).
5. **Burst Amortization:**
   $$C_{\text{xfer}}(N_{\text{beats}}, K_{\text{burst}}) = \left\lceil\frac{N_{\text{beats}}}{K_{\text{burst}}}\right\rceil \cdot (L_{\text{setup}} + K_{\text{burst}})$$
   (Explains why `ClearBurstBeats=8` cuts `S_CLR` by `−54%` measured RTL: `L_setup` is paid once per 8 beats instead of once per beat.)
6. **Bottleneck Attribution:**
   $$s^* = \arg\max_{s \in \text{stages}} \frac{\partial C_{\text{frame}}}{\partial C_s} \cdot C_s$$

---

## 4. High-Level Graphics Pipeline Coverage (End-to-End S0 → S13 + Compute)

```text
[S0 Host / Mesa Venus] ──► [S1 g6lc_apu_vgctl] ──► [S2 g6lc_apu_vnfront] ──► [S3 g6lc_apu_cmdexec]
                                 │ (scanout/EDID)                                   │
                                 ▼                                       ┌──────────┴──────────┐
                       [S11 DisplayPort SST /                            │ Graphics            │ Compute
                        QEMU T_SCANOUT_FLUSH]                            ▼                     ▼
                                                              [S4–S8 g6lc_apu_rast]   [g6lc_apu_shcluster]
                                                                ├─ S4 Vtx Gather/Cache  ├─ Workgroup-X stripe
                                                                ├─ S5 TES/GS (TessGsEn) │  across ShaderCores
                                                                ├─ S6 Setup/Clip/Pref   └─► g6lc_apu_shcore[0..N-1]
                                                                ├─ S7 2×2 Scan (SQ)           └─► g6lc_apu_shwave
                                                                ├─ S8 Early-Z / Interp               ├─ ALU/FMA/ALU64
                                                                └─ S9 FS Batch ──────────────────────┘ (W_TX* → tex_unit)
                                                                       │
                                                                       ▼
                                                              [S10 ROP / Blend / Merge] ──► (g6lc_apu_rop_wc)
                                                                       │
                                                                       ▼
                                                              [S12 g6lc_apu_apmem (8→1 NR1)] ──► [g6lc_apu_mmu] ──► AXI/DRAM
```

### 4.1 Stage-by-Stage Intrinsic Cycle Decomposition

| Stage | Module(s) | Intrinsic Operation Sequence | Current Cycle Cost | Bound Type | Primary Bottleneck Tag |
|---|---|---|---:|---|---|
| **S0/S1** Ingress & Display | `g6lc_apu_vgctl` | Virtqueue fetch, Venus cmd ring kick, `GET_DISPLAY_INFO`, `GET_EDID`, `RESOURCE_FLUSH` | ~150–400 cy/kick; <0.1% of frame | Latency | `P10:lock` (45) |
| **S2** Venus Decode | `g6lc_apu_vnfront` | Decode Vulkan wire packets into internal record RAM | ~8–24 cy/cmd; <0.1% of frame | Latency | `FSM:mono` (3,133 nodes) |
| **S3** Draw Assembly | `g6lc_apu_cmdexec` | Fetch pipeline, descriptors, bindings, push constants, render-pass recs (~57 mem reads) | **~400 cy/draw** (`~80k` cy @ 200 draws) | Latency | `FSM:mono` (1,752) + `P10:lock` (23) |
| **S4** Vertex Fetch & VS | `g6lc_apu_rast` + `shcluster` | Index/attr gather (`S_DR_*`), TP5 vertex cache lookup (`VtxCacheEntries`), VS wave launch | **~105–316 cy/tri** (uncached → cached + 4–8 cores) | Latency (gather) + Throughput (VS) | `P10:lock` + `FSM:mono` |
| **S5** Tess & Geometry | `g6lc_apu_rast` (`TessGsEn`) | Hardware TES patch subdivision + GS primitive emit | Capability-gated (`0` when unused) | Throughput | `FSM:mono` |
| **S6** Clip, Setup, Prefetch | `g6lc_apu_rast` (`S_PR_*`, `S_PR_VB`) | Edge equations, area/cull, 1/area div, varying plane prefetch (2-beat NR1 burst when `RopFastEn=1`) | **~22–40 cy/tri** (`−2.8%` measured w/ `S_PR_VB`) | Latency | `FP:div` + `FSM:mono` |
| **S7** Scan & Coverage | `g6lc_apu_rast` (`S_SCAN`) | 2×2 quad edge eval; dual-quad empty-span skip (`ec - (edy<<<9)`) when `ScanQuadsPerClk=2` | **1 cy / 2×2 quad** (or **1 cy / 4×2 empty** w/ `SQ=2`) | Throughput | `FSM:mono` (stalls during `S_F_*`) |
| **S8** Early-Z & Interp | `g6lc_apu_rast` (`S_F_*`) + `tile_buf` | 4×4 HiZ reject (`TileBufEn`), D32 early-Z (`rdiv_q` overlap), `1/wsum` div, vec4 varying FMA (`InterpFmaLanes`) | **~36 cy/pix** (`IFMA=4`, down from `~96` legacy) | **Throughput (PRIMARY WALL @ Perf/Ultra)** | `FSM:mono` + `FP:div` |
| **S9** Fragment Shading | `shcluster` → `shcore` → `shwave` | Round-robin 8-frag batch dispatch, SPIR-V exec (`ShaderCores × ShaderLanes`), texture `W_TX*` | **~4 cy/inst ÷ (`Cores × Lanes`)**; texture `~18–40 cy/sample` | **Throughput (PRIMARY WALL @ Baseline)** | `FSM:mono` (2,476) + `P10:lock` (207) + `LANE:ser` |
| **S10** ROP & Merge | `g6lc_apu_rast` (`S_ROP_*`) | 2-beat FS-out read (`S_ROP_RB`), blend/depth write, fused `S_ROP_WR`+`S_ROP_NX`, active-attachment skip (`RopFastEn`) | **~12–24 cy/pix** (`−39.1%` measured vs. legacy) | Latency / BW | `FSM:mono` + `P10:lock` (no `rop_wc` yet) |
| **S11** Clear, Present & Sync | `g6lc_apu_rast` (`S_CLR_*`), `vgctl`, `dp` | NR1 burst clear (`ClearBurstBeats=8` = 16 px/burst), fence drain, scanout flush / DP SST | **~0.5–1.2 cy/pix** clear (`−54%` measured); sync drain per barrier | Bandwidth (clear) / Latency (fence) | `MEM:rt` |
| **S12** Memory & MMU | `g6lc_apu_apmem` + `g6lc_apu_mmu` | 8-port round-robin NR1 burst arbiter, SRAM record carve, 2-level TLB + PTW | **8 B/clk peak**; 1 outstanding/port (`P10:lock`) | Bandwidth + Latency | `ARB:8to1` + `P10:lock` (60) |
| **Compute** Dispatch | `g6lc_apu_shcluster` | Stripes workgroup-X statically across all `ShaderCores`; bypasses `g6lc_apu_rast` completely | Linear in `ShaderCores` until `apmem` `ARB:8to1` saturates | Throughput → Memory BW | `ARB:8to1` + `P10:lock` |

**Graphics vs. Compute scaling divergence:** Compute dispatches stripe workgroups directly across `ShaderCores` inside `g6lc_apu_shcluster` (`1-cycle` dispatch, `0` rasterizer involvement), so compute scales nearly linearly up to `apmem` port saturation. Graphics draws funnel every triangle and fragment through the single `g6lc_apu_rast` instance (`S4–S8`, `S10`), so scaling `ShaderCores` past `4` rapidly exposes `g6lc_apu_rast`'s serial `S_F_*` + `S_ROP_*` cycles.

---

## 5. `perf`-Style `cyc-stack` Profiles

### 5.1 Profile A — Measured RTL Rasterizer Microbench (`tb_g6lc_apu_rast`, 97 Cases) `[MEASURED RTL]`

```text
LEGACY DEFAULT (CB=1, SQ=1, IFMA=2, RF=0, TB=0, VTX=0) — 70,816 checks PASS
100.0% (  0.0%) [cy=3,131,832 | self=0 | lock=FSM:mono]  g6lc_apu_rast::frame_suite
 ├─ 56.4% (56.4%) [cy=1,767,215 | lock=FSM:mono,FP:div]  g6lc_apu_rast::S_F_interp(@InterpFmaLanes=2)
 ├─ 30.5% (30.5%) [cy=  956,694 | lock=FSM:mono,P10]     g6lc_apu_rast::S_ROP_merge(@RopFastEn=0)
 ├─  5.1% ( 5.1%) [cy=  159,708 | lock=P10:lock,MEM:rt]  g6lc_apu_rast::S_CLR_single(@ClearBurstBeats=1)
 ├─  2.4% ( 2.4%) [cy=   75,052 | lock=FSM:mono,FP:div]  g6lc_apu_rast::S_PR_setup_prefetch(@RopFastEn=0)
 ├─  0.9% ( 0.9%) [cy=   27,583 | lock=FSM:mono]         g6lc_apu_rast::S_SCAN(@ScanQuadsPerClk=1)
 └─  4.7% ( 4.7%) [cy=  145,580 | lock=FSM:mono]         g6lc_apu_rast::vtx_fs_ctrl_misc

FAST-PIPE WAVE-3 (CB=8, SQ=2, IFMA=4, RF=1, TB=0, VTX=0) — 70,816 checks PASS (−32.6% / 1.48x)
100.0% (  0.0%) [cy=2,112,037 | Δ=-1,019,795 (-32.6%)]   g6lc_apu_rast::frame_suite
 ├─ 57.4% (57.4%) [cy=1,213,291 | Δ=-31.3% | lock=FSM:mono,FP:div] g6lc_apu_rast::S_F_interp(@InterpFmaLanes=4,rdiv_q)
 ├─ 27.6% (27.6%) [cy=  582,303 | Δ=-39.1% | lock=FSM:mono,P10]    g6lc_apu_rast::S_ROP_merge(@RopFastEn=1,S_ROP_RB)
 ├─  3.5% ( 3.5%) [cy=   73,536 | Δ=-54.0% | lock=MEM:rt]          g6lc_apu_rast::S_CLR_burst(@ClearBurstBeats=8)
 ├─  3.5% ( 3.5%) [cy=   72,958 | Δ= -2.8% | lock=FSM:mono,FP:div] g6lc_apu_rast::S_PR_setup_prefetch(@S_PR_VB)
 ├─  1.1% ( 1.1%) [cy=   22,435 | Δ=-18.7% | lock=FSM:mono]        g6lc_apu_rast::S_SCAN(@ScanQuadsPerClk=2)
 └─  7.0% ( 7.0%) [cy=  147,514 | lock=FSM:mono]                   g6lc_apu_rast::vtx_fs_ctrl_misc
```
*(Full-perf `+ TB=1, VTX=32` measures `2,209,237` cycles / `−29.5%`, `70,817` checks PASS, Yosys `483,005` cells, `0` latches; on tiny stub-VS test cases `VtxCacheEntries=32` tag lookup adds slight overhead that amortizes strongly on real indexed 3D meshes.)*

### 5.2 Profile B — Calibrated 1080p / 2560×1080 Reference Frame @ 1 GHz `[ANALYTICAL MODEL]`

Reference workload: `500,000` triangles, `2.5×` overdraw, `64` FS instructions, `200` draws (`apu_fps_model.py --preset all`):

```text
1) ApuVenus BASELINE (1920x1080, 1c×8L, 32w, CB=1, SQ=1, IFMA=2, RF=0, TB=0, VTX=0) → 0.65 FPS
100.0% ( 0.0%) [cy=1.53 G | FPS=0.65 | wall=FRAG]        apu_frame::1080p
 ├─ 56.8% (56.8%) [cy=870.9 M | lock=FSM:mono,P10(207)]  g6lc_apu_shwave::fs_exec(@Cores=1,Lanes=8)
 ├─ 32.4% (32.4%) [cy=497.7 M | lock=FSM:mono,FP:div]    g6lc_apu_rast::scan_and_interp(@SQ=1,IFMA=2)
 ├─ 10.3% (10.3%) [cy=158.0 M | lock=FSM:mono,P10]       g6lc_apu_rast+shwave::vertex(@VTX=0,Cores=1)
 ├─  0.3% ( 0.3%) [cy=  5.0 M | lock=P10:lock]           g6lc_apu_rast::S_CLR(@CB=1)
 ├─  0.2% ( 0.2%) [cy=  3.0 M | lock=FSM:mono,P10]       g6lc_apu_rast::S_ROP(@RF=0)
 └─  0.0% ( 0.0%) [cy= 80.0 k | lock=P10:lock(23)]       g6lc_apu_cmdexec::draw_setup

2) ApuVenusPerf (1920x1080, 4c×8L, 32w, CB=8, SQ=2, IFMA=4, RF=1, TB=1, VTX=32) → 2.43 FPS (3.73x)
100.0% ( 0.0%) [cy=411.2 M | FPS=2.43 | wall=BALANCED]   apu_frame::1080p
 ├─ 42.4% (42.4%) [cy=174.2 M | lock=FSM:mono,P10(207)]  g6lc_apu_shwave::fs_exec(@Cores=4,Lanes=8,TB=1)
 ├─ 41.9% (41.9%) [cy=172.1 M | lock=FSM:mono,FP:div]    g6lc_apu_rast::scan_and_interp(@SQ=2,IFMA=4,TB=1)
 ├─ 14.9% (14.9%) [cy= 61.2 M | lock=FSM:mono,P10]       g6lc_apu_rast+shwave::vertex(@VTX=32,Cores=4)
 ├─  0.6% ( 0.6%) [cy=  2.4 M | lock=MEM:rt]             g6lc_apu_rast::S_CLR(@CB=8)
 ├─  0.3% ( 0.3%) [cy=  1.2 M | lock=FSM:mono,P10]       g6lc_apu_rast::S_ROP(@RF=1)
 └─  0.0% ( 0.0%) [cy= 80.0 k | lock=P10:lock(23)]       g6lc_apu_cmdexec::draw_setup

3) ApuVenusUltra (2560x1080, 8c×8L, 64w, CB=8, SQ=2, IFMA=4, RF=1, TB=1, VTX=64) → 2.78 FPS (4.27x / ~5.7x/px)
100.0% ( 0.0%) [cy=359.3 M | FPS=2.78 | wall=SCAN+INTERP] apu_frame::2560x1080
 ├─ 63.9% (63.9%) [cy=229.5 M | lock=FSM:mono,FP:div]    g6lc_apu_rast::scan_and_interp(@SQ=2,IFMA=4,TB=1) ◄── NEW WALL
 ├─ 25.9% (25.9%) [cy= 92.9 M | lock=FSM:mono,P10(207)]  g6lc_apu_shwave::fs_exec(@Cores=8,Lanes=8,TB=1)
 ├─  8.9% ( 8.9%) [cy= 32.0 M | lock=FSM:mono,P10]       g6lc_apu_rast+shwave::vertex(@VTX=64,Cores=8)
 ├─  0.9% ( 0.9%) [cy=  3.2 M | lock=MEM:rt]             g6lc_apu_rast::S_CLR(@CB=8)
 ├─  0.4% ( 0.4%) [cy=  1.6 M | lock=FSM:mono,P10]       g6lc_apu_rast::S_ROP(@RF=1)
 └─  0.0% ( 0.0%) [cy= 80.0 k | lock=P10:lock(23)]       g6lc_apu_cmdexec::draw_setup
```

**What `cyc-stack` immediately exposes:** Going from `ApuVenus` → `ApuVenusPerf` → `ApuVenusUltra` shrinks fragment shading by **9.4×** (`870.9 M → 92.9 M` cycles), but **`g6lc_apu_rast::scan_and_interp` becomes 63.9% of the entire frame**. Adding more shader cores (`8 → 16`) without breaking `g6lc_apu_rast`'s serial `S_F_*` bottleneck can yield at most `1 / (1 - 0.13) = 1.15×` additional FPS.

---

## 6. Parameterization & Scaling Laws Across Every Code Path

All 10 live `apu_cfg_t` throughput knobs (`corev_apu/include/g6lc_apu_cfg_pkg.sv`) default to `0` (preserving bit- and cycle-identical legacy RTL) and are legality-checked by `apu_cfg_legal` (`verif/tb/apu/tb_apu_cfg_throughput.sv`, 71 checks PASS).

| `apu_cfg_t` Parameter | Legal Values (`0`=legacy) | Code Path(s) Governed | Scaling Law | Bound Class | Bottleneck-Migration Trap |
|---|---|---|---|---|---|
| `ShaderCores` | `{1, 2, 4, 8, 16}` (`0→1`) | `g6lc_apu_shcluster` → `shcore[0..N-1]` (VS, FS, Compute) | `~1/N` on ALU-heavy shaders & compute | Throughput | Past `4` cores, graphics stalls on single `g6lc_apu_rast` (`64%`) and `apmem` `8→1` port |
| `ShaderLanes` | `{4, 8}` (`0→8`) | `g6lc_apu_shwave` SIMT width (`ls_lane_q[2:0]`) | `~1/L` on ALU; `1×` (no gain) on `LANE:ser` LSU/TX | Throughput | Widening beyond 8 requires widening `ls_lane_q` and RF ports; lane-serial ops do not scale |
| `MaxWaves` | `{8, 16, 32, 64}` (`0→32`) | `g6lc_apu_shcore` wave pool occupancy | Hides `MEM:rt` only when waves can interleave | Latency-hiding | Limited today by `P10:lock` (1 outstanding per core port) |
| `TileBufEn` | `{0, 1}` | `g6lc_apu_tile_buf` (16×16 tile SRAM + 4×4 HiZ) | Cuts overdrawn FS+ROP by `~(1 - rej_rate)` (`~35–50%` at 2.5× overdraw) | Overdraw / BW | Zero gain on `1.0×` overdraw or back-to-front transparent draws |
| `VtxCacheEntries` | `{0, 16, 32, 64}` | `g6lc_apu_rast` TP5 post-transform vertex cache | Cuts VS work by `~2–4×` on indexed 3D meshes | Reuse / Latency | Adds small tag-lookup cycles on non-indexed or trivial stub-VS microbenches |
| `ClearBurstBeats` | `{1, 2, 4, 8}` (`0→1`) | `g6lc_apu_rast` `S_CLR_B`/`S_CLR_BW` NR1 bursts | `~2.17×` at `8` (64 B / 16 RGBA8 px per burst, 4 KiB clamped) | Bandwidth | Frame clear is `<1%` of 3D frames; largest win on render-pass-heavy / clear-heavy workloads |
| `ScanQuadsPerClk` | `{1, 2}` (`0→1`) | `g6lc_apu_rast` `S_SCAN` (`f_lcov_nx`, zero extra multipliers) | `−18.7%` measured scan; `2×` across empty bbox spans | Throughput | Only skips empty quads; covered quads still serialize into `S_F_*` |
| `InterpFmaLanes` | `{2, 4}` (`0→2`) | `g6lc_apu_rast` `S_F_V0`, `S_F_LE0`, `rdiv_q` overlap | `−31.3%` measured interp (`9→5` cy/vec4 varying) | Throughput + FP Latency | Still bounded by `FSM:mono` + `FP:div` (`1/wsum` ~14 cy/pix) |
| `RopFastEn` | `{0, 1}` | `g6lc_apu_rast` `S_ROP_WR`+`NX` fusion, `S_ROP_RB`, `S_PR_VB`, active-CA skip | `−39.1%` measured merge; `−2.8%` setup (`mpn −1,047`) | Latency / FSM | Still writes 1 pixel/txn to `apmem` until `g6lc_apu_rop_wc` is wired |
| `TessGsEn` | `{0, 1}` | `g6lc_apu_rast` hardware TES + GS | Enables Vulkan TES/GS; amplifies triangle count | Capability | Does not raise raster FPS; can increase `S6–S8` load when active |

---

## 7. Cycle-Centric Design Schemes Toward 30–60+ FPS (Excluding FO4 Reduction)

Extrapolating directly from the `sv-timing` topology (§2) and `cyc-stack` bottlenecks (§5),
seven **purely cycle-centric** architectural schemes break the monolithic FSM and `P10`
handshake walls while preserving `default=0` bit-exact legacy compatibility:

| Scheme | Target Bottleneck (`cyc-stack`) | Intrinsic Logic / Architecture Change | New `apu_cfg_t` Parameter | Expected Stage Reduction `[PROJECTED SCHEME]` | Ordering / Correctness Invariant |
|---|---|---|---|---|---|
| **CS-1 (FP6-C)** | `g6lc_apu_rast::S_F_interp` (`42–64%` of frame, `FSM:mono` + `FP:div`) | Decouple `S_F_*` into a streaming 1-pixel/clk pipelined interpolator (pipelined Newton-Raphson `1/wsum` + 4-lane vec4 FMA pipeline + input/output skid FIFOs) | `InterpPipeEn` (`0/1`) | `~36 → 1–2 cy/pix` throughput (`~18×` interp speedup) | Exact IEEE-754 FMA ordering; identical pixel emission order to `S_SCAN` |
| **CS-2 (FP10-A)** | `g6lc_apu_rast::S_ROP_merge` (`28%` microbench, `P10:lock`) | Wire existing `g6lc_apu_rop_wc` (59 nodes, already verified) between `S_ROP_WR` and `g6lc_apu_apmem` to coalesce 16 pixels into 8-beat NR1 bursts | `RopWcEn` (`0/1`) | `~4–8×` ROP memory-traffic reduction | Flush `rop_wc` on render-pass end, barrier, and `RESOURCE_FLUSH` |
| **CS-3 (Multi-Pipe)** | `g6lc_apu_rast` single-instance ceiling (`S_SCAN`+`S_F`+`S_ROP`) | Instantiate `RastPipes ∈ {1, 2, 4}` screen-space 16×16 tile-partitioned rasterizers, each owning a disjoint `TileBuf` + `RopWc` slice | `RastPipes` (`{1,2,4}`) | `~P×` linear scaling of scan, interp, Early-Z, and ROP | Disjoint `(tile_x, tile_y) mod P` guarantees zero inter-pipe pixel hazards |
| **CS-4 (FP9 Tex)** | `g6lc_apu_shwave::W_TX*` (`207` `P10` locks, `LANE:ser`) | Wire existing `g6lc_apu_tex_unit` (95 nodes, 2-way cache + BC1–BC7) to `shcore` so texture fetches stream across lanes with cache hit in `~2–4 cy` | `TexUnitEn` (`0/1`) | `~5–10×` texture-heavy shader speedup | Cache invalidate on image barrier / transfer write |
| **CS-5 (TP3 Wave Pipe)** | `g6lc_apu_shwave::fs_exec` (`26–42%` of frame, `~4 cy/inst`) | Banked RF (`TP3a`) + pipelined decode-ahead / 1-inst/clk wave issue (`TP3`) across active waves | `WavePipeEn` (`0/1`) | `~4 → 1.2–1.5 cy/inst` (`~2.7–3.3×` shader IPC) | Scoreboard preserves RAW/WAW per-wave register hazards |
| **CS-6 (FP4 Vtx Burst)** | `g6lc_apu_rast` vertex gather + `cmdexec` (`9–15%` of frame) | Multi-beat NR1 burst vertex-attribute gather (`S_DR_*`) + descriptor-record burst prefetch in `cmdexec` | `VtxBurstEn` (`0/1`) | `~2–3×` vertex fetch & draw-setup reduction | 4 KiB AXI boundary clamp; exact attribute alignment |
| **CS-7 (NR1 Credits)** | `g6lc_apu_apmem` (`60` `P10` locks, `ARB:8to1`) | Allow `MemOutstPerPort ∈ {1, 2, 4}` outstanding tagged requests per requester port using existing NR1 slot table | `MemOutstPerPort` (`{1,2,4}`) | Hides `MEM:rt` under `ShaderCores ≥ 8` & `RastPipes ≥ 2` | Per-port address-hazard table + fence drain on all in-flight tags |

### 7.1 Extrapolated Theoretical FPS Ladder (`1920×1080`, 500k tris, 2.5× overdraw, 64 FS insts @ 1 GHz)

| Step | Configuration | Total Frame Cycles | Theoretical FPS @ 1 GHz | Dominant Remaining Wall | Provenance |
|---|---|---:|---:|---|---|
| **R0** | `ApuVenus` (legacy baseline) | `1,534 M` | `0.65 FPS` | Fragment shading (`57%`) | `[ANALYTICAL MODEL]` |
| **R1** | `ApuVenusPerf` (current Wave-3 RTL) | `411.2 M` | `2.43 FPS` | Balanced FS (`42%`) / Scan+Interp (`42%`) | `[ANALYTICAL MODEL]` |
| **R2** | `ApuVenusPerf` + **CS-1** (`InterpPipeEn=1`) + **CS-2** (`RopWcEn=1`) | `~245 M` | `~4.1 FPS` | Fragment shading (`~71%`) | `[PROJECTED SCHEME]` |
| **R3** | R2 + `ShaderCores=8` + **CS-5** (`WavePipeEn=1`) + **CS-4** (`TexUnitEn=1`) | `~95 M` | `~10.5 FPS` | Vertex gather (`~34%`) + Scan (`~28%`) + FS (`~34%`) | `[PROJECTED SCHEME]` |
| **R4** | R3 + **CS-3** (`RastPipes=4`) + **CS-6** (`VtxBurstEn=1`) + **CS-7** (`MemOutstPerPort=4`) | `~28–36 M` | **`~28–36 FPS`** | Pipelined makespan balanced across FS / Scan / DRAM BW | `[PROJECTED SCHEME]` |
| **R5** | R4 + `ShaderCores=16` (`128` lanes) + dual-channel `apmem` (`16 B/clk`) | `~16–20 M` | **`~50–62 FPS`** | Memory bandwidth / scene geometry | `[PROJECTED SCHEME]` |

---

## 8. Implementation-Order Heuristics & Segment Card

### 8.1 Implementation-Order Heuristics (Ordinal, Not Weights)

| Trigger | Priority | Smallest Useful Action | Reject / Defer When |
|---|---|---|---|
| `scan_and_interp > 40%` of frame (`ApuVenusPerf` / `Ultra`) | **1 (Highest)** | **CS-1 (`InterpPipeEn`)**: decouple `S_F_*` into streaming 1-pix/clk pipe | Do not add `ShaderCores > 8` before CS-1 lands |
| `S_ROP` memory transactions serialize `apmem` | **2** | **CS-2 (`RopWcEn`)**: wire existing `g6lc_apu_rop_wc` into `g6lc_apu_rast` | Defer multi-pipe ROP until single-pipe WC is verified bit-exact |
| `W_TX*` stalls on textured 3D scenes | **3** | **CS-4 (`TexUnitEn`)**: wire existing `g6lc_apu_tex_unit` into `g6lc_apu_shcore` | Defer anisotropic/trilinear until bilinear+BC1–7 path closes |
| `fs_exec > 50%` after CS-1/CS-2 | **4** | **CS-5 (`WavePipeEn`)**: banked RF + decode-ahead in `g6lc_apu_shwave` | Never drop RAW/WAW hazard checks; keep `default=0` bit-exact |
| Single-rasterizer scan/setup caps FPS at `>10 FPS` | **5** | **CS-3 (`RastPipes=2/4`)** + **CS-6 (`VtxBurstEn`)** + **CS-7 (`MemOutstPerPort`)** | Do not partition tiles without per-tile flush/barrier proof |

### 8.2 Segment Card (`CYC-FPS-2026-12-21`)

- **Question:** Excluding FO4 reduction, which intrinsic cycle bottlenecks limit LibreCore APU graphics FPS today, how do all 10 current throughput knobs scale across the pipeline, and what cycle-centric architecture schemes reach 30–60 FPS?
- **Envelope:** 12 core APU graphics RTL modules (`corev_apu/apu/g6lc_apu_*.sv`), `sv-timing` read-only structural analysis (`ir-v6`, `delay-v51`), measured `tb_g6lc_apu_rast` (97 cases), calibrated `apu_fps_model.py` (`1920×1080` / `2560×1080` @ 1 GHz).
- **Observations:** `sv-timing` reveals 4 monolithic single-FSM sequencers (`vnfront` 3,133 nodes, `rast` 2,526 nodes / 256 states, `shwave` 2,476 nodes / 275 states / 207 `P10` locks, `cmdexec` 1,752 nodes) alongside 4 lean streaming blocks (`shcluster`, `tex_unit`, `tile_buf`, `rop_wc`), two of which (`tex_unit`, `rop_wc`) are not yet wired into the hot paths. Wave-3 measured RTL cuts rasterizer cycles by `−32.6%` (`3.13M → 2.11M`), lifting 1080p theoretical FPS from `0.65` to `2.43` (`ApuVenusPerf`) and `2.78` (`ApuVenusUltra` 2560×1080), where `scan+interp` becomes `63.9%` of the frame.
- **Discriminator:** Any optimization must reduce `C_frame` on bit-exact checked Verilator runs (`run-apu-rast.sh` / `run-apu-perf.sh`) at constant clock frequency while keeping default `apu_cfg_t` (`0`) cycle- and bit-identical.
- **Limits:** `sv-timing` provides structural path/lock visibility, not STA sign-off; projected `CS-1..CS-7` FPS figures are analytical bounds pending RTL implementation and synthesis area/timing verification.
- **Next artifact:** Implement **CS-1 (`InterpPipeEn`)** and **CS-2 (`RopWcEn`)** behind `apu_cfg_t` knobs with A/B bit-exact `tb_g6lc_apu_rast` cycle verification.

---

## 9. Wave-4 Implementation & Measured RTL Validation (`InterpPipeEn`, `VtxBurstEn`, `RopWcEn`)

Following the heuristics in §8.1, three Wave-4 cycle-centric knobs were implemented in
`corev_apu/apu/g6lc_apu_rast.sv` and plumbed through `apu_cfg_t` (`g6lc_apu_cfg_pkg.sv` →
`g6lc_apu_sys` → `g6lc_apu_vgsys` → `g6lc_apu_vgtop` → `g6lc_apu_rast`), with all knobs
defaulting to `0` (exact legacy behavior) and legality-checked in
`verif/tb/apu/tb_apu_cfg_throughput.sv` (**85/85 checks PASS**).

### 9.1 Measured `tb_g6lc_apu_rast` A/B Results (97 Cases, Bit-Exact) `[MEASURED RTL]`

| Configuration | Knobs (beyond `CB=8, SQ=2, IFMA=4, RF=1`) | Total Cycles | Delta vs Legacy | Delta vs Wave-3 | Checks |
|---|---|---:|---:|---:|---:|
| **Legacy default** | all `0` | **`3,131,832`** | `0.0%` | — | `70,816` PASS |
| **Wave-3 Fast-pipe** | `IP=0, VB=0, RWC=0` | `2,112,037` | `−32.6%` (`1.48×`) | `0.0%` | `70,816` PASS |
| **Wave-4 Optimal (`Perf`/`Ultra` rast pipe)** | **`IP=1, VB=1, RWC=0`** | **`2,009,851`** | **`−35.8%` (`1.56×`)** | **`−102,186` (`−4.8%`)** | **`70,816` PASS** |
| **Wave-4 Diagnostic w/ `RopWcEn=1`** | `IP=1, VB=1, RWC=1` | `2,176,194` | `−30.5%` | `+166,343` vs `RWC=0` | `70,816` PASS |

- **`InterpPipeEn=1` (CS-1a):** Fuses `S_F_V0` `ik_q==4` with `S_F_VW0`, overlaps `S_F_VW1` with next-varying `op0` pre-issue, pre-issues `op0` in `S_F_LSET`, and runs 3-lane `S_F_WB0` + `S_F_WB1/WB3` fusion — cutting **`interp` from `1,213,291 → 1,113,708` (`−99,583` cycles, `−8.2%`)** with zero extra FMA units and 100% IEEE-754 bit-exactness.
- **`VtxBurstEn=1` (CS-6):** Converts multi-beat windowed vertex attribute gather (`S_GA_RD`, 4 KiB clamped) into single NR1 read bursts — cutting **`gather` from `59,891 → 57,227` (`−2,664` cycles, `−4.4%`)** on the microbench (larger wins on vertex-heavy 3D meshes).
- **Measured Architectural Finding — `RopWcEn=1` Single-Port Read-Interleave Wall:**
  Wiring `g6lc_apu_rop_wc` onto `g6lc_apu_rast`’s single shared `mp_req_o` port is 100% bit-exact (`70,816` checks PASS) and Yosys-clean, **but adds `+166,343` cycles** (`merge +93,819`, `mpw +133,804`) because every `S_MPW` read (`S_ROP_RB`, `S_PR_VB`, `S_GA_RD`) forces `wc_flush_w` to drain the write combiner synchronously before the read can issue.
  - **Action taken:** `RopWcEn` remains a legal, verified opt-in knob (`default=0`) and is set to **`0` on `ApuVenusPerf` and `ApuVenusUltra`** (which enable `InterpPipeEn=1` and `VtxBurstEn=1`).
  - **Structural lesson for CS-2:** `g6lc_apu_rop_wc` only unlocks its `4–8×` write-coalescing win once ROP writes have a **dedicated write port** (decoupled from `S_ROP_RB`/`S_PR_VB` reads) or **batched FS-out reads** so reads stop flushing the combiner every pixel.

### 9.2 Synthesis & Regression Gate Summary `[MEASURED RTL]`
- **Yosys `read_slang` + `synth -noabc` + `check -assert` + `select -assert-none t:$dlatch`** (`g6lc_apu_rast_fixture`, all Wave-4 knobs enabled): **`RC=0`, `0` problems, `0` latches, `493,353` cells** (`+10,348` vs Wave-3).
- **Regressions:** `tb_apu_cfg_throughput` (`85` checks PASS), `run-apu-vgctl.sh` (`43` cases PASS), `run-apu-shcluster.sh` (`390` checks PASS), and `g6lc_apu_sys` (`ApuVenusPerf`) Verilator lint (`0` errors in modified files).

---

## 10. Wave-5 Cycle-Centric RTL Optimization (`1/wsum` Divider Skip & Overlap, `S_F_PXI+PY2` Fusion, `S_ROP_WR→S_MPW` Bypass)

Building directly on Wave-4's `InterpPipeEn` and `RopFastEn` knobs (**zero new `apu_cfg_t` fields, zero extra FMA/divider units, exact legacy `default=0`**):

- **5A (`need_rs_w` divider skip):** When `!((|fs_bary_mask) || (|(varm_q & ~fs_per_vtx_mask)))`, skips the unused 14-cycle `DIV(1.0, WSUM)` completely (`FragCoord.w` is already `wsum`).
- **5B (`rdiv_q` ↔ `S_F_V0` `op0..op2` overlap + `S_F_LSET` skip):** `S_F_W1` dispatches directly into `S_F_V0` (`op0` pre-issued) without waiting for `rdiv_q`, overlapping 3–5 cycles of divider latency behind `op0..op2` and only checking `!rdiv_q` at `op3` (`ik_q == 3 / 5`), plus direct `S_F_W1 → S_F_WB1` pre-issue for barycentric draws.
- **5C (`S_F_PXI + S_F_PY2` fusion):** Executes both `f_pxc(px_q)`/`f_pxc(py_q)` and depth-bounds/early-Z dispatch in 1 cycle (`−1 cy/fragment`).
- **5E (`S_ROP_WR → S_MPW` bypass + dual-helper skip):** Directly launches the next `S_ROP_RB` read from `S_ROP_WR` when the next cursor is live, skipping `S_ROP_R0`, and skips 2 consecutive helper fragments/cycle in `S_ROP_R0`.

### 10.1 Measured Wave-5 RTL & Calibrated FPS Summary `[MEASURED RTL]` / `[ANALYTICAL MODEL]`

| Mode | Total Cycles (`tb_g6lc_apu_rast`, 97 cases) | vs Legacy (`3,131,832`) | vs Wave-4 (`2,009,851`) | Checks |
|---|---:|---:|---:|---:|
| **Legacy default** | **`3,131,832`** | `0.0%` | — | `70,816` PASS |
| **Wave-5 Fast-pipe (`IP=1, VB=1, RWC=0`)** | **`1,869,920`** | **`−40.3%` (`1.67×`)** | **`−139,931` (`−7.0%`)** | **`70,816` PASS** |
| **Wave-5 Full-perf (`+ TB=1, VTX=32`)** | **`1,968,260`** | **`−37.2%` (`1.59×`)** | — | **`70,817` PASS** |

- **`interp`:** `1,767,215 (legacy) → 1,213,291 (W3) → 1,113,708 (W4) → 975,231 (W5)` (**`−44.8%` total, `−12.4%` in Wave-5 alone**).
- **`merge`:** `956,694 (legacy) → 582,303 (W3) → 580,637 (W5)` (**`−39.3%` total**).
- **Yosys `read_slang` + `synth -noabc` + `check -assert` + `select -assert-none t:$dlatch`** (`g6lc_apu_rast_fixture`, Wave-5 full-perf): **`RC=0`, `0` problems, `0` latches, `491,784` cells** (`−1,569` cells vs Wave-4); Verilator `--lint-only -Wall`: `0` diagnostics in `g6lc_apu_rast.sv`.
- **Calibrated `apu_fps_model.py` (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts):** `ApuVenusPerf` (1080p) **`2.53 FPS`** (`394.8 M` cy, **`3.89×`**); `ApuVenusUltra` (2560×1080) **`2.96 FPS`** (`337.4 M` cy, **`4.55×`**, `~6.1×`/px).

---

## 11. Wave-6 Separation of Concerns & Area-Proportional Multiplier Scaling (`g6lc_apu_rast_cluster`, `RastPipes ∈ {1, 2, 4}`)

To evaluate how far replication scales performance proportionally with cell area, we
implemented `corev_apu/apu/g6lc_apu_rast_cluster.sv` (drop-in cluster wrapper mirroring
`g6lc_apu_shcluster`) with screen-space 16-row tile-strip partitioning (`f_pipe_owns_y` on
`y[4]` / `y[5:4]`) inside `g6lc_apu_rast.sv`, plumbed `apu_cfg_t.RastPipes ∈ {0→1, 1, 2, 4}`
across the SoC (`tb_apu_cfg_throughput`: **`94/94` checks PASS**), and measured both
bit-exact cycles and Yosys cell area across `1`, `2`, and `4` pipes.

### 11.1 Measured `tb_g6lc_apu_rast` Scaling & Area Proportionality `[MEASURED RTL]`

| Mode | `RastPipes` | Total Cycles (97 cases) | vs 1-Pipe | vs Legacy (`3,131,832`) | Yosys Cells (`0` latches) | Area vs 1-Pipe | Checks (`QSTAT` exact) |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Legacy default** | 1 (knobs `0`) | **`3,131,832`** | — | `1.00×` | — | — | `70,816` PASS |
| **Wave-6 Fast** | `1` (`gen_single`) | `1,869,920` | `1.00×` | `1.67×` (`−40.3%`) | `493,243` (+0.3% wrap) | `1.00×` | `70,816` PASS |
| **Wave-6 Cluster** | **`2`** | **`1,571,874`** | **`1.19×`** | **`1.99×` (`−49.8%`)** | **`996,194`** | **`2.02×`** | **`70,816` PASS** |
| **Wave-6 Cluster** | `4` | `1,657,307` | `1.13×` | `1.89×` (`−47.1%`) | `~4.0×` | `~4.0×` | `70,816` PASS |

### 11.2 Separation-of-Concerns Diagnosis (Why `2×` Area Gave `1.19×` and `4×` Regressed)

`PERFR` stage counters across `1 → 2 → 4` pipes pinpoint the exact two remaining coupling walls:
- **Duplicated Geometry Front-End:** `gather` (`57k → 140k → 516k`) and `setup` (`73k → 152k → 340k`) run redundantly on every pipe instead of once per primitive.
- **Shared Single Memory Port (`mp_req_o[3]`):** `mpw` (`376k → 516k → 874k`) serializes all pipes' vertex gather, setup prefetch, FS-out reads, and ROP writes onto one arbitrated port.

**Preset Decision & Next Separation Seam:**
- Both **`ApuVenusPerf`** and **`ApuVenusUltra`** set **`RastPipes = 2`** (capturing the measured `1.99×` optimum without paying `4×` area for a regression; `RastPipes = 4` remains legal for huge-triangle fill-bound workloads). Calibrated `apu_fps_model.py` reaches **`2.89 FPS`** (`4.43×`) on `ApuVenusPerf` (1080p) and **`3.66 FPS`** (`5.62×` / `~7.5×`/px) on `ApuVenusUltra` (2560×1080).
- **To unlock true linear `K×` performance for `K×` multiplier area**, the next architectural split must decouple:
  1. **1 shared Geometry Front-End (`g6lc_apu_geom_fe`)** running `gather` + `VS` + `clip` + `setup` once per primitive and broadcasting compact post-setup triangle descriptors into per-pipe FIFOs, from
  2. **`K` lightweight Pixel Back-Ends (`g6lc_apu_pix_be[0..K-1]`)**, each owning a disjoint 16-row tile strip, its own `TileBuf` + quad-FMA + ROP, and its **own dedicated `g6lc_apu_apmem` port** (halving per-pipe cell area while eliminating `mpw` contention).

---

## 12. Wave-7 Front-End/Back-End Separation & Dedicated-Port Scaling (`7A`, `7B`, `7C`)

Implemented the next separation seam across `g6lc_apu_rast.sv` and `g6lc_apu_rast_cluster.sv`:
- **7A (Shared Geometry Front-End Broadcast):** Pipe 0 executes `gather` + `VS` + `VtxCache` + `TessGs` once per batch and broadcasts `{vso_base, brk, nv, fault, discard}` to Pipes `1..N-1` (which skip `S_GA_*`/`S_VS_*` via `S_FE_WAIT`, synchronize at `S_BATSYNC`, and elaborate with `VtxCacheEntries=0, TessGsEn=0`).
- **7B (Early Bbox-Strip Cull at `S_PR_BBX`):** `f_pipe_owns_bbox(blo_y, bhi_y)` culls non-intersecting triangles before `S_PR_RCI` (`1/area` DIV) and `S_PR_VF` varying prefetch.
- **7C (Dedicated Per-Pipe Memory Ports, `MpPorts`):** Parameterized `g6lc_apu_rast_cluster` (`MpPorts=1` default for `vgtop`, `MpPorts=RastPipes` for dedicated per-pipe ports).

### 12.1 Measured 6-Mode `tb_g6lc_apu_rast` & Yosys Verification `[MEASURED RTL]`

| Mode (`run-apu-rast.sh`, 97 cases) | `RastPipes / MpPorts` | Total Cycles | vs 1-Pipe | vs Legacy | `gather` | `mpw` | Yosys Cells (`0` latches) | Checks (`QSTAT` exact) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **Legacy default** | `1 / 1` (knobs `0`) | **`3,131,832`** | — | `1.00×` | `59,891` | `350,722` | — | `70,816` PASS |
| **W7 1-pipe fast** | `1 / 1` | `1,869,920` | `1.00×` | `1.68×` | `57,227` | `375,558` | `493,029` | `70,816` PASS |
| **W7 2p shared-mp** | `2 / 1` | **`1,554,637`** | **`1.20×`** | **`2.01×`** | **`57,227`** | `465,327` | **`989,571`** (`−6,623` vs W6) | `70,816` PASS |
| **W7 4p shared-mp** | `4 / 1` | `1,568,496` | `1.19×` | `2.00×` | **`57,227`** (`−89%` vs W6) | `545,766` | — | `70,816` PASS |
| **W7 2p dedicated-mp** | **`2 / 2`** | **`1,424,070`** | **`1.31×`** | **`2.20×` (`−54.5%`)** | **`57,227`** | **`386,907`** | — | `70,816` PASS |
| **W7 4p dedicated-mp** | `4 / 4` | `1,424,070` | `1.31×` | `2.20×` | **`57,227`** | `407,361` | — | `70,816` PASS |

- **Regressions:** `tb_apu_cfg_throughput` (`94` checks), `run-apu-vgctl.sh` (`43` cases), `run-apu-shcluster.sh` (`390` checks), and `g6lc_apu_sys` (`ApuVenusPerf`) Verilator lint all **PASS**.
- **Next architectural wall proved by `2pd == 4pd == 1,424,070`:** With `gather`/`VS` shared (`57,227` flat) and `mp` ports dedicated (`mpw` down `−78k..−138k`), the remaining serial ceiling is (1) SoC-side `vgtop` wiring `RastPipes` dedicated `apmem` ports (today `vgtop` uses `MpPorts=1`), and (2) the single `sh_work` dispatch port into `g6lc_apu_shcluster` (`work_ready_o = (inflight_q == 0)`), which accepts only one graphics wave batch at a time across all raster pipes. Allowing `g6lc_apu_shcluster` to accept concurrent graphics wave batches from multiple `RastPipes` onto idle `ShaderCores` is the next clean separation seam to unlock `4+` pipe scaling.

---

## 13. Wave-8 SoC Dedicated `apmem` Ports & Concurrent Multi-Inflight Graphics Waves (`8A`, `8B`)

Implemented both SoC-level separation seams (local/uncommitted on top of `9b1d60856`):
- **8A (Real SoC Dedicated Per-Pipe `apmem` Ports):** Widened `g6lc_apu_vgtop` (`VgtMpPorts = 6 + (RastPipes - 1)`) and `g6lc_apu_vgsys` (`g6lc_apu_apmem #(.N(APU_MP_N + RastPipes - 1))`) and wired `g6lc_apu_rast_cluster #(.MpPorts(RastPipes))` directly into `vgtop` — bringing the Wave-7C dedicated-port **`2.20×`** speedup into real Venus SoC silicon with zero extra ports/cells when `RastPipes == 1`.
- **8B (Concurrent Multi-Inflight Tagged Graphics Wave Dispatch):** Added `work_tag_i` / `done_tag_o`, idle-core round-robin (`gfx_gnt_w`), and per-core completion capture (`gfx_cpl_pend_q` / `gfx_cpl_pl_q`) in `g6lc_apu_shcluster.sv`; latched per-core descriptor & push-constant sidebands (`desc_q`, `pushn_q`, `pushd_q`) in `g6lc_apu_shcore.sv` so concurrent graphics waves never alias; and added `ShMultiInflight` tagged dispatch in `g6lc_apu_rast_cluster.sv` + `g6lc_apu_vgtop.sv` (`rast_sh_cnt_q`).

### 13.1 Measured Wave-8 Matrix & SoC Verification `[MEASURED RTL]`

| Mode (`tb_g6lc_apu_rast`, 97 cases) | `RastPipes` | `MpPorts` | `ShMultiInflight` | Total Cycles | vs 1-Pipe | vs Legacy | Checks (`QSTAT` exact) |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Legacy default** | `1` | `1` | — | **`3,131,832`** | — | `1.00×` | `70,816` PASS |
| **W8 1-pipe fast** | `1` | `1` | — | `1,869,920` | `1.00×` | `1.68×` | `70,816` PASS |
| **W8 2p (`8A`, `SMI=0`)** | `2` | `2` | `0` | **`1,424,070`** | **`1.313×`** | **`2.20×` (`−54.5%`)** | `70,816` PASS |
| **W8 2p (`8A+8B`, `SMI=1`)** | `2` | `2` | `1` | `1,424,898` | `1.313×` | `2.20×` | `70,816` PASS |
| **W8 4p (`8A`, `SMI=0`)** | `4` | `4` | `0` | `1,424,070` | `1.313×` | `2.20×` | `70,816` PASS |
| **W8 4p (`8A+8B`, `SMI=1`)** | `4` | `4` | `1` | `1,424,898` | `1.313×` | `2.20×` | `70,816` PASS |

- **Full-stack SoC elaboration & synthesis:**
  - `g6lc_apu_sys` (`ApuVenusPerf`: `RastPipes=2, MpPorts=2, ShaderCores=4, ShMultiInflight=1`) Verilator `--lint-only`: **`RC=0`, `0` errors, `0` warnings**.
  - Yosys `read_slang` + `synth -noabc` + `check -assert` + `select -assert-none t:$dlatch` on `g6lc_apu_rast_cluster` (`RastPipes=2, MpPorts=2, ShMultiInflight=1`): **`989,667` cells (`+96` cells / `+0.01%` vs Wave-7), `0` problems, `0` latches**.
- **Architectural interpretation & follow-up items:**
  - On the **1-cycle stub shader** in `tb_g6lc_apu_rast`, `ShMultiInflight=1` adds `+828` cycles (`+0.058%`, 1 cycle of tag-queue drain per FS batch) because a 1-cycle mock shader has no execution latency to overlap; on **real `g6lc_apu_shcluster` (`ShaderCores=4..8`)** running multi-hundred-cycle FS waves, `ShMultiInflight=1` overlaps `RastPipes` concurrent FS waves onto idle `ShaderCores` (avoiding idling `ShaderCores - 1` cores).
  - `4p == 2p` on `tb_g6lc_apu_rast` reflects both the small vertical target sizes in the 97-case unit suite (`32×32`/`64×64` = `≤ 2` active 16-row strips) and the shared Pipe-0 front-end + `S_BATSYNC` lockstep barrier.
  - **Latent pre-existing issue discovered:** `ApuVenusUltra` (`MaxWaves=64`) hits Verilator `%Error-BLKLOOPINIT` in unmodified `g6lc_apu_shwave.sv:5651` (`cfln_q[w][d]` reset loop); `ApuVenusPerf` (`MaxWaves=32`) is clean.
  - **Remote verification pending:** `tb_g6lc_apu_shcluster.sv` Case 6 (`do_gfx_concurrent`, already added) and `g6lc_apu_shcluster` Yosys synth exceeded local WSL RAM (~3–5 GB) and should be run on `ovh_calltorch` (`apu-repo-verilator`).

---

## 14. Wave-9 `ApuVenusUltra` `BLKLOOPINIT` Fix & 2D 16×16 Tile Partitioning (`9A`, `9B`)

Implemented both Wave-9 upgrades (local/uncommitted on top of `9b1d60856`):
- **9A (`g6lc_apu_shwave.sv` `MaxWaves=64` Reset Fix):** Replaced the 5 unpacked-array `for (int w = 0; w < MaxWaves; w++)` NBA reset loops with `'{default: '0}` / `'{default: '{default: '0}}`, unblocking Verilator elaboration of `ApuVenusUltra` (`ShaderCores=8, MaxWaves=64, RastPipes=2, MpPorts=2`: **`RC=0`, `0` errors, `0` warnings**).
- **9B (2D 16×16 Tile Partitioning `{y[4], x[4]} == PipeId[1:0]` for `RastPipes=4`):** Fixed the 1D 64-row-period bottleneck (`y[5:4]`) that idled Pipes 2–3 on `≤ 32`-row targets and small triangles. Added `f_pipe_owns_x` (folds to `1'b1` for `PipeCount ≤ 2`), 2D `f_pipe_owns_bbox(x0, x1, y0, y1)` culling at `S_PR_BBX`, X-tile jump & burst-boundary clamping in `S_CLR_X`, X-tile jump & dual-quad boundary guard (`sx_q[3:0] != 14`) in `S_SCAN`, and `f_pipe_owns_x` line/point filtering in `S_LN_PIX`. Preserves 100% `TileBufEn=1` per-tile coherence and full 8-beat `ClearBurstBeats` contiguity (`16` RGBA8 px = `64 B` = `8` beats).

### 14.1 Measured Wave-9 Scaling Matrix `[MEASURED RTL]`

| Mode (`tb_g6lc_apu_rast`, 97 cases) | `RastPipes / MpPorts` | `TileBuf / VtxCache` | Total Cycles | vs 2-Pipe | vs 1-Pipe | vs Legacy | Checks (`QSTAT` exact) |
|---|---|---|---:|---:|---:|---:|---:|
| **Legacy default** | `1 / 1` (knobs `0`) | `0 / 0` | **`3,131,832`** | — | — | `1.00×` | `70,816` PASS |
| **W9 1-pipe fast** | `1 / 1` | `0 / 0` | `1,869,920` | — | `1.00×` | `1.68×` | `70,816` PASS |
| **W9 2-pipe (`8A`)** | `2 / 2` | `0 / 0` | `1,424,070` | `1.00×` | `1.31×` | `2.20×` | `70,816` PASS |
| **W9 4-pipe 2D (`9B`)** | **`4 / 4`** | **`0 / 0`** | **`1,062,126`** | **`1.34×`** | **`1.76×`** | **`2.95×` (`−66.1%`)** | **`70,816` PASS** |
| **W9 4-pipe 2D (`9B+TB1`)** | **`4 / 4`** | **`1 / 32`** | **`1,160,463`** | — | — | **`2.70×`** | **`70,817` PASS** |

- **Yosys synthesis (`g6lc_apu_rast_fixture`, `PipeCount=4, PipeId=3`, full fast + `TileBufEn=1` + `VtxCache=32`):** **`495,047` cells (`+2,018` cells / `+0.4%` vs Wave-7 RP1), `0` problems, `0` latches** (`RC=0`). Also restored `fe_*` front-end broadcast ports on `g6lc_apu_rast_fixture`.
- **Scaling milestone:** `4`-pipe 2D tile partitioning now achieves **`2.95×` over legacy (`−25.4%` vs stuck Wave-8 `4p`)** with bit-exact `TileBufEn=1` coherence (`70,817` checks). Next separation seam to push `4p` closer to `3.5–4.0×` over `1p`: broadcast post-setup primitive descriptors from Pipe 0 (eliminating redundant per-pipe `S_PR_*` setup) and decouple `S_BATSYNC` via ping-pong `vso` buffers.

---

## 15. Wave-10 `ApuVenusUltra` 4-Pipe Promotion & Post-Setup Broadcast Experiment (`10A`, `10B`)

Implemented both Wave-10 items (local/uncommitted on top of `ef4f87d01` / `9b1d60856`):
- **10A (`ApuVenusUltra.RastPipes = 4` + Full-Stack `apmem N=11` Proof):**
  - Promoted `ApuVenusUltra.RastPipes` from `2 → 4` in `g6lc_apu_cfg_pkg.sv` (backed by Wave-9's measured `2.95×` 2D 4-pipe scaling); `tb_apu_cfg_throughput` passes **`94/94` checks**.
  - `g6lc_apu_sys` Verilator `--lint-only` at `ApuVenusUltra` (`RastPipes=4, MpPorts=4, ShaderCores=8, MaxWaves=64`, **`g6lc_apu_apmem #(.N(11))`**): **`RC=0`, `0` errors, `0` warnings**.
  - Calibrated `apu_fps_model.py --preset all` (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts):
    - `ApuVenus` (1080p): `0.65 FPS` (`1.00×`)
    - `ApuVenusPerf` (1080p, `RastPipes=2`): **`2.89 FPS`** (`4.43×`)
    - `ApuVenusUltra` (2560×1080, `RastPipes=4`): **`4.28 FPS`** (**`6.57×`** / `~8.8×` per pixel)
- **10B (Post-Setup Triangle Broadcast `PrimBcastEn` — Measured Negative Result, Gated `default=0`):**
  - Implemented `apu_fe_prim_t` post-`S_PR_RCD` descriptor broadcast from Pipe 0 into per-peer 2-deep FIFOs in `g6lc_apu_rast_cluster.sv` with `S_CLP_WAIT` clip-ring safety.
  - All 97 cases passed bit-exact (`70,816` / `70,817` checks, identical `QSTAT`, Yosys `0` latches), cutting `setup` by `−49%` (`268,611 → 137,390`) and `clip` by `−52%` (`27,780 → 13,272`).
  - **However, wall-clock regressed** across all multi-pipe modes (`2p`: `1,424,070 → 1,475,758` **`+3.6%`**; `4p TB0`: `1,062,126 → 1,143,948` **`+7.7%`**; `4p TB1`: `1,160,463 → 1,242,288` **`+7.0%`**) and added `+15k` cells/pipe (`510,310` vs `495,047`).
  - **Root cause proven via `PERFR` instrumentation:** `S_PR_PUSH` stalled only `215` cycles (FIFOs were almost never full), while peers spent **`2,108,620` cycles starved in `S_PR_WAIT`** because Pipe 0's monolithic FSM (`st_q`) cannot set up Triangle `k+1` while rasterizing its own pixels for Triangle `k`.
  - **Architectural decision:** Gated 10B behind opt-in `parameter bit PrimBcastEn = 1'b0` (restoring Wave-9's parallel setup `1,062,126` cy / `2.95×` as the default). True setup centralization requires a **standalone Geometry Front-End module (`g6lc_apu_geom_fe`)** with its own independent FSM, not time-multiplexing setup onto Pipe 0's pixel FSM.

---

## 16. Waves 11–14 Completion of `CS-7`, `CS-4`, `CS-5`, `CS-2b`, and `CS-6b` `[MEASURED RTL]`

All remaining `apu_cfg_t`-gated schemes in §7 were implemented, verified bit-exact, linted across full-stack `ApuVenusPerf`/`ApuVenusUltra`, and synthesized latch-free (`0` latches):

| Wave / Scheme | `apu_cfg_t` Knob (`Perf` / `Ultra`) | Primary RTL Module(s) | Measured RTL Result | Synthesis / Lint Gate |
|---|---|---|---|---|
| **Wave 11 (`CS-7`)** | `MemOutstPerPort` (`2` / `4`, `{0→1,1,2,4}`) | `g6lc_apu_apmem.sv`, `g6lc_apu_vgsys.sv` | `tb_g6lc_apu_apmem` T13: **`2.00×`** @ `=2` (`28` vs `56` cy), **`2.43×`** @ `=4` (`23` cy), `129/129` checks PASS | Yosys (`N=11`): `1,724,521` cells (`+2.18%`), `0` latches; `Perf`/`Ultra` sys lint `RC=0` |
| **Wave 12 (`CS-4`)** | `TexUnitEn` (`1` / `1`, default `0`) | `g6lc_apu_shwave.sv`, `g6lc_apu_tex_unit.sv` | `tb_g6lc_apu_shwave` (1,005 cases / `222,498` checks): **`−5,406` cy**, **76/76 texture cases faster** (`−4..−6%` on BC2/BC6H/BC7 & `texarr`), `0` ULP diffs | Yosys `tex_unit`: `Enable=0` → `0` cells, `Enable=1` → `131,946` cells, `0` latches; `run-apu-tex.sh` PASS (`69` checks) |
| **Wave 13 (`CS-5`)** | `WavePipeEn` (`1` / `1`, default `0`) | `g6lc_apu_shwave.sv` (`W_WB→W_F0` fusion + `la_fire` RAW forwarding) | `tb_g6lc_apu_shwave` (`222,498` checks): **`−144,170` cy (`−2.11%`)**, **`887/891` cases faster (`0` regressed)**, up to **`−10.62%`** (`intmix_opt`), **`la_blk_sov_q: 6,261 → 0` (`−100%`)**, `+11.9%` cutovers; combined Waves 12+13 = **`−149,576` cy** | `tb_apu_cfg_throughput` **`116/116` checks PASS**; `Perf`/`Ultra` sys lint `RC=0` |
| **Wave 14A (`CS-2b`)** | `RopWcEn` (`0` / `0`, opt-in `default=0`) | `g6lc_apu_rast.sv`, `g6lc_apu_rop_wc.sv` | Disjoint `fso_q` read bypass (`67%` of `S_MPW` reads skip flush) recovered `−135k` cy vs Wave-4 (`2,176k → 2,042k`), bit-exact `70,816` checks PASS; still `+9.2%` vs `RopWcEn=0` due to blend/depth flushes on shared port → **presets honestly kept `0`** | Yosys `rast_fixture` (`PipeCount=4`): `467,053` vs `461,475` cells (`+1.21%`), `0` latches; `run-apu-rop-wc.sh` PASS (`44` checks) |
| **Wave 14B (`CS-6b`)** | `VtxBurstEn` (`1` / `1`, default `0`) | `g6lc_apu_cmdexec.sv`, `g6lc_apu_vgtop.sv` | `run-apu-cmdexec.sh` (`53` cases / `274` checks): bit-exact PASS (`30,586 → 30,543` cy on sparse indirect draws; scales on indirect-heavy streams) | `Perf`/`Ultra` sys lint `RC=0` |

### 16.1 Final Calibrated `apu_fps_model.py` Progression (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts)

| Preset | Resolution | Active Effective Knobs | Total Cycles | Speedup vs Baseline | Theoretical FPS @ 1 GHz | Dominant Wall |
|---|---|---|---:|---:|---:|---|
| **`ApuVenus`** | 1920×1080 | Legacy defaults (`1c×8L, 32w, RP=1, MO=1`) | `1.53 G` | `1.00×` | `0.65 FPS` | `frag` (`56.8%`) |
| **`ApuVenusPerf`** | 1920×1080 | `4c×8L, 32w, RP=2, MO=2, TB=1, VTX=32, CB=8, SQ=2, IFMA=4, RF=1, IP=1, VB=1, TU=1, WP=1` | **`320.7 M`** | **`4.79×`** | **`3.12 FPS`** | `frag` (`47.0%`) |
| **`ApuVenusUltra`** | 2560×1080 | `8c×8L, 64w, RP=4, MO=4, TB=1, VTX=64, CB=8, SQ=2, IFMA=4, RF=1, IP=1, VB=1, TU=1, WP=1, TessGs=1` | **`219.7 M`** | **`6.99×`** *(~9.3×/px)* | **`4.55 FPS`** | `scan` (`47.3%`) |

### 16.2 Remaining Structural Frontier Toward 30–60 FPS
Every single-FSM optimization and `apu_cfg_t` throughput knob (`CS-1a`, `CS-2`, `CS-3`, `CS-4`, `CS-5`, `CS-6`, `CS-7` — 17 Venus knobs total, all `default=0` legacy-identical) is now implemented and verified. Reaching `15–60 FPS` next requires **full structural decomposition** of the two remaining monolithic FSMs:
1. Splitting `g6lc_apu_rast` into independent pipelined modules (`g6lc_apu_geom_fe` + streaming `g6lc_apu_interp_pipe` + dedicated write-only ROP port for `g6lc_apu_rop_wc`).
2. Multi-issue / banked-RF superscalar wave pipelines in `g6lc_apu_shwave` + `ShaderCores=16` (`128` lanes).

---

## 17. Waves 16–18 Underlying-Mechanism Upgrades (`CS-2c`, `CS-5b`, `CS-1b`) `[MEASURED RTL]`

| Wave / Scheme | Primary RTL | Measured RTL Result | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 16 (`CS-2c`: Dedicated Write-Only ROP Port)** | `g6lc_apu_rast.sv`, `g6lc_apu_rast_cluster.sv`, `g6lc_apu_vgtop.sv`, `g6lc_apu_vgsys.sv` | Separated `rop_mp_*` write port cleanly (`mpn: 376,505 → 120,788`, `−255,717` read-port txns; `70,816` checks bit-exact); proved `g6lc_apu_rop_wc`'s single-buffered `S_COLLECT`/`S_ISSUE` FSM (not port contention) causes the remaining `+9.1%` backpressure → presets stay `RopWcEn=0` (zero extra ports/cells) | `g6lc_apu_vgsys_fixture` (`RopWcEn=1, RastPipes=4, apmem N=15`): lint `RC=0`; Yosys `466,906` cells, `0` latches |
| **Wave 17 (`CS-5b`: `W_WB → W_PRE` Direct Cutover)** | `g6lc_apu_shwave.sv` (`WavePipeEn=1`) | `tb_g6lc_apu_shwave` (1,005 cases / `222,498` checks): **`−31,494` additional cy** (combined Waves 12+13+17: **`6,840,394 → 6,659,324`**, `−181,070` / `−2.65%`, `432` cases faster, `0` regressed, `0` ULP diffs), cutting cutover chains to `3 cy/inst` (`W_WB→W_PRE→W_EX`) | `Perf`/`Ultra` sys lint `RC=0`, `0` shwave warnings |
| **Wave 18 (`CS-1b`: Parallel 3-Edge `CVT` + `S_F_LE0` Collapse)** | `g6lc_apu_rast.sv` (`InterpPipeEn=1`, `i_cvt2`/`i_cvt3`) | `tb_g6lc_apu_rast` (97 cases, bit-exact): `interp` dropped **`975,231 → 926,031` (`−49,200`, `−5.05%`**, **`−47.6%` vs legacy**); `1p` `1,820,720`, `2p` `1,386,962`, **`4p TB0` `1,034,931` (`3.026×` / `−67.0%` vs legacy `3,131,832`!)**, `4p TB1` `1,133,268` (`70,817` checks PASS) | Yosys `rast_fixture` (`PipeCount=4`): `504,703` vs `495,643` cells (`+1.83%`), `0` latches; `Perf`/`Ultra` sys lint `RC=0` |

- **Updated `apu_fps_model.py` (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts):** `ApuVenusPerf` **`3.17 FPS` (`4.87×`, `315.1 M` cy)**; `ApuVenusUltra` **`4.64 FPS` (`7.11×` / `~9.5×` per pixel, `215.7 M` cy)**.

---

## 18. Waves 19–22 Separation-of-Concerns & Proportional Scaling Progress Notes `[MEASURED RTL]`

| Wave / Seam | Primary RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 19 (Seam 1 / `CS-2d`: Ping-Pong `g6lc_apu_rop_wc`)** | `g6lc_apu_rop_wc.sv`, `g6lc_apu_cfg_pkg.sv` (`RopWcEn=1` promoted on `Perf`/`Ultra`/`Max`) | Flipped `RopWcEn=1` from `+9.15%` regression to a net **WIN** on both `1p` (`1,820,720 → 1,800,608`, **`−20,112` / `−1.10%`**, `−240,330` vs W16) and `4p` (`1,034,931 → 1,026,292`, **`−8,639` / `−0.83%`**, **`3.051×` / `−67.2%` vs legacy `3,131,832`**), `mpn −68%`, `merge −52,354`, `70,816` checks bit-exact | Yosys `g6lc_apu_rop_wc`: `Enable=0` → `0` cells, `Enable=1` → **`6,936` cells, `0` latches**; `run-apu-rop-wc.sh` **7 cases / 60 checks PASS**; `Perf`/`Ultra` sys lint `RC=0` |
| **Wave 20 (Seam 3: `MemChannels ∈ {1,2}` Dual-Channel Crossbar)** | `g6lc_apu_apmem_cluster.sv` (new), `g6lc_apu_apmem.sv` (`SramEn`), `g6lc_apu_vgsys.sv`, `g6lc_apu_sys.sv`, `g6lc_apu_cfg_pkg.sv` (`Perf=1, Ultra/Max=2`) | `tb_g6lc_apu_apmem_cluster` (T1–T8, **`1,672` checks PASS**): **`1.52×` dual-channel throughput** (`MC1=751` vs `MC2=493` cy), simultaneous AR on both channels, sticky per-port ordering across channel switches, 8-beat NR1 read/write bursts bit-exact; `tb_g6lc_apu_apmem` regression PASS (`127` checks) | Yosys `apmem_cluster` (`N=4, MC=2`): `0` problems, **`0` latches**; `Perf`/`Ultra`/`vgsys` MC=2 sys lint `RC=0` |
| **Wave 21 (Seam 2: 4-Tap Quad-Batch `g6lc_apu_tex_unit` Feed)** | `g6lc_apu_shwave.sv` (`TexUnitEn=1`, `lane_mask_i` up to `4'b1111`) | `tb_g6lc_apu_shwave` (1,005 cases / **`222,498` checks bit-exact, `0` ULP diffs**): **`6,659,324 → 6,652,949` (`−6,375` cy; `−187,445` cy / `−2.74%` combined Waves 12+13+17+21)**, **40/40 texture cases faster** (`+432` `fs_tex_proj`, `+321` `tex_bc267`, `+144` trilinear `texlod_mip` = exact `2×` bilinear `+72`), `0` regressions | `Perf`/`Ultra` sys lint `RC=0`, `0` shwave/tex_unit warnings |
| **Wave 22 (`ApuVenusMax` Preset & Calibration)** | `g6lc_apu_cfg_pkg.sv` (`ApuVenusMax`: `16c×8L = 128` lanes, `RP=4, MC=2, MO=4`, all opts), `tb_apu_cfg_throughput.sv`, `apu_fps_model.py` | `tb_apu_cfg_throughput`: **`134/134` checks PASS**; calibrated `apu_fps_model.py` (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts): **`ApuVenusPerf` `3.26 FPS` (`5.01×`)**, **`ApuVenusUltra` `4.81 FPS` (`7.38×`)**, **`ApuVenusMax` `6.40 FPS` (`9.83×` / `~13.1×` per pixel)** | Legacy `default=0` paths remain 100% cycle- and bit-identical (`rast` `3,131,832` cy, `shwave` `6,840,394` cy) |

### 18.1 Proportional-Scaling Frontier Notes (Next Structural Split)
On `ApuVenusMax` (`16` shader cores = `128` SIMT lanes), `frag` drops to `24.6%` (`38.4 M` cy) and **`scan` becomes `61.6%` (`96.2 M` cy)**. Unlocking `15–60 FPS` from here maps directly to **Seam 1's physical module split**:
- Extract standalone `g6lc_apu_geom_fe` (independent FSM) + lightweight `g6lc_apu_pix_be` (decoupled streaming `1–2 cy/pix` interpolator + ping-pong `g6lc_apu_rop_wc` + `TileBuf`), scaling `PixPipes ∈ {4, 8}` proportionally at `~0.55×` old rast area per pipe.

---

## 19. Waves 23–26 Proportional-Scaling Expansion (`MemChannels=4`, `RastPipes=8`, `TexUnits` Decoupling) `[MEASURED RTL]`

| Wave / Seam | RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 23 (Seam 3b: `MemChannels ∈ {1,2,4}` `32 B/clk`)** | `g6lc_apu_apmem_cluster.sv` (`addr[7:6]` 64B interleave, `SramEn=0` on ch1..3), `g6lc_apu_vgsys.sv`, `g6lc_apu_sys.sv` (2-level `tdma` tree), `ApuVenusMax.MemChannels=4` | `run-apu-apmem-cluster.sh` (T1–T13, **`2,606` checks PASS**): `MC1=751` → `MC2=493 (1.52×)` → **`MC4=448 (1.68×)`** on `N=4` requesters (T9 proves 4-way simultaneous AR on same cycle; T10–T13 sticky ordering, 8-beat NR1 bursts, carve→ch0, flush all PASS) | Yosys `apmem_cluster` (`N=4, MC=4`): **`1,715,475` cells, `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 24 (Seam 1b: `RastPipes ∈ {1,2,4,8}` 2D `{y[4],x[5],x[4]}`)** | `g6lc_apu_rast.sv` (fixed `sx_own8_w` mod-4 forward tile distance), `g6lc_apu_rast_cluster.sv` (`g_mp_grp` 2:1 grouped port arbiters), `g6lc_apu_vgtop.sv`/`vgsys.sv` (`RastMpPorts=min(RastPipes,4)` → `TotalMpPorts=15 ≤ 15`), `ApuVenusMax.RastPipes=8` | `run-apu-rast.sh` (97 cases / **`70,816` checks bit-exact**, identical `QSTAT`): `1p` `3,131,832` (exact), `4p` `1,026,292` (exact), **`8p8` `1,026,296`**, **`8p4` (SoC-matched) `1,048,006`** (all 8 pipes engage on large 1080p/UW frames) | Yosys `rast_fixture` (`PipeCount=8, PipeId=7, RopWcEn=1`): **`504,535` cells, `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 25 (Seam 2b: `TexUnits` Area Decoupling)** | `g6lc_apu_cfg_pkg.sv` (`TexUnits ∈ {0,1,2,4,8,16} ≤ ShaderCores`), `g6lc_apu_shcluster.sv` (per-core stride `TexStride = ShaderCores/EffTexUnits`), `g6lc_apu_vgtop.sv` (`Perf=2, Ultra=4, Max=8`) | `tb_apu_cfg_throughput`: **`152/152` checks PASS**; area saved: **`~264k` cells** (`Perf`), **`~528k` cells** (`Ultra`), **`~1.05M` cells** (`Max`) with bit-exact `W_TXP`/`W_TXD` fallback | `Perf`/`Ultra`/`Max` (`16c/8tu, 8p, 4ch`) sys lint **`RC=0`, `0` errors** |
| **Wave 26 (Final Calibration)** | `apu_fps_model.py` (`max`: `16c/8tu, 8p, 4ch, 4mo`) | Calibrated 1 GHz, 500k tris, 2.5× overdraw, 64 FS insts: `ApuVenus` `0.65 FPS`, `ApuVenusPerf` **`3.26 FPS` (`5.01×`)**, `ApuVenusUltra` **`4.81 FPS` (`7.38×`)**, **`ApuVenusMax` `7.57 FPS` (`11.61×` / `~15.5×` per pixel)** | All legacy `default=0` paths remain 100% cycle- and bit-identical |

---

## 20. Waves 27–30 Priority-Order Proportional-Scaling Cuts (`Cut 3`, `Cut 2`, `Cut 1`) `[MEASURED RTL]`

| Wave / Priority Cut | RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 27 (Priority 1a / Cut 3: Full-Rate 2-Deep Elastic Skid)** | `g6lc_apu_apmem_cluster.sv` (upgraded 1-deep half-rate `occ_q` skid to 2-deep ping-pong / pop-and-push skid with unrolled constant-index `p_cacc`), `tb_g6lc_apu_apmem_cluster.sv` | `run-apu-apmem-cluster.sh` (T1–T13, **`2,614/2,614` checks PASS**): `MC1=751`, `MC2=489`, **`MC4=420` (`−28` cy / `−6.25%` vs W23 `448`, `1.79×` vs MC1)**; consecutive accepts doubled `1 → 2` (full-rate streaming now bounded only by `g6lc_apu_apmem`'s 1-deep `bw_v_q` write skid) | Yosys `apmem_cluster` (`N=4, MC=4`): **`1,715,579` cells (`+104` cells / `+0.006%`), `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 28 (Priority 1b / Cut 2: Cluster-Shared `g6lc_apu_tex_unit`)** | `g6lc_apu_tex_shared.sv` (new transaction-locked RR arbiter + owner-routed fill + OR-ed `inval`), `g6lc_apu_shwave.sv` & `g6lc_apu_shcore.sv` (`ExtTexUnit` port seam), `g6lc_apu_shcluster.sv` (`SharedTex = TexUnitEn && (EffTexUnits < ShaderCores)`), `Flist.apu_shwave`, `Flist.apu_venus` | `tb_g6lc_apu_shwave` `ExtTexUnit=0` vs `1` A/B (64 texture cases / `5,504` checks): **BYTE-IDENTICAL** (`188,873` cy, `0` ULP diffs); `tb_g6lc_apu_tex_shared`: **`PASS cases=6 checks=72`** (concurrent c0+c1 serialization, BC1–BC7 + RGBA8 bit-exact, quad 4-lane, sibling `inval` coherence); **ALL cores (`4/4` Perf, `8/8` Ultra, `16/16` Max) now run hardware 4-tap BC1–BC7** | Yosys `g6lc_apu_tex_shared` (`Clients=2`): **`133,078` cells vs `131,946` baseline (`+1,132` arbiter cells!), `0` problems, `0` latches** — retaining **`~262k` (`Perf`) / `~523k` (`Ultra`) / `~1.047M` (`Max`)** cell savings; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 29 (Priority 2 / Cut 1: Fragment-Pipeline Bubble Elimination)** | `g6lc_apu_rast.sv` (`pipe4_w`: 29A `t_pxi_fold` folds `S_F_PXI` into `S_F_LE0` exits; 29B folds `S_F_W0` into `t_pxi_fold` when `wq_ok`; 29C `t_frag_done` folds `S_F_LSET@8` into `S_F_VW1`/`S_F_W1` with exact `q_fs_q`/`q_occ_q` stat alignment) | `run-apu-rast.sh` (97 cases / **`70,816`–`70,817` checks bit-exact**, identical `QSTAT`): `1p` legacy **`3,131,832` (EXACT)**; `1p` fast `1,800,608 →` **`1,705,101` (`−95,507` / `−5.31%`)**; **`4p TB0` `1,026,292 → 972,931` (`−53,361` / `−5.20%` — breaks `< 1M` cycles, `3.219×` / `−68.9%` vs legacy!)**; `4p TB1` `1,102,115` (`70,817` checks); **`8p8` `1,026,296 → 972,935` (`−53,361` / `−5.20%`)**; `interp` `867,986 → 818,404` | Yosys `rast_fixture` (`PipeCount=8, PipeId=7, RopWcEn=1`): **`507,324` cells (`+2,789` / `+0.55%`), `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0`, `0` rast warnings |
| **Wave 30 (Final Calibration)** | `apu_fps_model.py` (`INTERP_PIPE_SC=0.68`, `memch=4 → 0.48`) | Calibrated 1 GHz, 500k tris, 2.5× overdraw, 64 FS insts: `ApuVenus` `0.65 FPS` (`1.00×`), **`ApuVenusPerf` `3.31 FPS` (`5.09×`)**, **`ApuVenusUltra` `4.91 FPS` (`7.54×` / `~10.1×` per pixel)**, **`ApuVenusMax` `7.77 FPS` (`11.92×` / `~15.9×` per pixel)** | Legacy `default=0` paths remain 100% cycle- and bit-identical (`rast` `3,131,832` cy, `shwave` `6,840,394` cy) |

---

## 21. Waves 31–34 Seam B Memory Unblocking & ROP Merge-Path Fusion (`Seam B1`, `Seam B2`, `RopFastEn` R2/R0 Fusion) `[MEASURED RTL]`

| Wave / Priority Cut | RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 31 (Priority 1a / Seam B1: 2-Deep Full-Rate Write-Burst Skid)** | `g6lc_apu_apmem.sv` (`bw2_*_q[N]` tail skid + explicit 4-way `{pop,push}` in `S_BW_W`, zero `w_ready→req_ready` comb path), `tb_g6lc_apu_apmem.sv`, `tb_g6lc_apu_apmem_cluster.sv` | `run-apu-apmem.sh` (`MO=1/2/4`): **`127` / `129` / `129` checks PASS**; `run-apu-apmem-cluster.sh` (T1–T13): **`2,614/2,614` checks PASS**, consecutive write-beat accepts jumped **`2 → 5` (`2.5×`)**, T11 `932 → 904` (`−28`), T4 `466 → 452` (`−14`), T7 `236 → 229` (`−7`) | Yosys `apmem_cluster` (`N=4, MC=4, MO=2`): **`1,723,335` cells (`+7,756` / `+0.45%` vs W27), `0` problems, `0` latches** (`MO=4`: `1,740,230` cells); `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 32 (Priority 1b / Seam B2: 4-Bit AXI-ID Pool for `N > 15` + Uncontended `RastPipes=8` Ports)** | `g6lc_apu_apmem.sv` (`PW=$clog2(N+1)` + parameter-gated 16-entry rd/wr AXI-ID pool when `N > 15`, zero overhead for `N ≤ 15`), `g6lc_apu_vgsys.sv` & `g6lc_apu_vgtop.sv` (`RastMpPorts = RastPipes`, lifting `TotalMpPorts = 23` on `ApuVenusMax`), `tb_g6lc_apu_apmem.sv` (T14 `N=23` pool stress) | `run-apu-apmem.sh` (`N=8, MO=1/2/4`): **`127`/`129`/`129` PASS (bit-identical `!UseIdPool`)**; directed **`N=23, MO=4` T14a/b/c pool stress**: **`279/279` PASS** (23 concurrent reads/writes over 16 AXI IDs + pool-full backpressure + ID reuse + MO=4 same-ID ordering on port 22); `run-apu-apmem-cluster.sh` **`2,614/2,614` PASS**; `rast_cluster` automatically switches from 2:1 `g_mp_grp` to 1:1 dedicated ports for all 8 raster + 8 ROP ports | Yosys `g6lc_apu_apmem` (`N=23, MO=4, SramEn=0`): **`163,494` cells, `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` (`TotalMpPorts=23, RastMpPorts=8, MC=4`) sys lint **`RC=0`, `0` errors** |
| **Wave 33 (Priority 2: `S_ROP_R2 → S_ROP_WR` Direct Write-Out & `S_ROP_R0` Helper-Skip Prefetch Fusion)** | `g6lc_apu_rast.sv` (`RopFastEn=1`: 33A `rop_src_w` 128b 2:1 mux feeds existing packer to run `t_wq` + next `S_ROP_RB` launch inside `S_ROP_R2` with exact `n_pix_q`; 33B `hp1_can_rb_w` launches `S_ROP_RB` directly from `S_ROP_R0` helper-skip) | `run-apu-rast.sh` (97 cases / **`70,816`–`70,817` checks bit-exact**, identical `QSTAT`): `1p` legacy **`3,131,832` (EXACT)**; `1p` fast `1,705,101 →` **`1,667,218` (`−37,883` / `−2.22%`)**; **`4p TB0` `972,931 → 951,110` (`−21,821` / `−2.24%` — `3.293×` / `−69.6%` vs legacy!)**; `4p TB1` `1,080,294` (`70,817` checks); **`8p8` `972,935 → 951,114` (`−21,821`)**; `merge` **`528,545 → 490,481` (`−38,064` / `−7.20%`)** | Yosys `rast_fixture` (`PipeCount=8, PipeId=7, RopWcEn=1`): **`510,145` cells (`+2,821` / `+0.56%`), `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0`, `0` rast warnings |
| **Wave 34 (Final Calibration)** | `apu_fps_model.py` (`ROP_FAST_MERGE_SC=0.56`) | Calibrated 1 GHz, 500k tris, 2.5× overdraw, 64 FS insts: `ApuVenus` `0.65 FPS` (`1.00×`), **`ApuVenusPerf` `3.42 FPS` (`5.25×`)**, **`ApuVenusUltra` `5.14 FPS` (`7.89×` / `~10.5×` per pixel)**, **`ApuVenusMax` `8.20 FPS` (`12.58×` / `~16.8×` per pixel)** | Legacy `default=0` paths remain 100% cycle- and bit-identical |

---

## 22. Waves 35–37 Cut A1: Standalone `GeomFeOnly` Producer + 4-Deep Per-Pipe `apu_fe_prim_t` FIFOs & `GeomFeEn` Promotion `[MEASURED RTL]`

| Wave / Priority Cut | RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 35 (Cut A1: Standalone `GeomFeOnly` Producer + 4-Deep Per-Pipe FIFOs)** | `g6lc_apu_rast.sv` (`GeomFeOnly`/`PixBeMode` roles, `[7:0]` peer mask, 8-pipe `f_peer_owns_bbox`), `g6lc_apu_rast_cluster.sv` (`GeomFeEn` standalone producer + `NE=PW+1` + 4-deep per-pipe `apu_fe_prim_t` FIFOs), `g6lc_apu_shcluster.sv` & `g6lc_apu_vgtop.sv` (`[3:0]` 4-bit shader tags for `NE=9`), `tb_g6lc_apu_rast.sv`, `tb_g6lc_apu_shcluster.sv` | `run-apu-rast.sh` (97 cases / **`70,816`–`70,817` bit-exact checks**, identical `QSTAT`): `1p` legacy **`3,131,832` (EXACT)**; `4p TB0` `951,110 →` **`925,104` (`−26,006` / `−2.73%`, `3.385×` / `−70.5%` vs legacy!)**; **`4p TB1` (`+TileBufEn+VtxCache32`) `1,080,294 → 1,023,359` (`−56,935` / `−5.27%`!, `70,817` checks)**; `8p8` `951,114 →` **`925,108` (`−26,006` / `−2.73%`)**; **`setup` `−47.5%` (`4p`) / `−57.6%` (`8p8`)**; **`clip` `−52.2%` (`4p`) / `−61.0%` (`8p8`)**; `tb_g6lc_apu_shcluster` **7 cases / 405 checks PASS** | Yosys `rast_fixture` (`mono`, `GeomFeOnly=1`, `PixBeMode=1`, `PipeCount=8`): **`0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 36 (Cut A1b: `GeomFeEn` Config Promotion)** | `g6lc_apu_cfg_pkg.sv` (`GeomFeEn: default=0`, promoted `1'b1` on `ApuVenusPerf`, `ApuVenusUltra`, `ApuVenusMax`), `g6lc_apu_vgsys.sv`, `g6lc_apu_vgtop.sv`, `tb_apu_cfg_throughput.sv` | `tb_apu_cfg_throughput`: **`162/162` checks PASS** | Yosys `g6lc_apu_rast_cluster` (`RastPipes=2, MpPorts=2, GeomFeEn=1, RopWcEn=1`): **`1,511,460` cells, `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` (`GeomFeEn=1`, `Max` at `8p, TotalMpPorts=23, MC=4, 16c/8tu`) sys lint **`RC=0`, `0` errors** |
| **Wave 37 (Final Calibration)** | `apu_fps_model.py` (`geomfe=1` on `perf`/`ultra`/`max`, `setup_sc=0.50`) | Calibrated 1 GHz, 500k tris, 2.5× overdraw, 64 FS insts: `ApuVenus` `0.65 FPS` (`1.00×`), **`ApuVenusPerf` `3.74 FPS` (`5.74×`)**, **`ApuVenusUltra` `5.54 FPS` (`8.50×` / `~11.3×` per pixel)**, **`ApuVenusMax` `8.72 FPS` (`13.39×` / `~17.9×` per pixel)** | Legacy `default=0` paths remain 100% cycle- and bit-identical |

---

## 23. Waves 38–41: Physical `GeomFeOnly` Pixel Dead-Strip, `DrawQueueEn` Elastic Draw Buffer, & `W_PRE→W_EX` Zero-Bubble Shader ALU Bypass `[MEASURED RTL]`

| Wave / Priority Cut | RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 38 (Cut 1A: Physical Dead-Strip of Pixel Datapath from `GeomFeOnly=1`)** | `g6lc_apu_rast.sv` (`HasPixBe = !GeomFeOnly`, compile-time `st_eff` pixel-state remap across 121 pixel states, generate-gated `i_fma2/3/4`, `i_cvt2/3`, `u_tile_buf`, `u_rop_wc`; `S_CLR_*` preserved and verified via `RAST_TRC` reachable-state trace) | `run-apu-rast.sh` (all 6 configs, 97 cases / **`70,816`–`70,817` bit-exact checks**, identical `QSTAT`): `1p` legacy **`3,131,832` (EXACT)**, `4p TB0` **`925,104` (EXACT)**, `4p TB1` **`1,023,359` (EXACT, `ia_vtx=779`)**, `8p8` **`925,108` (EXACT)** | Yosys `GeomFeOnly=1` fixture: **`509,910 → 406,518` cells (`−103,392` / `−20.28%`), `0` problems, `0` latches**; `2p` `GeomFeEn=1` cluster: **`1,511,460 → 1,492,421` (`−19,039` / `−1.26%`), `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 39 (Cut 3: `DrawQueueEn` Elastic Draw-Descriptor Buffer)** | `g6lc_apu_drawq.sv` (new 1-deep pass-through elastic buffer on `cmdexec→rast` seam), `g6lc_apu_vgtop.sv` (`rs_busy_eff`, non-draw ordering gate), `g6lc_apu_vgsys.sv`, `g6lc_apu_cfg_pkg.sv`, `Flist.apu_vgtop`, `tb_g6lc_apu_vgsys.sv` (also repaired stale probe & build script) | `tb_g6lc_apu_vgsys` A/B (24 sessions, `28,837,652` cy): **100% bit-exact PASS**, engagement probe confirms `dq_occ` active (`mrt4_1 = 49,167` cy), **cycle delta = `0`** on pixel/mem-bounded suite → kept cleanly implemented and **opt-in (`DrawQueueEn=0`)** on `Perf`/`Ultra`/`Max` (saving `42,153` cells/SoC) | Yosys `g6lc_apu_drawq`: **`42,153` cells, `0` problems, `0` latches**; `tb_apu_cfg_throughput`: **`172/172` PASS**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 40 (Cut 2A: `W_PRE→W_EX` Zero-Bubble ALU Bypass `3 → 2 cy/inst` + `W_WB2→W_F0` Fold)** | `g6lc_apu_shwave.sv` (`f_pre_bypass(opc)` bypassing pure no-op `W_PRE` `default:` arm straight to `W_EX` across all 5 `W_PRE` entry sites under `WavePipeEn=1` + `W_WB2→W_F0` retire fold) | `tb_g6lc_apu_shwave` (1,005 cases / **`222,498` bit-exact checks, `0` ULP2 diffs**): `WavePipeEn=0` **`6,840,394` (EXACT legacy)**; **`WavePipeEn=1` `6,650,917 → 6,507,521` (`−143,396` / `−2.16%` vs W17; `−332,873` / `−4.87%` vs legacy!)** | `Perf`/`Ultra`/`Max` sys lint **`RC=0`, `0` errors, `0` latch warnings**; Yosys `proc`/`PROC_DLATCH` clean (`0` latches) |
| **Wave 41 (Final Calibration)** | `apu_fps_model.py` (`WavePipeEn` scalar `0.89 → 0.87`) | Calibrated 1 GHz, 500k tris, 2.5× overdraw, 64 FS insts: `ApuVenus` `0.65 FPS` (`1.00×`), **`ApuVenusPerf` `3.78 FPS` (`5.81×`)**, **`ApuVenusUltra` `5.59 FPS` (`8.58×` / `~11.4×` per pixel)**, **`ApuVenusMax` `8.79 FPS` (`13.49×` / `~18.0×` per pixel)** | Legacy `default=0` paths remain 100% cycle- and bit-identical |

---

## 24. Waves 42–45: Non-Defer Residual-NR `1/wsum`, `S_F_LE0` `ik0` Pre-Launch Fusion, & `PixBeMode` Front-End Dead-Strip `[MEASURED RTL]`

| Wave / Priority Cut | RTL & Config | Measured RTL Verification | Synthesis / Lint Gate |
|---|---|---|---|
| **Wave 42 (Cut 1.2A: Non-Defer Residual-NR `1/wsum`)** | `g6lc_apu_rast.sv` (`f_rcp_lut`/`f_rcp_seed`/`f_rcp_fast_ok` + `nr_defer_w` gating so defer-eligible fragments keep overlapped `rdiv_q` DIV while hard-stalling non-defer fragments use 3-step residual NR `y + y*(1 - x*y)`) | `run-apu-rast.sh` (97 cases / **`70,816`–`70,817` bit-exact checks**, identical `QSTAT`): `1p` legacy **`3,131,832` (EXACT)**; `1p` fast `1,667,218 → 1,665,697` (`−1,521`); `4p TB0` `925,104 → 924,158` (`−946`); `4p TB1` `1,023,359 → 1,022,413` (`−946`); `8p8` `925,108 → 924,162` (`−946`); proves `i_dsq` is already mostly hidden by `rdiv_q` | Yosys `rast_fixture`: `510,161 → 512,300` cells (`+2,139` / `+0.42%`), **`0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 43 (Cut 1.2B: `S_F_LE0` `ik0` Pre-Launch Fusion)** | `g6lc_apu_rast.sv` (`S_SCAN` & `S_F_LNEXT`: under `pipe4_w && !fp_iss_q`, pre-issue `CVT(e0)` on entry edge and start `S_F_LE0` directly at `ik_q == 1`, zero FP rounding change) | `run-apu-rast.sh` (97 cases / **`70,816`–`70,817` bit-exact checks**, identical `QSTAT`): `1p` legacy **`3,131,832` (EXACT)**; **`1p` fast `1,665,697 → 1,616,497` (`−49,200` / `−2.95%`!)**; **`4p TB0` `924,158 → 896,976` (`−27,182` / `−2.94%`, breaks `< 900K` cycles, `3.492×` / `−71.4%` vs legacy!)**; **`4p TB1` `1,022,413 → 995,231` (`−27,182` / `−2.66%`, breaks `< 1M` cycles!)**; `8p8` `924,162 →` **`896,980`**; **`interp` `816,883 → 767,683` (`−49,200` / `−6.02%`)** | Yosys `rast_fixture`: `512,300 → 512,874` cells (**`+574` / `+0.11%`**), **`0` problems, `0` latches**; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 44 (Cut 1.1b: `PixBeMode` Front-End Dead-Strip)** | `g6lc_apu_rast.sv` (`pb_fe_st_w` 27 unreachable `S_GA_*`/`S_VS_*`/`S_VT_*`/`S_TESS_*`/`S_GS_*` states remapped in `st_eff` under `PixBeMode && fe_peer_w`) | All 5 `run-apu-rast.sh` configs **100% cycle- and bit-exact** vs Wave 43 (`3,131,832` / `1,616,497` / `896,976` / `995,231` / `896,980`), identical `QSTAT` | Yosys `PixBeMode=1` fixture: `513,302 → 513,146` (`−156` cells/pipe, **`0` latches**), proving `VtxCache=0`/`TessGsEn=0` already stripped the heavy front-end logic and remaining gather/VS cone is shared with pixel infrastructure; `Perf`/`Ultra`/`Max` sys lint `RC=0` |
| **Wave 45 (Final Calibration)** | `apu_fps_model.py` (`INTERP_PIPE_SC 0.68 → 0.64`) | Calibrated 1 GHz, 500k tris, 2.5× overdraw, 64 FS insts: `ApuVenus` `0.65 FPS` (`1.00×`), **`ApuVenusPerf` `3.82 FPS` (`5.86×`)**, **`ApuVenusUltra` `5.66 FPS` (`8.68×` / `~11.6×` per pixel)**, **`ApuVenusMax` `8.92 FPS` (`13.69×` / `~18.3×` per pixel)** | Legacy `default=0` paths remain 100% cycle- and bit-identical |

## 25. Post-Wave 45: ownership and measurement corrections

The earlier 8.92 FPS Max estimate is historical, not an RTL observation.
The old denominator scaled fixed-function setup with shader count and
halved it again for aggregate work saved by a shared producer. Neither
establishes an initiation interval. The new model separates setup from VS,
uses `--setup-ii` (default 250 cycles/triangle from the legacy state-list
estimate, **not** a measured II), and reports a serial sum and an idealized
setup/pixel overlap sensitivity. At 500k triangles, 2560x1080, 1 GHz, Max:
125M assumed setup cycles, 60.9M scan/interpolation/merge and 37.6M shader;
4.35 FPS serial vs 7.62 FPS with ideal setup/pixel overlap. This is a model
change, not a hardware regression. Measure setup intervals on consecutive
primitive accepts before identifying a new bottleneck.

Use `--preset all --res 2560x1080` for a like-for-like comparison. Override
`--empty-quads` and `--raster-speedup` with workload observations; the
historical multipliers are not evidence of proportionality. Channel factors
only approximate fetch scheduling, not aggregate external DMA bandwidth.
The system still joins channels to one DMA interface.

The shader execution path now emits cutovers to one shadow-window owner.
A cutover invalidates both the returning word and the delayed fetch enable;
a return to the retiring wave uses its advanced PC. Review restart fanout
and the predicted-PC mux in timing analysis. No new clock, reset domain,
software feature, ISA or device-tree interface was introduced.

The primitive FIFO can now admit ready owners before the final target has
space. This does not remove the batch barrier or allow the producer to pass
a blocked primitive. In particular, do not treat the existing pair of FSI
banks as two independent FSO banks: the single `fso_q` allocation must be
protected until ordered drain completes. An independent ROP consumer needs
output lifetime tracking and memory arbitration before the next dispatch.

### Spatial diagnostic: eight pixel engines, eight apertures

`GeomFeEn=1`, `PrimEarlyEn=1`, `PrimFifoDepth=2`, `ShMultiInflight=0`,
`VtxBurstEn=1`, `ClearBurstBeats=8`, `ScanQuadsPerClk=2`,
`InterpFmaLanes=4`, `InterpPipeEn=1`, `RopFastEn=1`, `RopWcEn=1`.

| Target | Active owners | Clear cycles | Draw cycles | Draw pixels/cycle |
|---|---:|---:|---:|---:|
| 32x32 | 4 | 209 | 6,004 | 0.171 |
| 64x32 | 8 | 245 | 6,272 | 0.327 |
| 128x32 | 8 | 469 | 11,693 | 0.350 |

The first two draws use 3,776 interpolation and 1,536 merge cycles per
active owner. Width 32 only exercises owners 0, 1, 4 and 5. Doubling width
activates the other four, yielding 1.91x useful pixel throughput on the
same hardware. This is **not** a matched-resolution four-vs-eight result.
None of these draws blocked on primitive credits. The same binary passed
97 corpus cases / 70,816 checks in 883,313 cycles, with QSTAT
1350/576/41627/49582. Compared with Wave 44, aggregate clear work fell
from 141,869 to 95,304 cycles. The combined wall delta also includes FIFO
changes; do not attribute it to early delivery or to the clear fix alone.

### Shader ownership diagnostic

The four-wave reduced Yosys `WavePipeEn=1` fixture passed `check -assert`
after process conversion, optimization and memory collection (zero problems).
The two-pixel-pipe, depth-two early multicast fixture passed the structural
check as well. These are not mapped-area or timing-closure results.
The enabled shader diagnostic passed 1,005 cases, 222,498 checks, zero
output-word mismatches and zero ULP2 differences. Total cycles were
6,360,828 vs 6,507,521 in the retained Wave 40 run. Among 891 matching
per-case CYC entries, 429 improved and 462 tied. This is a cross-run
comparison, not a fixed-toolchain A/B or a frame-rate calibration.

## 26. Streaming scan, next-lane casts and opaque writeback

Local Verilator 5.020 diagnostic, four pixel engines with four apertures
and the same switches as the eight-engine spatial diagnostic in section 25.
Only `QuadPipeEn`, `InterpAheadEn` and `RopPipeEn` differ between arms.

| Workload | Off (cycles) | On (cycles) | Cycles saved |
|---|---:|---:|---:|
| 32x32 draw | 6,004 | 4,685 | 22.0% |
| 64x32 draw | 11,425 | 8,505 | 25.6% |
| 128x32 draw | 22,265 | 16,145 | 27.5% |
| 97-case corpus | 883,309 | 804,329 | 8.9% |

Both arms pass 70,816 checks, write 43,335 pixels and report QSTAT
1350/576/41627/49582. Clear cycles stay at 205/397/781. On the 64x32
draw each owner consumes 127 queued quads, preconverts 384 lanes and
submits 512 writes. Drain activity overlaps 2,275 interpolation cycles
per owner. The mixed workload shifts some visible cost to the batch
fence (`fswait` 31,685 -> 56,281 aggregate cycles). The next lane uses
idle converters, not a second full FMA pipeline. There is still only one
outstanding opaque batch per pipe. Do not apply this draw speedup to
blending, external DMA throughput or the desktop FPS model.

Backpressure check: eight streaming pipes sharing one primary aperture
passed the same corpus (943,005 cycles) and the 128x32 draw (34,349 cycles).
All eight submitted 512 writes each, with 3,717 to 8,777 blocked primary
request cycles per owner. The dedicated combiner ports remain separate.
This is a contention test, not an equal-bandwidth pipe-count comparison.

## 27. Drain decoupling, early-Z prefetch and fine tiles

Five opt-in changes on the ordered-quad raster path. All keep the 97-case
corpus bit-exact with identical QSTAT 1350/576/41627/49582 unless noted.

- **Double-buffered `OFF_FSO` + decoupled drain lifetime** (`g6lc_apu_rast`).
  The ROP drain bank is tracked by `drain_v/bank/cnt/layer_q` independently
  of the FS-pending `pend_*` bank, so frag production for batch N+1 overlaps
  the read/write drain of batch N. A bank-reuse guard holds `S_F_W0` while
  the drain still reads `wr_bank_q`, and `S_FIN_OK/BAD` wait on
  `!drain_v_q && !drain_busy`. `i_drain.count_i` samples the combinational
  `dnf_q` on the handoff edge (the registered `drain_cnt_q` lands one cycle
  late) — getting this wrong zeroes the first drain's pixel count.
- **Generalized `g6lc_apu_rop_pipe` (MRT + Early-Z opaque) +
  `g6lc_apu_xy_scoreboard`.** `ca_valid_i`/`att_o` iterate enabled
  attachments in ascending order so one opaque batch can write several
  render targets; the scoreboard is a reusable `(x,y)` occupancy CAM that
  feeds the drain-vs-frag coordinate hazard seam. Both default off.
- **`DepthPipeEn` early-Z prefetch** (`g6lc_apu_depth_pipe`). Arms at
  `S_F_LE0`/`ik_q>=1` for `da_valid && !fs_late && depth_test &&
  !depth_bias && !msaa && wq_empty && !xy_hazard`, issues a depth read on
  the shared MP port, and `S_DZ_RD` consumes the hit instead of a fresh
  read. Strict arm conditions keep it correct but it engages rarely in the
  shipped benches (`dpipe=0` on the streaming draw, which carries no depth
  test); the 4-pipe corpus moved only 793,735 -> 793,495 cycles.
- **`apu_fps_model.py --ext-dma-channels`.** External-DRAM-bound stage
  terms (`clear`, `rop`, `vtx_fetch`) scale by `min(mem_channels,
  ext_dma_channels)` while internal `mem_channels` stays visible
  (`ext_dma={n}`, default `1`, choices `1/2/4`). At `--ext-dma-channels 4`
  the `max` preset moves 231.0M -> 227.3M cycles (4.33 -> 4.40 FPS) and
  `ultra` 288.6M -> 286.2M (3.46 -> 3.49 FPS); `1` is the conservative
  single-`xf_axi_req_o` SoC boundary.
- **`TileFineEn` 8x8 fine tiles + `S_FLUSH`/`S_VS_ISS` handshake commit fix.**
  `TS=3`/`TILE_PX=8` for `PipeCount>=4` repartitions ownership so all eight
  pipes stay busy on small frames. On the 32/64/128-wide streaming draws
  (`RastPipes=8 MpPorts=8`) `active=8` and draw cycles fall 4,681/8,497/16,129
  (4 pipes) to 3,041/4,949/8,765 (-35% to -46%). Enabling 8-pipe drain
  pressure initially exposed a latent wave-handshake bug in `S_FLUSH` and
  `S_VS_ISS` where `shv_q && sh_work_ready_i` commit was nested inside the
  launch gate; decoupling presentation from commit restored 97/97 corpus
  pass (`533,042` cycles vs `793,499` at `TileFineEn=0`, `-32.8%`,
  `case2_cycles` `3,622 -> 2,053`, identical QSTAT).

## 28. Closing the streaming gap: blend RMW, HiZ+fine tiles, async batches and tile rcache

Four additional default-off cuts address the remaining serialization walls
identified in the `max(Tscan, Tinterp, Tdepth, TFS, Tmerge, Tmemory)` gap
analysis. All preserve bit-exact 97-case corpus output (`70,817` checks with
`TileBufEn=1`, identical QSTAT `1350/576/41627/49582`).

- **Cut 1 — Dedicated UNORM8 blend/RMW drain (`RopBlendEn`,
  `g6lc_apu_rop_blend`, attachment-tagged `g6lc_apu_xy_scoreboard`).**
  Extends `g6lc_apu_rop_pipe` with an optional two-phase destination read
  (`DstWait -> DstRequest -> DstRead -> Write`) and a purely combinational
  Q0.16 fixed-point blend ALU covering `R8G8B8A8_UNORM` / `B8G8R8A8_UNORM`,
  all 15 non-dual-source Vulkan blend factors (`0..14`), and all 5 blend ops
  (with `MIN`/`MAX` operating on raw un-factored channels per Vulkan). An
  attachment-tagged 64-entry write scoreboard (`u_xy_wr_sb`, `tags_q =
  drain_att`) stalls `DstWait` only on genuine same-`(x,y,att)` RAW hazards
  in `u_rop_wc` without false-stalling cross-attachment MRT traffic.
- **Cut 2 — `TileBufEn` + `TileFineEn` coexistence + `+scale_depth=1`
  benchmark.** Because `u_tile_buf` indexes fixed `16x16` anchors (`[15:4]`)
  and `4x4` HiZ quads (`[3:2]`), each pipe's `8x8` fine tiles touch strictly
  disjoint `4x4` quads. Removing the artificial exclusion enables 8-pipe fine
  tiles together with HiZ early-Z rejection; `8p` corpus cycles drop further
  `533,042 -> 496,223` (with `PERFR merge` falling `295,438 -> 135,230`,
  `-54.2%`).
- **Cut 3 — Double-buffered VSO ring + async batch-header FIFOs (`BatPipeEn`).**
  `i_geom_fe` (`GeomFeOnly`) toggles `vso_q` between `OFF_VSO` and its unused
  `OFF_FSI` carve window at `S_BATSYNC` (zero SRAM growth), while
  `g6lc_apu_rast_cluster` gives each pixel consumer a 2-deep batch-header
  FIFO (`bfq`) and 2-batch credit counter (`bat_inflight`). Pixel consumers
  exit `S_BATSYNC` in one cycle (`feabd[p]=1`) without waiting on slower
  siblings, and `i_geom_fe` runs up to one full vertex batch ahead on
  triangle-broadcast draws. On the 150-vertex (3-batch) `64x32` benchmark
  (`+scale_batches=1 +vscost=4`), consumer/producer barrier stall cycles drop
  `51,794 / 7,404 -> 0 / 0` (`57,192 -> 53,335` wall cycles).
- **Cut 4 — Coherent per-pipe 16-entry 64-bit tile read cache (`TileRcacheEn`,
  `g6lc_apu_tile_rcache`) + `g6lc_apu_sys_mc` (`ExtDmaChannels`).** Dual
  combinational read ports serve Early-Z depth (port A) and `RopBlendEn`
  destination reads (port B) with registered pending-snoop hit suppression
  (zero combinational handshake loops / zero `UNOPTFLAT`) and byte-masked
  write-updates from `mp_req_o` and `u_rop_wc`. `g6lc_apu_sys_mc` exposes
  `ExtDmaPorts` (`1/2/4`) AXI4 DMA masters directly above `g6lc_apu_vgsys`
  while keeping `g6lc_apu_sys` single-port backward-compatible.

| Workload (8 pipes, 8 MP ports, `GeomFeEn=1`) | Pre-cuts (`TileFineEn=0`) | `TileFineEn=1` | + Cuts 1–4 (`w48-all`) | Net change |
|---|---:|---:|---:|---:|
| 97-case Vulkan raster corpus | 793,499 | 533,042 | **461,819** | **-41.8%** (-47.7% vs 883,309 4p base) |
| `32x32` opaque draw | — | 3,041 | **2,589** | **-14.9%** (-56.9% vs 6,004 4p base) |
| `64x32` opaque draw | — | 4,949 | **4,499** | **-9.1%** (-60.6% vs 11,425 4p base) |
| `128x32` opaque draw | — | 8,765 | **8,319** | **-5.1%** (-62.6% vs 22,265 4p base) |
| `64x32` alpha-blended overlap (`+scale_blend=1`) | — | 35,071 (`RopBlendEn=0`) | **8,596** (`rcache=2,048`) | **-75.5% (4.08x)** |
| `64x32` Early-Z overlap (`+scale_depth=1`) | — | 15,811 (`TileRcacheEn=0`) | **13,471** (`dpipe=64, rcache=1,944`) | **-14.8%** |
| `64x32` 3-batch draw (`+scale_batches=1 +vscost=4`) | — | 57,192 (`BatPipeEn=0`) | **53,335** (`barrier=0`) | **-6.7% (0 barrier stalls)** |

Remaining limits: dual-source blend factors (`>=15`), non-UNORM8 blend targets,
logic-op, `fs_late`, `fs_ordered`, and MSAA still retain the serial FSM ROP
path; `Tinterp` (`interp=765,426` summed engine-cycles) and `Tsetup`
(`setup=227,034`) remain the next compute ceilings once `Tmerge`/`Tdepth`/
`S_BATSYNC` stalls are removed.

### Post-wave review hardening

A cross-wave audit across Waves 46–54 identified and fixed six correctness and
protocol corner cases:

1. **`u_xy_sb` 1:1 push/pop credit conservation:** gated `u_xy_sb.push_i` on
   `!drain_dst_req` so two-phase `RopBlendEn` reads push once per `(fragment,
   attachment)` instead of twice, enforced by `drain_done |-> xy_sb_empty_w`.
2. **8-byte-beat write-hazard keying + coherent `dst_hit_i` bypass:** keyed
   `u_xy_wr_sb` on `{dpx_w[15:1], 1'b0}` so a DRAM `DstRead` miss never fetches
   an 8 B beat whose companion pixel still sits uncommitted in `u_rop_wc`
   (protecting `u_tile_rcache` fill coherence), while `DstWait` takes coherent
   `u_tile_rcache` hits immediately without waiting on `dst_hazard_i`.
3. **Zero-write-mask blend skip:** `drain_blend_en_w` skips the `DstRead` RMW
   phase when `cwe_disable[att]` or `blend[att].mask == 4'h0`.
4. **`QuadPipeEn` / `InterpAheadEn` primitive-boundary hygiene:** added
   `ahead_valid_q`, cleared `walk_q`/`slot_valid_q` at `S_PR_I0`/`S_PR_WAIT`,
   gated `walk_q <= !scan_end` on `take_quad`, and added SVAs for both.
5. **Multi-batch peer FS-fault drain recovery (`g6lc_apu_rast_cluster`):**
   folded `seen_q` (already-retired/faulted engines) into `fe_all_done`,
   `bat_pipe_ok`, `credit`, and `fq_d`/`bfq` clears so a mid-draw consumer FS
   fault never deadlocks `i_geom_fe` in `S_PR_PUSH`, `S_CLP_WAIT`, or
   `S_BATSYNC` (verified by `+scale_batches=1 +scale_fault=1`).
6. **Shader front-end lookahead restart gate (`g6lc_apu_shwave`):** gated
   `la_fe_v_q <= la_fe_ok && !la_restart` symmetrically with `la_v_q`.

## 29. Post-FO4 Tinterp Cut A (next-quad pre-conversion & `t_frag_done` fold) `[MEASURED RTL]`

On top of the 1.0 GHz (`<=40.00 FO4`, `r21`) FO4 reduction commit (`9b8b1726f`),
an opt-in `Tinterp`/`Tscan` cut gated by `ahead_mode = quad_mode && InterpAheadEn && pipe4_w`
eliminates per-fragment `S_F_LNEXT` and quad-boundary `S_SCAN` dispatch bubbles:

- **Cut A (`g6lc_apu_rast.sv`):** Extends `ahead_edge[k]` / `cast_pair` / `cast_last`
  (guarded by `ahead_pair_q` so `cast_last` only fires if `cast_pair` captured the same
  frozen `slot_q` on `ik_q == 2`) to pre-convert `slot_q.base[k]` (lane 0 of the next
  queued quad) during lane 3, and folds `S_F_LNEXT` (lanes 0..2) and `S_SCAN` (lane 3
  with `slot_valid_q && ahead_is_quad_q`) directly into `t_frag_done()` launching
  `N_c = ahead_cv_q[c] * rcpa_q` at `S_F_LE0(ik_q=2)`.
- **Measured `w48-all` 8-pipe streaming A/B (bit-exact `70,817` checks, QSTAT `1350/576/41627/49582`, `g6lc_apu_rast = 38.00 FO4` unchanged):**
  - 97-case corpus: **`469,605 -> 458,863` cycles (`-2.29%`)**, `Tinterp` **`761,744 -> 730,956` (`-4.04%`)**, `Tscan` **`23,050 -> 12,502` (`-45.8%`)**.
  - Opaque draws (`32/64/128` wide, `active=8`): `2,614/4,524/8,344 ->` **`2,478/4,272/7,860` (`-5.20% / -5.57% / -5.80%`)**.
  - `+scale_depth=1`: `13,521 ->` **`13,005` (`-3.82%`)**; `+scale_blend=1`: `11,173 ->` **`10,811` (`-3.24%`)**; `+scale_batches=1 +scale_fault=1`: `134,432 ->` **`131,054` (`-2.51%`, `barriers=0`, `BATCHES_FAULT_RECOVERY PASS`)**.
- **Negative record — Cut B (forcing 7-cycle NR `rcp_fast_w` on `!da_valid || help_q || fs_late`):**
  Bit-exact but regressed corpus cycles (`+17.8k`, `interp +59k`, `fpn +209k`) because
  deferring `i_dsq` to `S_F_W1` overlaps its latency with `S_F_W1` + `op0..op2` on
  multi-varying fragments. Reverted cleanly.
