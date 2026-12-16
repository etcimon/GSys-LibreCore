# Configuration surface and gates — hyp8 island

Two config packages govern the island, on two different planes:

- **`ai_cfg_t`** (`core/include/config_pkg.sv:154-206`) — the *core-attached* plane:
  policy/VA-turbo/DMA gates, format grants, T0 tile sizing, queue count. Lives inside
  `cva6_cfg_t.AiCfg`, checked by `check_cfg` asserts (~`:1576-1660`).
- **`ai_island_cfg_t`** (`corev_apu/include/g6lc_ai_island_cfg_pkg.sv`) — the *uncore*
  island plane: cluster count, MAC/cycle, SRAM, NoC width, DRAM class, per-SKU DRAM
  timing. Island knobs deliberately do **not** live in `g6lc_cfg_t` — see
  `architecture/ai-matrix/scaling-100tops.md` §8 and the pkg header comment.

## 1. `ai_cfg_t` fields

### Enable / policy chain (bits 0–13)

| Field | Role |
|---|---|
| `MatrixEn` | master: custom-2 opcode + AI CSRs + island instantiation |
| `AccelEn` | seam-D accelerator port; 0 ⇒ seam-B CVXIF plane |
| `TileLdEn` | native `ai.ldt`/`ai.stt` tile load/store — requires `AccelEn` (seam-D port), not `MatrixEn` |
| `RequantEn` | funct3=100 requantise/activate group |
| `SparseEn` | funct3=110 gather/expert-select group |
| `UmodeEn` | allow U-mode issue (`aiperm[0]` reset value) |
| `PolicyCodecEn` | L1 codec (features→code→steering tuple) |
| `PolicyBenefitEn` | benefit application of decoded policy |
| `PolicySubcodeEn` | L2 sub-code evaluator |
| `PolicySubcodeCacheEn` | sub-code result cache |
| `VaTurboEn` | V/A-Turbo recipe plane — **the only flag that may change arithmetic**; gated separately so steering can never reach it |
| `IslandFpEn` | island floating-point plane |
| `DmaInvalEn` | island-DMA write coherence through the eWT CMO writer port |

### Format / sizing

| Field | Role |
|---|---|
| `Int4En` / `Sparse24En` | grant gates for `ew=01` / `sp24` |
| `FormatMask` | bitmap of granted `AiFmt*` positions; bit0 (INT8) **mandatory** whenever `MatrixEn` — it is the format the golden/requant rule/tests are written in. Published at `CAP_OFF_DTYPE_MASK`. |
| `TileM/N/K` | native T0 tile dims (power of two, asserted) |
| `TileCount`, `AccBanks`, `AccDepth` | tile regs / accumulator banks (≥ `NrHarts` under SMT) / accumulators per bank |
| `Queues`, `QueueDepth` | T2 rings (`0` disables T2) / entries per ring (power of two) |
| `QosClasses` | scheduling priority classes (1 = plain round-robin) |

## 2. The dependency chain (enforced by `check_cfg`)

Each entry reads **flag requires prerequisite** — the assert fires when the flag
is set without its prerequisite (`config_pkg.sv:1578-1675`):

```
PolicyCodecEn        requires  MatrixEn && Queues>0
PolicyBenefitEn      requires  PolicyCodecEn
PolicySubcodeEn      requires  PolicyBenefitEn
PolicySubcodeCacheEn requires  PolicySubcodeEn
VaTurboEn            requires  PolicySubcodeEn && IslandFpEn
IslandFpEn           requires  MatrixEn && Queues>0
DmaInvalEn           requires  MatrixEn && Queues>0   (+ L2CmoEn if L2En)
TileLdEn             requires  AccelEn                (seam-D port, NOT MatrixEn)
RequantEn|SparseEn|
  UmodeEn            require   MatrixEn               (funct3 100/110 groups)
Queues>0             requires  MatrixEn
Int4En|Sparse24En    require   MatrixEn
```

Matrix-plane exclusivity and sizing:

- `MatrixEn && AccelEn && CvxifEn` illegal; `MatrixEn && !AccelEn` requires
  `CvxifEn || Queues>0`; `MatrixEn && CvxifEn` requires `AccelEn`.
- `FormatMask` must grant `AI_FMT_INT` whenever `MatrixEn`; the `AI_FMT_INT4` and
  `AI_FMT_SP24` bits must equal `Int4En`/`Sparse24En`; no bits above
  `AI_FMT_WIDTH`; `!MatrixEn ⇒ FormatMask==0`.
- Granting any float format (`FP16/BF16/FP32/FP8_E4M3/FP8_E5M2`) requires `RVF`;
  `AI_FMT_FP32` additionally requires `RVD` (`:1641-1650`).
- `TileM/N/K` nonzero powers of two; `TileCount`,`AccDepth` nonzero;
  `AccBanks ≥ NrHarts`; `QueueDepth` power of two (and nonzero iff `Queues>0`);
  `QosClasses` nonzero iff `Queues>0`.

**The chain is the compartmentalization contract**: steering (`Policy*`) can never
reach arithmetic (`VaTurboEn`) without explicitly opting through `IslandFpEn`; and
`VaTurboEn` is the *only* flag that can change results, so it can never be enabled
by accident via a steering bit. Note the two roots: `IslandFpEn` and `DmaInvalEn`
hang directly off `MatrixEn+Queues`, *not* off the policy chain — the live
`AiCfgIsland` turns on `IslandFpEn`+`DmaInvalEn` while leaving every `Policy*` and
`VaTurboEn` bit clear.

## 3. Presets (`ai_cfg_t` localparams)

| Preset | MatrixEn | Policy chain | VaTurbo | IslandFp | DmaInval | Queues | Use |
|---|---|---|---|---|---|---|---|
| `AiCfgOff` | 0 | — | — | — | — | 0 | every package that doesn't implement AI |
| `AiCfgVaTurboTest` | 1 | Codec→Benefit→Subcode (Cache=0) | **1** | 1 | 0 | 1×4 | directed exact-reuse test; small tile (8³), `FormatMask=INT8` |
| `AiCfgIslandFpTest` | 1 | all 0 | 0 | 1 | 0 | 1×4 | island-only FP-datapath gate, policy blocks off |
| `AiCfgIsland` | 1 | all 0 | 0 | 1 | 1 | 2×64 | **shipped g6lc64_ai plane** — FP island, INT8 T0, 2 rings, 2 QoS classes |
| `AiCfgIslandInt` | 1 | all 0 | 0 | **0** | 1 | 2×64 | same plane, integer strip only (cores without FP) |
| `ai_cfg_overlay(rvf,rvd,force_int)` | — | — | — | — | — | — | build-time splice; returns `AiCfgIsland`/`AiCfgIslandInt` |

The live `g6lc64_hyp8_mc` / `g6lc64_ai` builds use `AiCfgIsland` (or the config
package's own `ai_cfg` equivalent): **all policy + VaTurbo flags are 0** — the
optimization plane is elaborated in RTL but *dormant* on the shipped config.
`AiCfgVaTurboTest` is the only preset that turns the whole chain on, and only for
directed reuse verification.

Two non-policy enables are easy to miss because the table's "Policy chain" column
is 0 for the island presets: **`AiCfgIsland`/`AiCfgIslandInt` set
`RequantEn=1, SparseEn=1, UmodeEn=1`** — the funct3=100 requant/activate group,
the funct3=110 gather/expert-select group, and U-mode issue are *live* on the
shipped plane (they hang off `MatrixEn`, not the policy chain). `AccelEn`,
`TileLdEn`, `Int4En`, `Sparse24En` stay 0. `AccBanks=0` is normalised to `NrHarts`
by `build_config`, and `ai_cfg_overlay` ignores its `rvf`/`rvd` args
(`_unused = rvf | rvd`) — the island FP plane does not depend on the core's
RVF/RVD.

## 4. `ai_island_cfg_t` — the uncore SKU struct

```systemverilog
typedef struct packed {
  int unsigned Clusters;         // replication unit (1 latency SKU)
  int unsigned MacsPerCycle;     // per-cluster dense INT8 MAC/cycle → gemm_seq PeLanes
  int unsigned ClockKhz;         // island clock (nameplate)
  int unsigned SramBytes;        // per-cluster staging + weight SRAM
  int unsigned AccTileM/N/K;     // island blocking T (not core tile)
  int unsigned NocWidth;         // bits
  int unsigned DramChannels;     // independent DRAM controllers (1,2,4,8)
  int unsigned DramChanShift;    // addr LSB of channel select (stripe)
  int unsigned DramGBps;         // nameplate aggregate (= chans × per-channel)
  int unsigned DramClass;        // 0=sim AXI, 1=DDR4, 2=LPDDR5 SKU
  int unsigned Queues;           // T2 rings visible to island
  int unsigned QueueDepth;
  int unsigned CommandDepth;     // cmd-fifo (0 on latency SKU)
  int unsigned WorkQuantumK;     // preemption boundary in k-steps
  int unsigned MaxAROut;         // GEMM multi-outstanding AR/AW (live=2)
  int unsigned DramCas/Trcd/Trp; // island-DMA page latency (0 = bypass)
  int unsigned ClustersEnabled;  // F8: enabled count (== Clusters until I2 gating)
} ai_island_cfg_t;
```

### SKU ladder (`g6lc_ai_island_cfg_pkg.sv`)

The scaling plan of record is `architecture/ai-matrix/scaling-100tops.md` §7/§11 —
balanced order: **memory before MACs**. Each step changes one axis of
`{bytes/cycle, columns/cycle, clusters, clock}`; the previous step's results must
stay bit-identical. All TOPS figures are **nameplates, not measurements**.

| SKU | Clusters | Macs/Cyc | Clock | NocWidth | DramClass | MaxAROut | Notes |
|---|---|---|---|---|---|---|---|
| `AiIslandLatencyDefault` | 1 | 512 (`AI_LIVE_MACS`) | 2 GHz | 64 | 0 (sim AXI) | live | **live I1**: 512-MAC INT8, 8 B/cyc port, 16 GB/s nameplate |
| `AiIslandDdr4TimingSim` | 1 | 512 | 1 GHz | 64 | 0 | DRAM | `DramCas/Trcd/Trp=14` DDR4 page cmds on sim AXI; `DramGBps=8` |
| `AiIslandDdr4Bringup` | 1 | 512 | 1 GHz | 64 | **1** | DRAM | LiteDRAM bringup target (not live) |
| `AiIslandDdr4x2Bringup` | 1 | 512 | 1 GHz | 64 | 1 | DRAM | 2×DDR4-2400×64 = 38 GB/s |
| `AiIslandDdr4x4Bringup` | 1 | 512 | 1 GHz | 64 | 1 | DRAM | `island_cfg_with_channels(Ddr4Bringup,4)` = 76 GB/s |
| `AiIslandDdr4x8Bringup` | 1 | 512 | 1 GHz | 64 | 1 | DRAM | `island_cfg_with_channels(Ddr4Bringup,8)` = 152 GB/s |
| `AiIslandThroughputSku` | 8 | 4096 | 1.5 GHz | 512 | 2 | DRAM | 98.3 TOPS sketch, class-2 nameplate |
| `AiIslandV1WidePort` | 1 | 512 | 2 GHz | **512** | 0 | live | 64 B/cyc channel → 2.048 TOPS, balance 8 MAC/B |
| `AiIslandV2ColumnArray` | 1 | **4096** (8×512) | 2 GHz | 512 | 0 | live | `OutCols=8` column array → 16.4 TOPS on same port |
| `AiIslandV3Quad` | 4 | 4096 | 1.5 GHz | 512 | 2 | DRAM | 49.2 TOPS |
| `AiIslandV4Octo` | 8 | 4096 | 1.5 GHz | 512 | 2 | DRAM | 98.3 TOPS (the §7 reference) |
| `AiIslandLatencySkuTarget` | 1 | **8192** | 1 GHz | 512 | 2 | DRAM | latency-SKU target; `AccTile=256` so 8192 stays illegal |

`MaxAROut` column: `live` = `AI_MAX_AR_OUT_LIVE`(2), `DRAM` =
`AI_MAX_AR_OUT_DRAM`(8). Every SKU shares `Queues=2`, `QueueDepth=64`,
`CommandDepth=0`, `WorkQuantumK=64`, `QosClasses=2`, `ClustersEnabled=Clusters`.
`AccTile`/`SramBytes` vary: `AI_PANEL`+5 MiB on live/V1/V2, `AI_PANEL`+4 MiB on
the Ddr4 bring-up set, `4096³`+2 MiB on `ThroughputSku`, `256³`+2 MiB on
`LatencySkuTarget`.

### Key derived constants

- `AI_LIVE_MACS` = 512 — elaborated INT8 MAC/cycle; `gemm_seq PeLanes` binds it.
  `VaTurboEn` does **not** multiply it (reuse adds no lanes).
- `AI_PANEL_M/N/K` = `1024/512/512` — the **bounding box** of the live panels,
  not three separate panels. VA residency keys are `(m,k)` for A and `(n,k)` for
  B, so the three output shapes `512×512`, `512×256`, `1024×128` do not alias;
  each panel's K is still ≤ 512. `MaxM/N/K` bind from `AccTile*` (= the box).
- `AI_MAX_AR_OUT_LIVE=2`, `AI_MAX_AR_OUT_DRAM=8`; `AI_DRAM_DDR4_CAS/TRCD/TRP_CY=14`
  (DDR4-2400 CL16 ≈ 14 cyc @1 GHz); `AI_DRAM_MAX_CHANNELS=8`;
  `AI_DRAM_CHAN_SHIFT_DEFAULT=6` (64-byte stripe); `AI_THROUGHPUT_LANES=8`.
- `ai_row_bytes`/`ai_elem_bytes`/`ai_elem_bytes_log2` — element-size helpers
  (INT4 packed 2/byte → half-byte handled by callers as a shift, **never** a
  runtime multiply/divide — see `cfg_pkg` comments re: divider cones).
- Flat-panel helpers: `ai_pitch_shift`, `ai_panel_fits`, `ai_row_bank_word`,
  `ai_row_beats_for_rem` — all shifts/masks, shared with the formal props
  `formal/g6lc_ai_gemm_flat_props.sv`.
- `dram_nameplate_gbps(noc_bits, clock_khz, nch, dram_class)` — nameplate
  projection (integer GB/s, **not** a measured PHY rate): class 0
  (`SIM_AXI`) = `noc_peak_gbps` = `width_bytes × clock_GHz`; class 1 (`DDR4`) =
  `nch × 19` (DDR4-2400×64 per channel); class 2 (`LPDDR5`) = the 400 constant.
- `sketch_milli_tops(c, fmt)` — the TOPS nameplate: `2·Clusters·MacsPerCycle·
  (ClockKhz/1000)/1000` milli-TOPS for INT8, scaled per element width
  (`sketch_milli_tops_scaled` adds mac_mul/mac_div projections; **PeLanes stays
  `MacsPerCycle`** — lane groups never add MAC/cycle, and `va_level` is only an
  error-budget index, not a peak multiplier).

### Legality — `island_cfg_legal(c)` (`cfg_pkg:1079-1120`)

Returns `bit`; every SKU literal is expected to pass. Rules, in order:

- `Clusters ∈ [1,8]` (nonzero, ≤8); `ClustersEnabled ≤ Clusters`.
- `MacsPerCycle`,`AccTileK` nonzero. **Column rule:** if `MacsPerCycle > AccTileK`
  then `MacsPerCycle % AccTileK == 0`, `cols = MacsPerCycle/AccTileK ≤ 16`, and
  `cols` is a power of two. (512-on-512 = single dot; 4096-on-512 = 8 columns;
  8192-on-256 = 32 columns → **illegal**, which is why `LatencySkuTarget` cannot
  elaborate as drawn.)
- `MaxAROut ∈ [1, AI_MAX_AR_OUT_DRAM=8]`.
- `CommandDepth ≤ 65535`; if nonzero, requires `Queues>0`, `Queues≤256`, and the
  queue window must not reach `REG_OFF_REUSE_EPOCH`.
- `DramCas/Trcd/Trp`: all-zero **or** all-nonzero together; each ≤255; a nonzero
  `DramCas` requires `MaxAROut ≥ AI_MAX_AR_OUT_LIVE` (DRAM page latency needs
  outstanding ARs).
- `DramClass ≤ AI_DRAM_LPDDR5` (2).
- `DramGBps` must equal `dram_nameplate_gbps(NocWidth, ClockKhz, DramChannels,
  DramClass)` for every class; class-2 additionally may not reuse the class-0
  NoC number.
- `dram_channels_ok(DramChannels)`: `∈[1,8]` **and** power of two.
- `DramChanShift ∈ [3,16]`.

### PE-array geometry — derived, not a struct field

`MacsPerCycle = OutCols × AccTileK` is a *derivation*, kept out of the struct so
every literal and every field-name reader stays unchanged:

- `island_cfg_out_cols(c)` (`:1066`): `0` if `AccTileK==0`; `1` if
  `MacsPerCycle ≤ AccTileK` (one dot walking K in `PeLanes` steps); else
  `MacsPerCycle / AccTileK`.
- `island_cfg_pe_lanes(c)` (`:1075`): `MacsPerCycle` when `≤ AccTileK`, else
  `AccTileK` — the K-lane count of one dot.

`OutCols` is **not** a config field: the live SKU is the single-dot engine
(`OutCols=1`); V2–V4 use 8.

### Port / promotion helpers (not in `island_cfg_legal`)

- `port_width_ok(bits)`: power of two ∈ `[64,4096]`.
- `carried_bytes_per_cycle(island,fabric)` = `min(island,fabric)/8` — a wider
  island DMA on a narrower fabric carries the fabric width.
- `macs_may_rise(bytes/cyc)`: `> 8` — the live MAC count may rise only after the
  carried port exceeds 8 B/cycle.
- `port_promoted(island,fabric)`: both widths `port_width_ok` **and**
  `macs_may_rise(carried)`. This — not `island_cfg_legal` — is what gates a MAC
  count above `AI_LIVE_MACS`.
- `island_cfg_with_channels(cfg,nch)` — derives the `Ddr4x4/x8Bringup` SKUs by
  rescaling `DramChannels`/`DramGBps` from `Ddr4Bringup`.

## 5. What each preset elaborates (the dormant-vs-live map)

| Compartment | RTL module | `AiCfgVaTurboTest` | `AiCfgIsland` (live) |
|---|---|---|---|
| Policy codec (L1) | `policy_codec`+`policy_steer`+`policy_topology`+`policy_publish` | **on** | off |
| Sub-code evaluator (L2) | `policy_subcode` | on (cache off) | off |
| VA-turbo recipe plane | `va_turbo_*` | on | off |
| Operand residency reuse | `gemm_seq reuse_a/b` | on (via `reuse_*` flags) | off |
| FP datapath | `pe_dot_float`/`fp_*` | on | on (`IslandFpEn`) |
| DMA coherence | `inval_queue`→CMO | off | on (`DmaInvalEn`) |
| GEMM sequencer | `gemm_seq`+decomp | on | on |
| Cluster dispatch | `cluster_dispatch`/`set`/`tile` | on | on |

**Net:** on the shipped plane the island is a correct, coherent, telemetry-emitting
dense GEMM engine; every *optimization* compartment is present but gated off.
The completion path is to enable the chain compartment-by-compartment behind the
existing asserts — never by loosening a gate.
