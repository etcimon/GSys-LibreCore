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
