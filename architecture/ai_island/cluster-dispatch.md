# Cluster dispatch and scaling — `cluster_dispatch` / `cluster_set` / `cluster_tile`

How one island job fans out to N engines (or N tile lanes) and how the results join
back. Three modules cover three different replication granularities.

## 1. `g6lc_ai_cluster_dispatch` — N GEMM engines behind one job (V3/V4)

**One job `C[m][n] = A[m][k]·B[n][k]ᵀ` is split along N.** Cluster `c` takes the
column slice `[c·ns, min((c+1)·ns, n))` where `ns = ceil(n/Clusters)` rounded up to a
multiple of `SliceAlign` (16, keeps every slice's C rows beat-aligned for the wide
store). Each engine keeps the **single-engine contract** (`g6lc_ai_gemm_seq` with
`ldc_i`):

- reads the **same A rows** (A is shared, not replicated),
- its **own B rows** (`ptr_b + c·ns·ldb_bytes`),
- writes **its own C columns** (`ptr_c + c·ns·4`, row pitch `ldc = n`).

**Nothing about the descriptor changes** — the split is internal. Slices that come
out empty (`n < Clusters·SliceAlign`) idle and complete at once.

**Join:** the N AXI masters merge through `axi_mux` with **cluster-prefixed IDs** so
responses route back by construction (no ID aliasing). `done_o` = AND of engines
(one pulse when the last finishes), `err_o` = OR, PMU `cycles` = slowest engine,
`beats` = sum. Residency inputs **fan out** — each engine keys its own slice, so a
resident panel is resident *per cluster* (the B directory is per-engine, not shared).

**Scaling honesty (load-bearing):** `Clusters` engines multiply MAC/cycle by
`Clusters`, but **the shared port does not widen**. A V3/V4 point is MAC-bound only
where the port already feeds one engine (prefill); **decode stays bytes-bound**
(`scaling-100tops.md` §5). Replication buys compute, not bandwidth.

Params: `Clusters, AddrWidth, DataWidth, IdWidth, MaxDim, MaxM/N/K (per-cluster),
PeLanes, OutCols, DotPipeFloat/DotPipeInt, MaxAROut, NrChannels, ChanShift,
ReuseBEn/ReuseBSlots/ReuseAEn, MaxElementBytes, SliceAlign`, plus explicit channel
types (`eng_*_chan_t`, `mst_*_chan_t` — r11: no `type()` because Verilator's
typedef-of-member-select on a parameter type is an internal error).

## 2. `g6lc_ai_cluster_set` — N copies of one cluster (throughput SKU)

The coarser replication for `AiIslandThroughputSku`/`V3`/`V4`: `CLUSTERS` independent
lanes each running the same fixed tile. `Clusters=1` has **no mux** in front of the
lane.

- Shared **INT8/INT4 signed 8×8 dot2** (`p0_s`,`p1_s`,`sum_s`) — INT4 nibbles are
  sign-extended by the caller; `fmt_ok_int = fmt_i ≤ 1 && DTYPE_MASK[fmt_i]`.
- `cluster_i[7:0]` selects the lane; out-of-range → `ST_BAD_FMT`-class refusal.
- **FP is simulation-only:** `g6lc_ai_fp_dot` (`real` arithmetic) instantiates only
  behind `FP_REAL_MODEL=1` under `pragma translate_off`. A mask bit naming a float
  format is *not* this module — structured 2:4 refused in both modes.
- Outputs `c_o[31:0]`, `status_o`, `done_o`, `wrote_o` per lane into `c_lane[]`.

This is the **reference/tile model** for the multi-cluster SKU — not the timed
`gemm_seq` path. `island_top` stays the single-engine elaboration and rejects `N>1`
for the live latency SKU.

## 3. `g6lc_ai_cluster_tile` — fixed-width strip engine (non-default cluster)

The elaborated multiplier-count engine for throughput SKUs:

- `LANES = AI_THROUGHPUT_LANES` — the *elaborated* integer multiplier count (the
  4096/8192 TOPS sketches are **not** this many physical MACs).
- `a_mem/b_mem/c_mem [CLUSTERS][MAX_DIM][MAX_DIM]` — small per-cluster tile memories.
- K walks in **strips of LANES**; the strip sum is **registered** before the next
  strip (`acc_q`), so the reduction is pipelined across K.
- 2-state-ish FSM `{S_IDLE, S_MAC, S_DONE}` + load/addr decode.
- `fmt_granted = fmt_i != SP24 && DTYPE_MASK[fmt_i] && (FP_REAL_MODEL || fmt_i ≤ 1)`
  — float refused unless the sim model, 2:4 always refused.
- `DTYPE_MASK = AiIslandFastDtypeMask` — every ISA code except structured 2:4.

## 4. How the three relate to the SKU ladder

| SKU | Engine | Replication |
|---|---|---|
| `AiIslandLatencyDefault` (live) | `gemm_seq` `PeLanes=512` | `Clusters=1`, `OutCols=1` |
| `AiIslandV2ColumnArray` | `gemm_seq` `PeLanes=512, OutCols=8` | 1 cluster, 8× column dots = 4096 MAC/cyc |
| `AiIslandV3Quad`/`V4Octo`/`ThroughputSku` | `cluster_dispatch` N×`gemm_seq` **and/or** `cluster_set`/`cluster_tile` lanes | `Clusters=4/8` |
| `AiIslandLatencySkuTarget` | `cluster_tile` `LANES` | `MacsPerCycle=8192` target |

`cluster_dispatch` is the *job-level* N-way split (real descriptors, real AXI);
`cluster_set`/`cluster_tile` are the *lane-level* models for the throughput SKU's
elaborated multiplier count. The live `g6lc64` plane uses none of the N>1 paths —
`island_top` elaborates `Clusters=1`.

## 5. FO4 / timing provenance

- `cluster_dispatch` — `hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)`.
- `cluster_set`/`cluster_tile` — `FO4-optimized` (Rank-0 A135/A140, H-PT1/H-PT2/H-RL3).

Both carry `// order expect:` OpenSTA seeds where reworked. These are structural
estimates, not STA closure — see `state-and-verification.md`.
