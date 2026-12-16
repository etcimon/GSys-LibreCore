# GEMM sequencer — `g6lc_ai_gemm_seq` (the compute engine)

The T2 job engine: one descriptor → one `C = A·B` over the shared operand banks,
issuing multi-outstanding AXI reads, running `PeLanes` parallel dot products per
cycle, and trail-storing C rows during the MAC. This is the *only* module whose
datapath the policy plane may steer — everything else observes or feeds it.

Params (`:51-85`): `PeLanes` (= `MacsPerCycle`, power of two, ≥ bytes/beat),
`OutCols` (V2 column array — `OutCols` dot units share one A word, each reads its
own B row → `OutCols×PeLanes` MAC/cycle; B banked by column group `j%OutCols`),
`MaxAROut` (multi-outstanding AR/AW, live=2, `ar_max_i` can only lower it),
`NrChannels`/`ChanShift` (DRAM stripe), `ReuseBEn`/`ReuseBSlots=2`/`ReuseAEn`,
`MaxElementBytes`, `AxiCuts`, `DotPipe*`, `DataWidth`.

## 1. Job FSM (9 states, `:1022-1031`)

```
ST_IDLE → ST_CHK → ST_LA → ST_LB → ST_MAC → ST_STC → ST_DONE
              ↘ ST_LC (accumulate: load existing C tile first) ↗
ST_PREP — residency facts, parallel with descriptor capture
```

- **ST_CHK** — validate the job (dims, grants, residency decision).
- **ST_LA / ST_LB** — stream A/B tiles into the operand banks (see §3).
- **ST_MAC** — `PeLanes` products/cycle via `g6lc_ai_pe_dot`; INT4 `mac_step=2·PeLanes`,
  else `PeLanes/elem_bytes`; reduction ends when `mac_step ≥ k`.
- **ST_STC** — trail-store completed C rows *during* MAC (`stc_i < mac_i`) so C AW/W
  rides free AXI cycles; drain the tail after the last MAC row.
- **ST_LC** — accumulate mode (`flags.accmode==01`): seed each `C[i][j]` reduction
  from the stored C word before MAC. Executable only when `CAP_ACCMODE` bit0 set.
- **ST_PREP** — compute residency facts in parallel with descriptor capture (r40
  fact-ownership decomposition).

## 2. Multi-outstanding AR — the prefetch depth consumer

`ar_max_eff = (ar_max_i != 0 && ar_max_i <= MaxAROut) ? ar_max_i : MaxAROut`
(`:990`). `ar_max_i` is the **dynamic AR cap fed by `policy_decode.prefetch_depth`**
— the one decoded field that *does* reach the datapath when wired. `ar_max_i=0`
falls back to the parameter. Inflight counter `ar_cnt` tracks `0..MaxAROut`;
`ar_slot_q[MaxAROut]` holds per-outstanding `{row,col,ntake}` cursors; `ar_hold_slot_q`
tracks the held burst under `SplitArId`.

`SplitArId = (NrChannels>1) && (PeLanes >= BytesPerBeat)` — when true each DRAM
channel gets its own AR id (`ArIdBase`-relative `ar_slot_widx`); else a single id.

## 3. Flat-panel operand mapping (the K-box as a byte capacity)

The operand banks are **not** fixed `[LimM×LimK]`/`[LimN×LimK]` panels — they are
**flat byte-capacity banks** re-pitched per job:

```
pitch_sh_q = ai_pitch_shift(k_bytes, PeLanes)   // next_pow2(ceil(k_bytes/PeLanes)) bank words
row fits   = m * 2^pitch_sh_q <= OperandWordsA  // A: m rows
              n * 2^pitch_sh_q <= OperandWordsB  // B: n rows
```

`pitch = next_pow2(ceil(k_bytes / PeLanes))` bank words — the power-of-two pitch
keeps the row address a **shift** (no runtime multiplier/divider on the AR path;
the serial bit-scan was the r0 census floor, replaced by a balanced clz tree).

**Consequence:** the K box becomes a *byte capacity*, not a dimension. A `256×1024`
INT8 panel occupies the same bank as a `512×512` one and is **one job (one resident
key)** instead of two chained K-blocks. `OperandWordsA/B = Lim* × OperandKPerBank`
where `OperandKPerBank = ceil(MaxElementBytes·LimK / PeLanes)`.

Bank indexing: A row `i` at `pitch`, word `w` → bank word `i·pitch + w`; B identical
traversal with `j` as row index (k-major: reduction axis contiguous). `a_r_*`/`b_r_*`
are per-lane `{req,addr,data}` port arrays `[PeLanes]`/`[OutCols][PeLanes]`.

## 4. Residency — `reuse_a` / `reuse_b` (the VA-Turbo operand cache)

Two independent directories (`:1862-2085`), each a small associative CAM of resident
operand panels (full algorithmic + benchmark breakdown in
[`performance-algorithms.md`](performance-algorithms.md) §3):

- **B directory** (`ReuseBEn`, weights): `ReuseBSlots=2` bisects `OperandWordsBGrp` into
  two `SlotWordsB = OperandWordsBGrp / 2` halves (`slot_base_tab[s] = s * SlotWordsB`).
  A panel satisfying `small_c = ai_slot_small(n_grp_c, pitch_sh_c, SlotWordsB)` claims one
  half-slot (`big_q[cur_q] = 0`) so **two half-panels coexist across tokens without
  eviction** (note `OperandWordsB = LimN × ceil(MaxElementBytes·LimK / PeLanes)`: on the
  integer strip `MaxElementBytes=1` gives `SlotWordsB = 128 KiB` = `256×512` INT8; on the
  FP island `MaxElementBytes=4` gives `BankB = 1 MiB` and `SlotWordsB = 512 KiB`, so both
  `512×512` and `256×512` INT8 panels of a `d_model=768` layer satisfy `small_c`). A larger
  panel (`!small_c`) takes the whole bank (`b_base_q = 0, big_q[cur_q] = 1`) and evicts
  the companion slot. Key = `{ptr_b, n, k, ldb, numfmt, epoch}` (`m` intentionally omitted
  so weights survive `m` changes across prefill/decode).
- **A directory** (`ReuseAEn`, activations): single-slot CAM, key =
  `{ptr_a, m, k, lda, numfmt, epoch}` (`n` omitted so activation tiles survive across
  output-column panels).

A load is **skipped** (`ST_CHK → ST_MAC` on `A+B` hit; `ST_LA → ST_MAC` bypassing `ST_LB`
on `B`-only decode hit) only when `reuse_*_i && key match && safe`:
`safe = disjoint && !invalidated`. `valid_q[cur_q]` is cleared tentatively at `ST_IDLE &&
start_i` and only re-established at `ST_DONE` if `!invalidated_q && !err_q` (any AXI
`SLVERR` on `R` or C-store `B` drops residency). `g6lc_ai_gemm_span` (parallel
`g6lc_ai_mul_seq` products → span/end/compare) proves the A/B/C regions disjoint. On the
512-MAC Storamic-backed hyp8 build, `FLAG_REUSE_B` reduces `1×512×512` INT8 decode from
`133,478 → 1,882` cycles (**`70.92×`**) and dual-slot `2 × (1×256×512)` decode from
`133,836 → 2,228` cycles (**`60.07×`**).

On the live shipped package `reuse_*=0` and `VaTurboEn=0` — the directories elaborate but
never skip a load. `flags.reuse_a`/`reuse_b` (desc `bit23`/`bit15`) only take effect when
`VaTurboEn=1`.

## 5. Accumulate mode — `ST_LC` + dual accumulator banks

`acc_q[2][OutCols]`/`acc_d[2][OutCols]` — **two accumulator sets** (r22): consecutive
issue slots alternate `ph_q`, giving a 2-deep accumulation pipeline so the ST_LC
load and the MAC fold don't serialize. `sum_q`/`sum_d`/`sum_cv_*` are the column
valid/commit tracking; `s1_*`/`s2_*` are the r22 accumulate stages (aligned operands
registered inside the adders). `commit_cv_q[OutCols-1:0]` marks real columns vs.
padding in the `OutCols` array (V2 column groups may have `g < OutCols` real cols).

`accumulate_i` seeds each reduction from memory — the host K-split mechanism. Bit
identity with one long reduction holds when the K split is a multiple of the PE lane
count (the lane tree partitions each step).

## 6. C store — commit-watermarked trail + dual/wide

`stc_i_q/stc_j_q` trail cursor runs behind the **committed** C-bank watermark
`c_rows_done_q` / `c_cols_done_q` (never the raw issue cursor `i_q/j_q`, so in-flight
pipelined dot results cannot be read early):
- `trail_ready` (`:2409-2412`) fires either when a full row has committed
  (`stc_i_q < c_rows_done_q`) or — for even $n \ge \text{TrailMinCols}$ (`32`) — intra-row
  as soon as `TrailMinPairs` (`4` pairs = `8` outputs) commit ahead of `stc_j_q`. Wide
  decode rows (`1×512`) therefore stream their 256 C-store beats concurrently with ongoing
  MACs (`stc_cycles = 0`), whereas short rows ($n < 32$) wait for row completion to avoid
  extra `AW` handshakes.
- `DualCRead = PeLanes>=2` reads `C[j],C[j+1]` in one cycle (different banks since
  `j & (PeLanes-1)`); `WideCStore = DualCRead && StoreWordsMax>2 && PeLanes>=StoreWordsMax`
  packs an 8-byte pair per `W` beat. `g6lc_ai_gemm_store_plan` computes the C-store burst
  plan + DRAM stripe math (`2^(ChanShift−s) − ceil(offset/2^s)` beats).

## 7. Elaboration asserts (legality)

```
MaxAROut ∈ [1,8]                     // I3 bound
PeLanes ≥ DataWidth/8, PeLanes pow2   // flat pitch is a shift
OutCols pow2, ≤ PeLanes, ≤ LimN      // column array legality
NrChannels pow2
```

## 8. Measured FO4 state (sv-timing provenance)

`// order expect:` + OpenSTA seeds are **structural estimates, not STA closure**:

| Net | ready_fo4 | Note |
|---|---|---|
| `ar_hold_slot_q`, `ar_slot_q`, `epoch_q`, `invalidated_q`, `job_epoch_q`, `numfmt_q`, `pitch_sh_q` | 11.5–15.5 | registered control, clean |
| `pmu_reuse_b_hit_o` | 13.5 | telemetry |
| `pmu_reuse_a_hit_o` | 15.5 | telemetry |
| `reuse_a_skip_q` | 18.3 | residency decision (highest control cone) |

The engine's critical cones are the *registered* residency/AR bookkeeping — the MAC
datapath itself is the `pe_dot`/`pe_dot_pipe`/`fp_*` leaf (see `pe-datapath.md`),
decomposed out of `gemm_seq` in the r31–r41 rework so each leaf carries its own FO4
budget.

## 9. Hyp decomposition leaves

The r31–r41 timing rework split the sequencer's cones into standalone modules
(shared pure functions live in `g6lc_ai_island_cfg_pkg` so formal props and RTL agree):

| Leaf | Role |
|---|---|
| `g6lc_ai_gemm_arplan` | 3-stage AR burst planner (S1 cursors → S2 `beats_for_rem`/cap → S3 elems/row_last/cursor), depth-2 candidate FIFO per operand — removes the precompute cone from single-cycle AR issue |
| `g6lc_ai_gemm_span` | parallel `g6lc_ai_mul_seq` products → span/end/compare for A/B/C disjointness (residency safety oracle) |
| `g6lc_ai_gemm_store_plan` | C-store burst planner; DRAM stripe-beats formula |
| `g6lc_ai_mul_seq` | shared parallel multiplier leaf (span arithmetic) |
| `g6lc_ai_gemm_fp32_add_p3` | r127 float accumulate (align_q + add), qualification-gated |

## 10. Open consumer seams

| Decoded field | Reaches datapath? | State |
|---|---|---|
| `policy.prefetch_depth` → `ar_max_i` | **yes, when wired** | `island_top` hardwires `IslandCfg.MaxAROut` — never reaches `ar_max_i` |
| `reuse_a/b` + epoch | yes (desc flags) | gated by `VaTurboEn=0` on live |
| `topology_o`/`subcode_o` → `slice_cols` | no | unconnected |
| `policy_t.tile_*`/`dataflow` | no | PMU-only |
| `accumulate_i` | yes | live (host K-split) |

The engine is **complete and correct**; the steering inputs are the open seam.
