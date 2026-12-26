# Uncore notes — APU performance tuning & FPS scaling

**Domain:** graphics / APU · **Catalog id:** `apu-perf` · **Status:** configurable
throughput parameterization (`apu_cfg_t`), FP3 burst clear, RP5 dual-quad empty-span
scan, FP6-B quad-FMA interpolation, FP10-C fast ROP, and analytical FPS model
implemented and verified on `tb_g6lc_apu_rast` + Yosys `read_slang`.
Companion to `specs/architecture/performance-area-scalability.md`,
`specs/architecture/cycle-centric-fps-analysis.md`, and `architecture/uncore/apu-vulkan-engine.md`.

## 1. Intent
Document the SoC-level throughput knobs exposed on `g6lc_apu_cfg_pkg::apu_cfg_t`,
the measured RTL cycle deltas from each optimization wave, the analytical theoretical
FPS model (`corev_apu/apu/tools/apu_fps_model.py`), workload-specific tuning guidance,
and the concrete remaining bottlenecks between today's single-rasterizer architecture
and 30–60 FPS at 1080p / 2560×1080.

## 2. Configurable Throughput Surface (`g6lc_apu_cfg_pkg::apu_cfg_t`)

All throughput fields are **Venus-only** (`apu_cfg_legal` rejects any non-zero value
when `!VenusEn`). Every field uses `0` as the legacy default (resolved by `apu_eff_*`
helpers in `g6lc_apu_cfg_pkg.sv`) so pre-existing presets (`ApuOff`, `ApuVenus`,
`ApuVenusDisplay`, `ApuVenusDisplayUwfhd`, etc.) elaborate bit- and cycle-identically.

All 10 knobs are plumbed from `ApuCfg` through `g6lc_apu_sys` → `g6lc_apu_vgsys` →
`g6lc_apu_vgtop` → `g6lc_apu_shcluster` / `g6lc_apu_rast`:

| Field | Legal values (`VenusEn=1`) | Default (`0`) | Hardware unit & effect |
|---|---|---:|---|
| `ShaderCores` | `0`, or pow2 `{1,2,4,8,16}` | `1` | Parallel `g6lc_apu_shcore` pipelines in `g6lc_apu_shcluster` (linear compute/fragment wave scaling; `1` = zero-overhead pass-through) |
| `ShaderLanes` | `0`, `4`, `8` | `8` | SIMT lanes per shader core (`4` = compact/low-area SKU, `8` = max; bounded to 8 by 3-bit `ls_lane_q[2:0]` in `g6lc_apu_shwave`) |
| `MaxWaves` | `0`, or pow2 `{8,16,32,64}` | `32` | Per-core wave occupancy slots for memory-latency hiding |
| `TileBufEn` | `1'b0`, `1'b1` | `1'b0` | FP10-B on-chip 16×16 tile depth buffer + 4×4 HiZ early-Z overdraw rejection in `g6lc_apu_rast` |
| `VtxCacheEntries` | `0`, `16`, `32`, `64` | `0` | TP5 post-transform vertex cache in `g6lc_apu_rast` (reuses shaded VS outputs on indexed meshes) |
| `ClearBurstBeats` | `0`, `1`, `2`, `4`, `8` | `1` | FP3 NR1 multi-beat AXI write bursts in `S_CLR_B`/`S_CLR_BW` (up to 64 B = 16 RGBA8 pixels per burst, 4 KiB boundary guarded) |
| `ScanQuadsPerClk` | `0`, `1`, `2` | `1` | RP5 dual-quad empty-span skip in `S_SCAN` (`ec_nx = ec - (edy <<< 9)`, zero extra multipliers) |
| `InterpFmaLanes` | `0`, `2`, `4` | `2` | FP6-B quad-FMA vec4 varying interpolation (`S_F_V0` 9→5 cy/loc) + overlapped `S_F_LE0` (DIV issued at step 6 vs 13) + fused `S_F_PXI`/`S_F_PY2` + D32 early-Z / `1/wsum` divider overlap |
| `RopFastEn` | `1'b0`, `1'b1` | `1'b0` | FP10-C loop-free active-attachment priority skip (`f_first_ca`/`f_next_ca`, removes 7 wasted spin cycles/px on 1-attachment draws) + `S_ROP_WR`/`S_ROP_NX` single-cycle fusion + 2-beat NR1 read bursts (`S_ROP_RB` FS-out, `S_PR_VB` varying prefetch) |
| `TessGsEn` | `1'b0`, `1'b1` | `1'b0` | W8 hardware tessellation + geometry shader primitive pipeline in `g6lc_apu_rast` |

### Named SoC Presets (`corev_apu/include/g6lc_apu_cfg_pkg.sv`)

| Preset | Panel | Cores×Lanes | Waves | TileBuf | VtxCache | ClearBurst | ScanQuads | InterpFMA | RopFast | TessGs |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `ApuVenus` | none | 1×8 (8L) | 32 | 0 | 0 | 1 | 1 | 2 | 0 | 0 |
| `ApuVenusDisplay` | 1920×1080 | 1×8 (8L) | 32 | 0 | 0 | 1 | 1 | 2 | 0 | 0 |
| `ApuVenusDisplayUwfhd` | 2560×1080 | 1×8 (8L) | 32 | 0 | 0 | 1 | 1 | 2 | 0 | 0 |
| **`ApuVenusPerf`** | 1920×1080 | **4×8 (32L)** | 32 | **1** | **32** | **8** | **2** | **4** | **1** | 0 |
| **`ApuVenusUltra`** | 2560×1080 | **8×8 (64L)** | **64** | **1** | **64** | **8** | **2** | **4** | **1** | **1** |

Legality is verified by `verif/tb/apu/tb_apu_cfg_throughput.sv` (`71` checks PASS).

---

## 3. Measured RTL Cycle Breakdown (`tb_g6lc_apu_rast`)

Measured on `verif/tb/apu/run-apu-rast.sh` (97 directed graphics cases, Verilator 5.020,
all configurations bit-exact against golden expectations):

| Mode | Configuration | Total cycles | Checks | Δ vs. legacy |
|---|---|---:|---:|---:|
| **Default (legacy)** | `CB=1 SQ=1 TB=0 VTX=0 IFMA=2 RF=0` | `3,131,832` | `70,816` | baseline (`0.0%`) |
| **Fast-pipe** | `CB=8 SQ=2 TB=0 VTX=0 IFMA=4 RF=1` | **`2,112,037`** | `70,816` | **`−1,019,795 (−32.6%, 1.48×)`** |
| **Full-perf** | `CB=8 SQ=2 TB=1 VTX=32 IFMA=4 RF=1` | **`2,209,237`** | `70,817` | **`−922,595 (−29.5%, 1.42×)`** |
| **Ultra-vtx** | `CB=8 SQ=2 TB=1 VTX=64 IFMA=2 RF=0` | `3,229,097` | `70,816` | verified aperture + legality |

### Per-Stage `PERFR` Cycle Attribution (Fast-Pipe vs. Default)

| Stage | Default | Fast-Pipe (Wave 3) | Δ cycles | Speedup / Δ% | Driving knob |
|---|---:|---:|---:|---:|---|
| **`interp`** | `1,767,215` | `1,213,291` | **`−553,924`** | **`−31.3%` (`1.46×`)** | `InterpFmaLanes=4` (quad-FMA `S_F_V0` + overlapped `S_F_LE0` + D32 divider overlap) |
| **`merge` (ROP)** | `956,694` | `582,303` | **`−374,391`** | **`−39.1%` (`1.64×`)** | `RopFastEn=1` (`f_next_ca` skip + `S_ROP_WR`/`NX` fusion + 2-beat `S_ROP_RB`) |
| **`clear`** | `159,708` | `73,536` | **`−86,172`** | **`−54.0%` (`2.17×`)** | `ClearBurstBeats=8` (NR1 64 B write bursts) |
| **`scan`** | `27,583` | `22,435` | **`−5,148`** | **`−18.7%` (`1.23×`)** | `ScanQuadsPerClk=2` (dual-quad empty skip) |
| **`setup`** | `75,052` | `72,958` | **`−2,094`** | **`−2.8%`** | `RopFastEn=1` (2-beat `S_PR_VB` varying prefetch, `mpn −1,047`) |
| **Total busy** | `3,131,365` | `2,111,570` | **`−1,019,795`** | **`−32.6%` (`1.48×`)** | *(Full-perf with `TB=1, VTX=32`: `2,208,770`, `−29.5%`)* |

### Synthesis & Timing Notes (Yosys `read_slang`)
- `g6lc_apu_rast_fixture` (`Enable=1, CB=8, SQ=2, TB=1, VTX=32, IFMA=4, RF=1`):
  `read_slang` + `hierarchy -check` + `proc` + `opt` + `memory_collect` + `check -assert`
  + `synth -noabc` + `select -assert-none t:$dlatch` → **`RC=0`, 0 problems, 0 latches,
  483,005 cells** (vs. `455,773` cells at `IFMA=2, RF=0` — `+6.0%` rast area for a
  **32.6%** rasterizer cycle reduction).
- `f_first_ca` / `f_next_ca` use loop-free 8-way priority logic (`m & (8'hFF << (cur+1))`)
  so Yosys slang elaborates cleanly with zero unroll blowup and short combinational depth.
- `ScanQuadsPerClk=2` adds zero multipliers (`ec - (edy <<< 9)`).

---

## 4. Analytical Theoretical FPS (`apu_fps_model.py`)

Calibrated to `specs/architecture/performance-area-scalability.md` (§10.2 / §12.2) and
the measured RTL deltas above. Run:

```bash
python3 corev_apu/apu/tools/apu_fps_model.py --preset all
```

Reference workload: **500k triangles, 2.5× overdraw, 64 FS instructions/frag, 1.0 GHz**:

| Preset | Resolution | Config summary | Frame cycles | vs. base | Theoretical FPS | Bottleneck |
|---|---|---|---:|---:|---:|---|
| **`baseline`** (`ApuVenus`) | 1920×1080 | 1c×8L, 32w, CB1, SQ1, IFMA2, RF0, TB0, VTX0 | `1.53 G` | `1.00×` | **`0.65 FPS`** | Fragment shading (`57%`) |
| **`perf`** (`ApuVenusPerf`) | 1920×1080 | 4c×8L, 32w, CB8, SQ2, IFMA4, RF1, TB1, VTX32 | `411.2 M` | **`3.73×`** | **`2.43 FPS`** | Fragment (`42%`) ≈ Scan/Interp (`42%`) |
| **`ultra`** (`ApuVenusUltra`) | 2560×1080 | 8c×8L, 64w, CB8, SQ2, IFMA4, RF1, TB1, VTX64 | `359.3 M` | **`4.27×`** *(~5.7×/px)* | **`2.78 FPS`** | Scan/Interp (`64%`) |

*(Scaling clock frequency scales FPS linearly, e.g. 1.5 GHz gives `3.65 FPS` on `ApuVenusPerf`
and `4.17 FPS` on `ApuVenusUltra` for this heavy 500k-tri / 64-inst workload; lighter scenes
such as `vkgame3d` at ~13k tris / 1.5× overdraw run proportionally faster.)*

---

## 5. Workload Tuning Guidance

1. **Always enable on performance SKUs:** `ClearBurstBeats=8`, `ScanQuadsPerClk=2`,
   `InterpFmaLanes=4`, `RopFastEn=1`. These four knobs have **pure positive ROI** on
   every tested workload (`−32.1%` cycles on `tb_g6lc_apu_rast` for `+3.3%` rast area).
2. **Enable `VtxCacheEntries` (32 or 64) for real indexed 3D meshes, keep `0` for tiny
   stub-VS microbenches:** The TP5 cache cuts VS invocations by up to `42%–90%` on shared
   vertices, but its tag-lookup + 18-word copy overhead (~98k cy on `tb_g6lc_apu_rast`)
   only pays off when the vertex shader exceeds ~30 instructions (real MVP/lighting VS).
3. **Enable `TileBufEn=1` for overdraw-heavy 3D scenes (`overdraw >= 1.5×`):** 4×4 HiZ
   early-Z rejection avoids both DRAM depth reads and fragment shader launches on occluded
   quads; on single-layer non-occluded microbenches it adds slight tile-management traffic.
4. **Match `ShaderCores` to rasterizer throughput:** At `InterpFmaLanes=4, RopFastEn=1`,
   `ShaderCores=4` (`ApuVenusPerf`) balances fragment shading (`42%`) and rasterizer
   scan/interp (`42%`) almost 1:1. Going to `ShaderCores=8` (`ApuVenusUltra`) drops
   fragment shading to `26%` and exposes the rasterizer as the primary bottleneck (`64%`).

---

## 6. Next High-Leverage Rungs Toward 30–60 FPS at 1080p

With `ApuVenusPerf` / `ApuVenusUltra`, the **dominant remaining bottleneck** is the
single-fragment serial micro-sequencer in `g6lc_apu_rast` (`interp` + `merge` still take
~50–65 cycles/pixel on `IFMA=4, RF=1`, vs. the G-F2 target of 1–4 pixels/clock):

1. **FP6-C — Pipelined 1-Pixel/Clock (or 2×2-Quad-Parallel) Interpolator & Attribute
   Writer (`g6lc_apu_rast`):** Replace the per-fragment `S_F_LE0 → S_F_V0 → S_F_VW0/1`
   sequential FSM with a 4-stage streaming pipeline (edge→bary→rcp→vec4-interp) that
   accepts 1 fragment/cycle and writes `fs_in` in NR1 multi-beat bursts (`12×–16×` gain
   on `interp`, cutting 1080p scan/interp from `~172 M` → `~15 M` cycles).
2. **FP10-A Integration — Wire `g6lc_apu_rop_wc` into `g6lc_apu_rast` ROP Write Path:**
   `g6lc_apu_rop_wc.sv` (verified standalone at **16× NR1 burst reduction** on 64 B RGBA8
   spans) is ready to sit between `S_ROP_WR` and `apmem`, turning single-pixel ROP writes
   into coalesced 64 B cache-line bursts.
3. **FP10-D — Multi-Rasterizer Tile Partitioning (`RastPipes = 2, 4`):** Partition screen
   tiles (e.g. 16×16 tiles striped across `RastPipes` parallel `g6lc_apu_rast` instances,
   mirroring `g6lc_apu_shcluster`) to scale fill rate linearly to **4–8 pixels/clock**.
4. **FP4 — Burst Vertex Attribute Gather (`S_GA_RD`):** Convert single-beat vertex
   attribute reads to NR1 multi-beat bursts (cutting vertex fetch latency 4×–8×).
5. **FP9 Integration — Dedicated `g6lc_apu_tex_unit` in `g6lc_apu_shwave`:** Wire the
   already-verified `g6lc_apu_tex_unit` (BC1–BC7 + 2-way cache) directly onto the wave
   sampler path for 4 bilinear samples/clock instead of lane-serial sampling.

---

## Wave-4 Cycle-Centric Update (`InterpPipeEn`, `VtxBurstEn`, `RopWcEn`)
- Added 3 new Venus-only `apu_cfg_t` knobs (`default=0`, legacy bit- and cycle-identical `3,131,832` cy):
  - **`InterpPipeEn=1`** (requires `InterpFmaLanes>=4`): fuses `S_F_V0`+`S_F_VW0`, overlaps `S_F_VW1`→next `op0`, pre-issues `op0` in `S_F_LSET`, and runs 3-lane `S_F_WB0`+`WB1/WB3` fusion (**`interp` `1,213,291 → 1,113,708`, `−8.2%`**).
  - **`VtxBurstEn=1`**: multi-beat NR1 read bursts for `S_GA_RD` vertex gather (**`gather` `59,891 → 57,227`, `−4.4%`**).
  - **`RopWcEn`** (`g6lc_apu_rop_wc` on `wq` drain): bit-exact PASS and Yosys-clean, but **disabled (`0`) in `ApuVenusPerf`/`ApuVenusUltra`** because read-interleaved `S_MPW` barriers on the single shared port flush the combiner every pixel (`+166k` cy); keep `0` until ROP gets a dedicated write port.
- **Measured `tb_g6lc_apu_rast` (`CB=8, SQ=2, IFMA=4, RF=1, IP=1, VB=1, RWC=0`):** **`2,009,851` cycles** (**`−35.8%` / `1.56×` vs legacy**, **`−4.8%` vs Wave-3**), `70,816` checks PASS; Yosys full Wave-4 synth **`RC=0`, `0` problems, `0` latches** (`493,353` cells); `tb_apu_cfg_throughput` (`85` checks), `run-apu-vgctl.sh`, and `run-apu-shcluster.sh` all PASS.

## Wave-5 Cycle-Centric Update (`need_rs_w` DIV Skip, `rdiv_q` Overlap, `S_F_PXI+PY2`, `S_ROP_WR→S_MPW`)
- Under existing `InterpPipeEn=1` + `RopFastEn=1` (zero new `apu_cfg_t` fields, exact legacy `3,131,832` cy):
  - Skipped unused 14-cycle `1/wsum` DIV when `!need_rs_w`, overlapped `rdiv_q` behind `S_F_V0` `op0..op2` + skipped `S_F_LSET` entry, fused `S_F_PXI+S_F_PY2`, and bypassed `S_ROP_R0` directly from `S_ROP_WR` to `S_MPW`.
- **Measured `tb_g6lc_apu_rast`:** Fast-pipe **`1,869,920` cycles** (**`−40.3%` / `1.67×` vs legacy**, **`−7.0%` vs Wave-4**; `interp` **`975,231`**, **`−44.8%` vs legacy**; `70,816` checks PASS); Full-perf (`+ TB=1, VTX=32`) **`1,968,260` cycles** (`70,817` checks PASS).
- **Yosys Wave-5 synth:** **`RC=0`, `0` problems, `0` latches, `491,784` cells** (`−1,569` vs Wave-4); Verilator lint clean.
- **Calibrated `apu_fps_model.py` (1 GHz):** `ApuVenusPerf` **`2.53 FPS`** (`3.89×`), `ApuVenusUltra` **`2.96 FPS`** (`4.55×`, `~6.1×`/px).

## Wave-6 Multi-Pipe Scaling & Separation-of-Concerns Update (`g6lc_apu_rast_cluster`, `RastPipes`)
- Implemented `corev_apu/apu/g6lc_apu_rast_cluster.sv` (`RastPipes ∈ {0→1, 1, 2, 4}`, 16-row tile-strip partitioning `y[4]`/`y[5:4]`, exact `QSTAT` aggregation, NR1 burst-locked RR arbiters) and plumbed `apu_cfg_t.RastPipes` (`tb_apu_cfg_throughput`: `94/94` checks PASS; `run-apu-vgctl.sh`, `run-apu-shcluster.sh`, and `g6lc_apu_sys` `ApuVenusPerf` lint all PASS).
- **Measured `tb_g6lc_apu_rast` (97 cases, `70,816` bit-exact checks) & Yosys area (`0` latches):**
  - `RastPipes=1` (legacy): `3,131,832` cy · `RastPipes=1` (W5/W6 fast): `1,869,920` cy (`493,243` cells)
  - **`RastPipes=2`: `1,571,874` cy (`1.19×` vs 1-pipe, `1.99×` / `−49.8%` vs legacy; `996,194` cells = `2.02×` area)**
  - `RastPipes=4`: `1,657,307` cy (`1.13×` vs 1-pipe — front-end `gather`/`setup` duplication + shared `mp_req` contention saturate past 2 pipes)
- **Preset tuning:** Both `ApuVenusPerf` and `ApuVenusUltra` use **`RastPipes=2`** (`apu_fps_model.py`: **`2.89 FPS` / `4.43×`** on `Perf`, **`3.66 FPS` / `5.62×`** on `Ultra`); `RastPipes=4` stays legal for fill-bound scenes. Linear `K×` area-to-FPS scaling next requires separating **1 shared geometry front-end** from **`K` dedicated-port pixel back-ends**.

## Wave-7 Front-End/Back-End Separation & Dedicated-Port Scaling (`7A`, `7B`, `7C`)
- Implemented **7A** (Pipe 0 broadcasts transformed `{vso_base, brk, nv}` to Pipes `1..N-1`; `gather` stays **flat at `57,227`** across 1p/2p/4p instead of `516k`), **7B** (`f_pipe_owns_bbox` early strip cull at `S_PR_BBX` before `1/area` DIV & `S_PR_VF`), and **7C** (`MpPorts` dedicated per-pipe memory ports on `g6lc_apu_rast_cluster`).
- **Measured `tb_g6lc_apu_rast` (97 cases, `70,816` bit-exact checks, identical `QSTAT`):**
  - `2p shared-mp` (`vgtop` default): **`1,554,637` cy** (`2.01×` vs legacy; Yosys `989,571` cells, `0` latches, `−6,623` cells vs W6).
  - `4p shared-mp`: **`1,568,496` cy** (`−88,811` vs W6 `4p`).
  - `2p / 4p dedicated-mp`: **`1,424,070` cy** (**`2.20×` / `−54.5%` vs legacy**; `mpw` drops `−78k..−138k`).
- **Next separation seam:** Wiring `RastPipes` dedicated `apmem` ports in `g6lc_apu_vgtop` + allowing `g6lc_apu_shcluster` to accept concurrent graphics wave batches from multiple `RastPipes` onto idle `ShaderCores` (eliminating the `sh_work` single-batch ceiling where `2pd == 4pd`).

## Wave-8 SoC Dedicated `apmem` Ports & Multi-Inflight Tagged Graphics Waves (`8A`, `8B`)
- **8A (SoC Dedicated `apmem` Ports):** Wired `MpPorts=RastPipes` through `g6lc_apu_vgtop` (`VgtMpPorts = 6 + RastPipes - 1`) and `g6lc_apu_vgsys` (`g6lc_apu_apmem #(.N(APU_MP_N + RastPipes - 1))`), bringing the **`1,424,070`-cycle (`2.20×` / `−54.5%` vs legacy)** dedicated-port speedup into real `ApuVenusPerf` SoC silicon (`0` extra ports/cells when `RastPipes==1`).
- **8B (Multi-Inflight Tagged Graphics Waves):** Added `work_tag_i`/`done_tag_o`, idle-core RR (`gfx_gnt_w`), and `gfx_cpl_pend_q` in `g6lc_apu_shcluster`, latched per-core `desc_q`/`pushn_q`/`pushd_q` in `g6lc_apu_shcore`, and wired `ShMultiInflight=1` through `g6lc_apu_rast_cluster` + `g6lc_apu_vgtop`.
- **Verification:** `tb_g6lc_apu_rast` (`70,816` checks bit-exact PASS across `1p/2p/4p` `SMI=0/1`; `+828` cy on 1-cycle mock shader for `SMI=1`, expected to pay off on multi-hundred-cycle real FS waves); `g6lc_apu_sys` (`ApuVenusPerf`) Verilator lint **`RC=0` (0 errors/warnings)**; Yosys `g6lc_apu_rast_cluster` (`RastPipes=2, MpPorts=2, SMI=1`) **`989,667` cells (`+0.01%`), `0` latches**.
- **Follow-ups:** Fix latent `g6lc_apu_shwave.sv:5651` `BLKLOOPINIT` at `MaxWaves=64` (`ApuVenusUltra`), and run `tb_g6lc_apu_shcluster` Case 6 (`do_gfx_concurrent`) on `ovh_calltorch` (`apu-repo-verilator`).

## Wave-9 `ApuVenusUltra` `BLKLOOPINIT` Fix & 2D 16×16 Tile Partitioning (`9A`, `9B`)
- **9A (`g6lc_apu_shwave.sv`):** Replaced unpacked-array `for (w < MaxWaves)` NBA reset loops with `'{default: ...}`; `g6lc_apu_sys` (`ApuVenusUltra`: `ShaderCores=8, MaxWaves=64, RastPipes=2, MpPorts=2`) Verilator lint now passes **`RC=0`, `0` errors, `0` warnings**.
- **9B (`g6lc_apu_rast.sv` 2D Tile Partition `{y[4], x[4]} == PipeId[1:0]`):** Broke the `4p == 2p` wall with 2D `f_pipe_owns_x`/`f_pipe_owns_bbox`, X-tile `S_CLR_X`/`S_SCAN` skips + dual-quad boundary guard, preserving 100% `TileBufEn=1` coherence and full 8-beat `ClearBurstBeats` bursts.
- **Measured `tb_g6lc_apu_rast` (97 cases, bit-exact):** `4p TB0` dropped to **`1,062,126` cy** (**`2.95×` / `−66.1%` vs legacy**, **`1.76×` vs `1p`**, **`1.34×` vs `2p`**, `70,816` checks PASS); `4p TB1+VTX32` **`1,160,463` cy** (`70,817` checks PASS). Yosys `g6lc_apu_rast_fixture` (`PipeCount=4, PipeId=3`): **`495,047` cells (`+0.4%`), `0` latches**.

## Wave-10 `ApuVenusUltra` 4-Pipe Promotion & Post-Setup Broadcast (`10A`, `10B`)
- **10A (`ApuVenusUltra.RastPipes=4`):** Promoted `ApuVenusUltra` to `RastPipes=4` (`tb_apu_cfg_throughput` **`94/94` PASS**; `g6lc_apu_sys` Verilator lint at `RastPipes=4, MpPorts=4, ShaderCores=8, MaxWaves=64, apmem N=11` **`RC=0`, 0 errors/warnings**; `apu_fps_model.py` **`4.28 FPS` / `6.57×`**).
- **10B (`PrimBcastEn`, measured negative result, gated `default=0`):** Post-`S_PR_RCD` triangle broadcast from Pipe 0 passed bit-exact (`70,816`/`70,817` checks, Yosys `0` latches) and halved setup cycles, but regressed wall-clock (`+3.6%` on `2p`, `+7.7%` on `4p`: `S_PR_WAIT = 2.11M` cy) because Pipe 0's monolithic FSM starves peers while rasterizing its own pixels. Gated behind opt-in `PrimBcastEn = 1'b0` so default multi-pipe keeps Wave-9's **`1,062,126`-cy (`2.95×`)** parallel setup until a dedicated standalone `g6lc_apu_geom_fe` module is split out.

## Waves 11–14 Completion (`MemOutstPerPort`, `TexUnitEn`, `WavePipeEn`, `RopWcEn` Bypass, `cmdexec` Bursts)
- **Wave 11 (`MemOutstPerPort ∈ {1,2,4}`, `Perf=2`, `Ultra=4`):** Same-ID AXI4 pipelined per-port multi-outstanding in `g6lc_apu_apmem` (`2.00×` @2, **`2.43×` @4**, `129/129` checks PASS; Yosys `N=11` `+2.18%` cells, `0` latches).
- **Wave 12 (`TexUnitEn`, `Perf/Ultra=1`):** Wired `g6lc_apu_tex_unit` into `g6lc_apu_shwave` (`76/76` texture cases faster, `−4..−6%` on BC2/BC6H/BC7 & `texarr`, `222,498` checks bit-exact, `0` ULP diffs; Yosys `0` latches, `Enable=0` → `0` cells).
- **Wave 13 (`WavePipeEn`, `Perf/Ultra=1`):** `W_WB→W_F0` fusion + `la_fire` RAW operand forwarding in `g6lc_apu_shwave` (`−144,170` cy / `−2.11%` across 1,005 cases, **`887/891` cases faster**, up to `−10.62%`, **`la_blk_sov_q` `6,261 → 0` (`−100%`)**, perfectly additive with `TexUnitEn` for `−149,576` cy combined).
- **Wave 14 (`CS-2b` + `CS-6b`):** Disjoint `fso_q` read bypass on `RopWcEn` recovered `−135k` cy (`67%` of `S_MPW` reads skip flush, bit-exact `70,816` checks, `0` latches) but remains `+9.2%` on single shared port → presets stay `RopWcEn=0`; `VtxBurstEn` indirect-operand NR1 bursts added to `g6lc_apu_cmdexec` (`53` cases / `274` checks PASS).
- **Final calibrated `apu_fps_model.py` (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts):** `ApuVenusPerf` **`3.12 FPS` (`4.79×`)**; `ApuVenusUltra` **`4.55 FPS` (`6.99×` / `~9.3×` per pixel)**; `tb_apu_cfg_throughput` **`116/116` checks PASS**; `g6lc_apu_sys` Verilator lint **`RC=0`, 0 errors** on both `Perf` and `Ultra`.

## Waves 16–18 Underlying-Mechanism Upgrades (`CS-2c`, `CS-5b`, `CS-1b`)
- **Wave 16 (`CS-2c` Dedicated Write-Only ROP Port):** Added `rop_mp_*` through `rast → cluster → vgtop → vgsys` (`apmem N=15` lint `RC=0`, Yosys `0` latches, `mpn −255,717`); proved `g6lc_apu_rop_wc`'s single-buffered `S_COLLECT`/`S_ISSUE` FSM (not port contention) limits writeback → presets stay `RopWcEn=0`.
- **Wave 17 (`CS-5b` `W_WB → W_PRE` Direct Cutover):** Saved another `−31,494` cy on `tb_g6lc_apu_shwave` (`6,840,394 → 6,659,324`, `−181,070` cy / `−2.65%` combined Waves 12+13+17 across `222,498` bit-exact checks, `0` regressions).
- **Wave 18 (`CS-1b` Parallel 3-Edge `CVT` in `S_F_LE0`):** Added `i_cvt2`/`i_cvt3` under `InterpPipeEn=1` (`+1.83%` cells, `0` latches), cutting `interp` `−49,200` cy (`−47.6%` vs legacy) and pushing `4p TB0` to **`1,034,931` cy (`3.026×` / `−67.0%` vs legacy `3,131,832`)**; updated `apu_fps_model.py`: `ApuVenusPerf` **`3.17 FPS` (`4.87×`)**, `ApuVenusUltra` **`4.64 FPS` (`7.11×`)**.

## Waves 19–22 Separation-of-Concerns & Proportional Scaling Progress Notes
- **Wave 19 (`CS-2d` Ping-Pong Double-Buffered `g6lc_apu_rop_wc`):** Two-bank collect/drain (`6,936` cells, `0` latches, `run-apu-rop-wc.sh` 60 checks PASS) flipped `RopWcEn=1` into a net **WIN** on both `1p` (`1,800,608` cy, `−20,112` vs `=0`) and `4p` (**`1,026,292` cy**, **`3.051×` / `−67.2%` vs legacy `3,131,832`**), `mpn −68%`, `merge −52,354`. Promoted **`RopWcEn=1`** on `ApuVenusPerf`, `ApuVenusUltra`, and `ApuVenusMax`.
- **Wave 20 (Seam 3 `MemChannels ∈ {1,2}` Dual-Channel Crossbar):** Added `g6lc_apu_apmem_cluster.sv` (64B `addr[6]` interleave, `SramEn=0` on ch1, sticky per-port ordering, elastic skid): `tb_g6lc_apu_apmem_cluster` **1,672 checks PASS**, **`1.52×`** dual-channel throughput (`751 → 493` cy), Yosys `0` latches, `Ultra`/`Max` set `MemChannels=2`.
- **Wave 21 (Seam 2 4-Tap Quad-Batch `g6lc_apu_tex_unit` Feed):** Batches up to 4 bilinear/trilinear gather taps (`lane_mask_i` up to `4'b1111`) per request in `g6lc_apu_shwave.sv`: **`6,659,324 → 6,652,949` (`−6,375` cy; `−187,445` cy / `−2.74%` combined Waves 12+13+17+21)** across 1,005 cases / `222,498` bit-exact checks (`40/40` texture cases faster, `0` regressions).
- **Wave 22 (`ApuVenusMax` Preset & Final Calibration):** Added `ApuVenusMax` (`16c×8L = 128` lanes, `RP=4, MC=2, MO=4`, all throughput knobs enabled; `tb_apu_cfg_throughput` **`134/134` checks PASS**). Calibrated `apu_fps_model.py` (1 GHz, 500k tris, 2.5× overdraw, 64 FS insts): `ApuVenusPerf` **`3.26 FPS` (`5.01×`)**, `ApuVenusUltra` **`4.81 FPS` (`7.38×`)**, **`ApuVenusMax` `6.40 FPS` (`9.83×` / `~13.1×` per pixel)** (`scan` now `61.6%` → next physical split is standalone `g6lc_apu_geom_fe` + lightweight streaming `g6lc_apu_pix_be`).

## Waves 23–26 Proportional-Scaling Expansion (`MemChannels=4`, `RastPipes=8`, `TexUnits`)
- **Wave 23 (`MemChannels=4`, `32 B/clk`):** Generalized `g6lc_apu_apmem_cluster` (`addr[7:6]` 64B interleave, `SramEn=0` on ch1..3, `ApuVenusMax.MemChannels=4`): `run-apu-apmem-cluster.sh` **2,606 checks PASS**, `MC1=751 → MC2=493 (1.52×) → MC4=448 (1.68×)` on `N=4` requesters, T9 4-way simultaneous AR PASS, Yosys `0` latches.
- **Wave 24 (`RastPipes=8`, 2D `{y[4],x[5],x[4]}`):** Extended `g6lc_apu_rast` & `g6lc_apu_rast_cluster` (`g_mp_grp` 2:1 grouped arbiters so `TotalMpPorts=15 ≤ 15` fits 4-bit AXI IDs; `ApuVenusMax.RastPipes=8`): `run-apu-rast.sh` **70,816 checks bit-exact** across `1p` (`3,131,832`), `4p` (`1,026,292`), `8p8` (`1,026,296`), and `8p4` (`1,048,006`), Yosys `504,535` cells, `0` latches.
- **Wave 25 (`TexUnits` Decoupling):** Added `apu_cfg_t.TexUnits` (`Perf=2, Ultra=4, Max=8`; `tb_apu_cfg_throughput` **152/152 checks PASS**), shedding **`~264k` / `~528k` / `~1.05M` cells** across `Perf`/`Ultra`/`Max` via stride-based per-core `TexUnitEn` gating in `g6lc_apu_shcluster`, with `Perf`/`Ultra`/`Max` full-stack sys lint **`RC=0`, 0 errors**.
- **Wave 26 (Calibrated `apu_fps_model.py`):** `ApuVenusPerf` **`3.26 FPS` (`5.01×`)**, `ApuVenusUltra` **`4.81 FPS` (`7.38×`)**, **`ApuVenusMax` (`16c/8tu, 8p, 4ch, 4mo`) `7.57 FPS` (`11.61×` / `~15.5×` per pixel)**.

## Waves 27–30 Priority-Order Proportional-Scaling Cuts (`Cut 3`, `Cut 2`, `Cut 1`)
- **Wave 27 (Cut 3 — 2-Deep Full-Rate Skid in `g6lc_apu_apmem_cluster`):** Upgraded `occ_q` skid to 2-deep ping-pong / pop-and-push (`+104` cells, `0` latches): `run-apu-apmem-cluster.sh` **`2,614/2,614` checks PASS**, `MC4 448 → 420` cy (`−6.25%`, `1.79×` vs MC1).
- **Wave 28 (Cut 2 — Cluster-Shared `g6lc_apu_tex_unit` via `g6lc_apu_tex_shared` + `ExtTexUnit` Seam):** Every pair of shader cores (`TexStride = ShaderCores/EffTexUnits = 2`) now shares one 4-tap `g6lc_apu_tex_unit` via a `1,132`-cell transaction-locked RR arbiter (`0` latches): `ExtTexUnit` A/B **byte-identical** (`5,504` checks, `188,873` cy), `tb_g6lc_apu_tex_shared` **72 checks PASS**, retaining **`~262k` / `~523k` / `~1.047M` cell savings** while accelerating **100% of cores** (`16/16` on `Max`).
- **Wave 29 (Cut 1 — `S_F_LE0/PXI/W0` & `S_F_DONE` Fragment-Pipeline Bubble Elimination):** Folded `S_F_PXI`, `S_F_W0`, and `S_F_LSET@8` under `pipe4_w` (`+2,789` cells / `+0.55%`, `0` latches): `1p` legacy **`3,131,832` (EXACT)**, `1p` fast **`1,705,101` (`−95,507` / `−5.31%`)**, **`4p TB0` `972,931` (`−53,361` / `−5.20%` — `< 1M` cy, `3.219×` vs legacy!)**, `8p8` **`972,935` (`−53,361`)**, `70,816`–`70,817` checks bit-exact + identical `QSTAT`.
- **Wave 30 (Final Calibration):** `ApuVenusPerf` **`3.31 FPS` (`5.09×`)**, `ApuVenusUltra` **`4.91 FPS` (`7.54×`)**, **`ApuVenusMax` `7.77 FPS` (`11.92×` / `~15.9×` per pixel)** (`Perf`/`Ultra`/`Max` sys lint all `RC=0`, `0` errors).

## Waves 31–34 Seam B Memory Unblocking & ROP Merge-Path Fusion
- **Wave 31 (Seam B1 — 2-Deep Full-Rate Write-Burst Skid in `g6lc_apu_apmem`):** Added `bw2_*_q` tail skid + 4-way `{pop,push}` in `S_BW_W` (`+7,756` cells / `+0.45%`, `0` latches, zero `w_ready→req_ready` comb path): `run-apu-apmem.sh` `127/129/129` PASS, `run-apu-apmem-cluster.sh` **`2,614/2,614` PASS**, consecutive write accepts **`2 → 5` (`2.5×`)**, T11 `932 → 904`.
- **Wave 32 (Seam B2 — 4-Bit AXI-ID Pool for `N > 15` + Uncontended `RastPipes=8` Ports):** Added `PW=$clog2(N+1)` and parameter-gated 16-entry rd/wr AXI-ID pool in `g6lc_apu_apmem` (`0` overhead for `N ≤ 15`; Yosys `N=23, MO=4` `163,494` cells, `0` latches; directed `N=23, MO=4` T14 **`279/279` PASS**); lifted `RastMpPorts = RastPipes` in `vgtop`/`vgsys` (`TotalMpPorts=23` on `ApuVenusMax`, eliminating 2:1 `g_mp_grp` arbitration on 8 raster + 8 ROP ports).
- **Wave 33 (`S_ROP_R2 → S_ROP_WR` & `S_ROP_R0` Helper-Skip Prefetch Fusion):** Under `RopFastEn=1`, muxed R2 colour into existing packer (`+2,821` cells / `+0.56%`, `0` latches): `1p` legacy **`3,131,832` (EXACT)**, `1p` fast **`1,667,218` (`−37,883` / `−2.22%`)**, **`4p TB0` `951,110` (`−21,821` / `−2.24%` — `3.293×` vs legacy!)**, `8p8` **`951,114`**, `merge` **`528,545 → 490,481` (`−38,064` / `−7.20%`)**, `70,816`–`70,817` checks bit-exact + identical `QSTAT`.
- **Wave 34 (Final Calibration):** `ApuVenusPerf` **`3.42 FPS` (`5.25×`)**, `ApuVenusUltra` **`5.14 FPS` (`7.89×`)**, **`ApuVenusMax` `8.20 FPS` (`12.58×` / `~16.8×` per pixel)** (`Perf`/`Ultra`/`Max` sys lint all `RC=0`, `0` errors).

## Waves 35–37 Cut A1: Standalone `GeomFeOnly` Producer & `GeomFeEn` Promotion
- **Wave 35 (Cut A1 — Standalone `GeomFeOnly` Producer + 4-Deep Per-Pipe `apu_fe_prim_t` FIFOs):** Decoupled the geometry producer onto its own independent FSM (`GeomFeOnly=1`) with 4-deep per-pipe FIFOs (`g6lc_apu_rast_cluster`, 4-bit shader tags in `g6lc_apu_shcluster`/`vgtop`): flipped Wave-10B's `+7.7%` regression into a measured win on `4p TB0` (**`925,104` cy, `−2.73%` / `3.385×` vs legacy**), `4p TB1` (**`1,023,359` cy, `−5.27%`**, `70,817` checks), and `8p8` (**`925,108` cy, `−2.73%`**), slashing `setup` **`−47.5%`/`−57.6%`** and `clip` **`−52.2%`/`−61.0%`**, `70,816`–`70,817` checks bit-exact + identical `QSTAT`, `tb_g6lc_apu_shcluster` **405 checks PASS**, Yosys `0` latches.
- **Wave 36 (Cut A1b — `GeomFeEn` Config Promotion):** Added `apu_cfg_t.GeomFeEn` (`default=0`, promoted `1` on `ApuVenusPerf`/`Ultra`/`Max`; `tb_apu_cfg_throughput` **`162/162` PASS**); Yosys `g6lc_apu_rast_cluster` (`2p, GeomFeEn=1, RopWcEn=1`) **`1,511,460` cells, `0` problems, `0` latches**; `Perf`/`Ultra`/`Max` full-stack sys lint **`RC=0`, `0` errors**.
- **Wave 37 (Final Calibration):** `ApuVenusPerf` **`3.74 FPS` (`5.74×`)**, `ApuVenusUltra` **`5.54 FPS` (`8.50×`)**, **`ApuVenusMax` `8.72 FPS` (`13.39×` / `~17.9×` per pixel)**.

## Waves 38–41: Physical `GeomFeOnly` Dead-Strip, `DrawQueueEn`, & `W_PRE→W_EX` Shader Bypass
- **Wave 38 (Cut 1A — Physical `GeomFeOnly` Pixel Dead-Strip):** `HasPixBe = !GeomFeOnly` + compile-time `st_eff` 121-state pixel remap + generate-gated `i_fma2/3/4`, `i_cvt2/3`, `u_tile_buf`, `u_rop_wc` in `g6lc_apu_rast.sv`: cuts `GeomFeOnly=1` Yosys area **`509,910 → 406,518` cells (`−103,392` / `−20.28%`, `0` latches)** and `2p` `GeomFeEn=1` cluster **`−19,039` cells**, with all 6 `run-apu-rast.sh` configs (`70,816`–`70,817` checks) cycle- and bit-exact.
- **Wave 39 (Cut 3 — `DrawQueueEn` Elastic Draw Buffer):** Implemented `g6lc_apu_drawq.sv` (`42,153` cells, `0` latches) on the `cmdexec→rast` seam (`tb_apu_cfg_throughput` `172/172` PASS, 24 `tb_g6lc_apu_vgsys` sessions bit-exact, `dq_occ` engagement confirmed); cycle-neutral on pixel-bounded sessions so kept **opt-in (`DrawQueueEn=0`)** on `Perf`/`Ultra`/`Max`.
- **Wave 40 (Cut 2A — `W_PRE→W_EX` Zero-Bubble ALU Bypass `3 → 2 cy/inst` + `W_WB2→W_F0` Fold):** Under `WavePipeEn=1`, `f_pre_bypass(opc)` skips no-op `W_PRE` straight to `W_EX` across all 5 entry sites and folds `W_WB2→W_F0`: `tb_g6lc_apu_shwave` (1,005 cases / `222,498` checks, `0` ULP2 diffs) **`WavePipeEn=0` `6,840,394` (EXACT)**, **`WavePipeEn=1` `6,650,917 → 6,507,521` (`−143,396` / `−2.16%`; `−4.87%` vs legacy)**; `Perf`/`Ultra`/`Max` sys lint `RC=0`, `0` latches.
- **Wave 41 (Final Calibration):** `ApuVenusPerf` **`3.78 FPS` (`5.81×`)**, `ApuVenusUltra` **`5.59 FPS` (`8.58×`)**, **`ApuVenusMax` `8.79 FPS` (`13.49×` / `~18.0×` per pixel)**.

## Waves 42–45: Non-Defer NR `1/wsum`, `S_F_LE0` `ik0` Pre-Launch Fusion, & `PixBeMode` Dead-Strip
- **Wave 42 (Cut 1.2A — Non-Defer Residual-NR `1/wsum`):** Gating 3-step residual NR `1/wsum` on `!nr_defer_w` in `g6lc_apu_rast.sv` preserves overlapped `rdiv_q` DIV on defer-eligible fragments while accelerating hard-stalling non-defer fragments (`interp −1,521` cy, `4p TB0 −946` cy, `70,816`–`70,817` bit-exact checks, `+2,139` cells, `0` latches).
- **Wave 43 (Cut 1.2B — `S_F_LE0` `ik0` Pre-Launch Fusion):** Pre-issuing `CVT(e0)` on `S_SCAN` / `S_F_LNEXT` entry into `S_F_LE0` (`ik_q <= 1`) eliminates 1 full cycle on every covered fragment at **`+574` cells (`+0.11%`, `0` latches)**: `interp` **`816,883 → 767,683` (`−49,200` / `−6.02%`)**, `1p` fast **`1,616,497` (`−2.95%`)**, **`4p TB0` `896,976` (`−2.94%`, `< 900K` cycles = `3.492×` vs legacy!)**, **`4p TB1` `995,231` (`−2.66%`, `< 1M` cycles!)**, `8p8` **`896,980`**.
- **Wave 44 (Cut 1.1b — `PixBeMode` Front-End Dead-Strip):** `pb_fe_st_w` remaps 27 unreachable `S_GA_*`/`S_VS_*`/`S_VT_*`/`S_TESS_*`/`S_GS_*` states in `st_eff` (`−156` cells/pipe, `0` latches, 100% cycle- and bit-exact), proving remaining front-end area is shared with pixel infrastructure.
- **Wave 45 (Final Calibration):** `ApuVenusPerf` **`3.82 FPS` (`5.86×`)**, `ApuVenusUltra` **`5.66 FPS` (`8.68×`)**, **`ApuVenusMax` `8.92 FPS` (`13.69×` / `~18.3×` per pixel)**.

## Waves 46–50: Drain/ROP Decoupling, `DepthPipeEn`, ext-DMA Model & `TileFineEn`
- **Wave 46 (Double-buffered `OFF_FSO` + decoupled drain lifetime):** `g6lc_apu_rast` tracks the draining batch in `drain_v/bank/cnt/layer_q` independently of `pend_*`, so frag production overlaps the read/write drain; `i_drain.count_i` must sample combinational `dnf_q` on the handoff edge. Bank-reuse guard holds `S_F_W0`/`S_FLUSH` while the drain reads `wr_bank_q`.
- **Wave 47 (Generalized `g6lc_apu_rop_pipe` MRT/Early-Z + `g6lc_apu_xy_scoreboard`):** `ca_valid_i`/`att_o` iterate enabled attachments ascending for multi-target opaque batches; reusable `(x,y)` occupancy CAM feeds the drain-vs-frag hazard seam. Both default off, `0` latches.
- **Wave 48 (`DepthPipeEn` early-Z prefetch):** `g6lc_apu_depth_pipe` arms at `S_F_LE0`/`ik_q>=1` under `da_valid && !fs_late && depth_test && !depth_bias && !msaa && wq_empty && !xy_hazard` and `S_DZ_RD` consumes the prefetched hit. Correct but rarely engaged in shipped benches (`dpipe=0` on the depth-less streaming draw); 4-pipe corpus `793,735 → 793,495` cy. Default `0`.
- **Wave 49 (`apu_fps_model.py --ext-dma-channels`):** Caps external-DRAM-bound `clear`/`rop`/`vtx_fetch` terms at `min(mem_channels, ext_dma)`; `ext_dma={n}` (default `1`, choices `1/2/4`). `--ext-dma-channels 4`: `max` `231.0M→227.3M` cy (`4.33→4.40 FPS`), `ultra` `288.6M→286.2M` (`3.46→3.49 FPS`).
- **Wave 50 (`TileFineEn` 8x8 fine tiles + `S_FLUSH`/`S_VS_ISS` handshake commit fix):** `TS=3`/`TILE_PX=8` for `PipeCount>=4` keeps all 8 pipes busy on small frames — `active=8`, 32/64/128-wide draw cycles `3,041/4,949/8,765` vs 4-pipe `4,681/8,497/16,129` (**−35/−42/−46%**). Decoupling wave presentation (`!shv_q && <gate>`) from commit (`shv_q && sh_work_ready_i`) in `S_FLUSH` and `S_VS_ISS` eliminated stranded-handshake phantom re-dispatches under 8-pipe drain pressure (`97/97` corpus PASS, `533,042` cy, `case2_cycles` `3,622→2,053`).
- **Waves 51–54 (`RopBlendEn`, `TileBufEn+TileFineEn`, `BatPipeEn`, `TileRcacheEn`, `ExtDmaChannels`):**
  - `RopBlendEn` (`g6lc_apu_rop_blend` + attachment-tagged `u_xy_wr_sb`) adds two-phase UNORM8 blend RMW to `g6lc_apu_rop_pipe`, cutting corpus `merge` cycles `295,438 → 135,230` (`−54.2%`) and accelerating `64x32` overlapped alpha-blending `35,071 → 8,596` cy (`4.08×` with `TileRcacheEn`).
  - `TileFineEn` now coexists with `TileBufEn` (`8p` corpus `533,042 → 496,223` cy).
  - `BatPipeEn` toggles `i_geom_fe`'s `vso_q` between `OFF_VSO` and unused `OFF_FSI` with 2-deep per-consumer batch-header FIFOs (`bfq`), eliminating all `51,794` consumer / `7,404` producer `S_BATSYNC` stall cycles on the 3-batch `+scale_batches=1 +vscost=4` draw (`57,192 → 53,335` cy).
  - `TileRcacheEn` (`g6lc_apu_tile_rcache`, 16×64b coherent per-pipe beat cache with registered pending-snoop suppression) + `PrimEarlyEn` reduce the 8-pipe 97-case corpus to **`461,819` cycles (`−47.7%` vs 4p pre-streaming baseline, `70,817` checks, `0` latches)** and cut `64x32` Early-Z draw cycles `15,811 → 13,471` (`−14.8%`, `rcache_hits=1,944`). `g6lc_apu_sys_mc` (`ExtDmaChannels` `1/2/4`) exposes multi-channel AXI4 DMA above `g6lc_apu_vgsys`.
- **Wave 55 (Cross-wave audit hardening):** Fixed `u_xy_sb` 1:1 push/pop credit conservation under `RopBlendEn` (`!drain_dst_req` + `drain_done |-> xy_sb_empty_w` SVA), keyed `u_xy_wr_sb` on 8-byte beat X-pairs (`{dpx_w[15:1], 1'b0}`) with immediate coherent `u_tile_rcache` hit bypass in `DstWait`, skipped `DstRead` when `cwe_disable`/`mask==0`, hardened `QuadPipeEn`/`InterpAheadEn` primitive-boundary resets (`ahead_valid_q` + SVAs), eliminated multi-batch peer FS-fault deadlocks in `g6lc_apu_rast_cluster` via `seen_q` (`+scale_batches=1 +scale_fault=1` verified), and gated `la_fe_v_q` on `!la_restart` in `g6lc_apu_shwave`. Full 97-case suite also verified with `VtxCacheEntries=64` + `TessGsEn=1` (`70,828` checks PASS).
- **Wave 56 (`sv-timing` `delay-v51` `r7` FO4 reduction across Venus APU + DisplayPort 1.4 SST):** Cut worst structural FO4 **`34,640.19 -> 86.66` R2R (`-99.75%` / `400×`, `1.15 -> 461.59 MHz`)** and worst stitch **`34,685.69 -> 335.40` (`103×`)** across all 82 Venus + DisplayPort files (`0` skipped): `vnfront` `34,640 -> 45.70`, `apmem` `1,464 -> 45.16`, `xfer` `204 -> 43.10 R2R`, `shwave` `129.16 -> 86.66 R2R`, `rast` `120.50 -> 80.00` (`-96` MSAA 32×32 Muls/pipe = `-768` Muls on `Max`), `alu64` `70.80 -> 21.54`, `rop_blend` `55.22 -> 12.80 R2R` (2-stage `Blend0/Blend1`, severing the `230 FO4` `rast` stitch), `depth_pipe` `29.70 -> 9.50`, `dp_8b10b` **`35.21 -> 6.50` (CLOSED `<= 8.0`)**, `dp_scrambler` **`8.15 -> 7.65` (CLOSED `<= 8.0`)**, `dp_aux` `20.90 -> 11.25` (`tb_g6lc_dp_tx` `50/50` PASS, `tb_g6lc_apu_rast` `70,828` checks PASS, `opensbi-linux-boot.sh` PASS).
- **Wave 57 (`ALGORITHMS-EXPERTS` multi-strategy `r10` pass + `hyp_redesign_corev_apu_8fo4` adaptation):** Closed **23 modules R2R `<= 8.00 FO4`** (`21` Any-closed `<= 8.00`: newly closed `dp_display_top 6.50`, `dp_aux 7.90`, `vgtop 8.00`, `drawq 5.50/7.50`, `tdma 4.50/7.75`, `th 5.50`, `xbar 1.00`, `dp_attach 0.50`, `rop_pipe 7.50 R2R`), cut `mathelper` **`50.85 -> 18.57` (`-63.5%`)**, `dma_read` **`50.55 -> 31.50` (`-37.7%`)**, `rop_wc` **`36.80 -> 23.44` (`-36.3%`)**, `tile_buf` **`19.30 -> 10.00 R2R`**, `dp_link_train` `9.70 -> 8.80`, and staged all 102 Venus+DP files into `build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4` via `corev_apu/apu/tools/stage_hyp8_apu.py` (`ApuHyp8Venus` hartless preset + field-exact `vgsys` AXI channel bridge for `g6lc64_hyp8`, `_smt2`, and `_mc`).
- **Wave 58–59 (`r16` Compute/Transport/DisplayPort FO4 sweep across `corev_apu/{apu,dp}` + `hyp8` re-sync):** Raised global structural Fmax **`461.59 -> 883.98 MHz` (`+91.5%` / `1.92×`, worst path `86.66 -> 45.25 FO4`)**, strictly closed **49/83 modules R2R `<= 8.00 FO4`** (`46/83` Any-closed `<= 8.00`, including **6/6 DisplayPort modules**: `dp_stream` `22.30 -> 7.50`, `dp_link_train` `8.80 -> 6.50`, plus `apmem_cluster` `11.30 -> 8.00`, `depth_pipe` `9.50 -> 6.50`, `gs_asm` `10.00 -> 7.50`, `shcluster` `10.00 -> 7.50`, and `tile_rcache` `6.90 R2R`), eliminated **all combinational multipliers** in `g6lc_apu_rast` (`80.00 -> 38.00 FO4`, `-52.5%`, `1,052.6 MHz`, `97/97` cases `70,816` checks PASS), cut `g6lc_apu_shwave` `93.83/86.66 -> 45.25 FO4` (`1,005/1,005` cases `222,498` checks PASS), `apmem` `45.16 -> 26.00` (`-42.4%`), `cmdexec` `53.20 -> 38.30`, `vnpump` `46.80 -> 35.40`, `vgctl` `47.00 -> 35.50`, `vnfront` `45.70 -> 38.75`, `vndec` `38.65 -> 32.74`, `vnrep` `42.80 -> 35.94`, `axi4_lite` `40.90 -> 16.95`, `tex_unit` `33.27 -> 12.85`, fixed the upper-nibble `MulRadixBits` truncation in `g6lc_apu_xfer` (`36 -> 18` failing paths), and re-synchronized all 102 files into `hyp_redesign_corev_apu_8fo4`.

## Primitive credits and spatial scaling (post-Wave 45)

`APU_RAST_SCALE=1` sweeps 1/2/4/8 pipes at widths 32/64/128 and height 32.
Each build runs three fresh simulations; `+scale_width=64` selects one
case directly. Each case clears, checks full-beat counts and all pixels,
then checks a flat-red covering draw, occlusion and active interpolators.
`SCALE_PIPE` reports engine-local scan/interpolation/merge cycles and
memory, primitive and barrier waits. Wait counts include clear and draw;
they overlap the class counters. `SCALE` separates clear and draw wall time.
The shader and memory stubs do not model desktop execution.

For a queue A/B use `-GGeomFeEn=1 -GRastPipes=4 -GMpPorts=4` with
`-GPrimFifoDepth=2 -GPrimEarlyEn=1` through `APU_RAST_GFLAGS` in normal
mode. Compare with early delivery off. Presets retain depth four and
atomic delivery. Deeper FIFOs multiply descriptor storage and clip-valid
reduction cost. Early credits add a pop-to-ready path and a per-owner
acknowledgement bit; check timing and backpressure before promotion.

For a matched streaming sweep compare `APU_RAST_SCALE=1` with and without
`APU_RAST_STREAM=1`. For individual builds use `-GQuadPipeEn=1`,
`-GInterpAheadEn=1` (requires the queue and four-lane `InterpPipeEn`),
and `-GRopPipeEn=1` (requires `RopFastEn` and `RopWcEn`). All default off.
`STREAM_PIPE` counts consumed buffered quads, next-lane cast groups,
accepted opaque writes and concurrent drain/interpolation cycles. The
last counter includes drain stalls. A zero `merge` class on opaque draws
means the main FSM no longer executes those states, not free writeback.
Use wall cycles, not the sum of concurrent counters, for speedup.
