# L1 policy codec — `policy_codec` / `policy_steer` / `policy_topology` / `policy_publish`

The first layer of the workload-adaptive plane: a **frozen-codebook classifier** that
maps one job's matricial metadata to a 3-bit policy code, holds it across a batch by
hysteresis, decodes it combinationally into a steering tuple, speculates the next
job's prefetch, and publishes a PMU snapshot. It is a *codec of policy*, not a learned
profiler — every table is a constant `case`, there is no memory and no wide datapath.

Package: `include/g6lc_ai_policy_pkg.sv`. RTL: `g6lc_ai_policy_codec.sv` (3-stage FSM),
`g6lc_ai_policy_steer.sv` (r17 caller-split request owner), `g6lc_ai_policy_topology.sv`
(candidate prep), `g6lc_ai_policy_publish.sv` (PMU snapshot join).

## 1. The code space (`policy_code_t`, 3 bits)

```
POLICY_BULK=0  POLICY_WIDE=1  POLICY_TALL=2  POLICY_DECODE=3
POLICY_ATTENTION=4  POLICY_ROUTED=5  POLICY_SPARSE=6  POLICY_MOVEMENT=7
```

## 2. Features — `policy_features_t` (14 bits, combinational)

`g6lc_ai_policy_codec.sv:146-159` derives these per job:

| Field | Width | Derivation |
|---|---|---|
| `m`,`n`,`k` | `[1:0]` each | `policy_bucket(dim)`: ≤1→0, ≤8→1, ≤64→2, else 3 |
| `opcode` | `[2:0]` | descriptor op class (GEMM/ATTENTION/ROUTED/MOVEMENT) |
| `balance` | `[1:0]` | compute-vs-movement ratio, `3→1` clamped |
| `sparse` | 1 | `sample_valid_i && policy_sparse_residue(sample_i[63:0])` — 8-byte zero-count ≥6 (popcount-tree) |
| `continuous` | 1 | `!new_batch && {m,n,k} == state_q.shape` |
| `shape_valid` | 1 | `m,n,k != 0` |

`policy_features_t` **is** the feature hash — the codec's `signature` state holds the
committed job's features and compares for equality.

## 3. Encode — `policy_encode` (priority encoder, 1 cycle)

`pkg:1121-1132`. Order matters — first match wins:

```
!shape_valid || opcode>=4        → MOVEMENT
opcode==1                        → ATTENTION
opcode==2                        → ROUTED
m<=1 && n>=2 && k>=2             → DECODE        (skinny-M GEMV)
sparse && continuous && balance==2 && m>=2  → SPARSE
balance==0                       → MOVEMENT
n>m                              → WIDE
m>n                              → TALL
else                             → BULK
```

`policy_encode` is the codec's **encode stage**: O(1), one cycle, no state.

## 4. Hold & FO4 pipeline — hysteresis, signature-silence, and the r7/R5 window gate

In hyp8 (`149.7 → 36.90` structural FO4, r6 / r7-R5 / r26 / r38), `g6lc_ai_policy_codec`
decomposes the single-cycle spec-reference `state_d` (`corev_apu/ai_island/g6lc_ai_policy_codec.sv`)
into **three register-staged lifecycle families** (`sv-timing/ALGORITHMS-EXPERTS.md` **H-PT1**
& **H-PT4**):

1. **Stage `f1` (accept capture, `:212-231`):** captures `f1_features_q`, `f1_new_batch_q`,
   `f1_mispredict_q`, `f1_batch_last_q`, `f1_next_addr_valid_q`, `f1_exact_zero_q`,
   `f1_next_addr_q`, and `f1_vld_q <= accept`, with **A37 `BalanceMux`** hot-arm staging on
   `ready_o` (`svt_bm_top_p17046_n23781_stage`).
2. **Stage `f2` (vote / dwell / cooldown hysteresis, `:233-338`):** evaluates `evaluate`,
   `policy_encode(f1_features_q)` (parallelized alongside the signature compare so `evaluate`
   sits only at the mux select, `:167-176`), `miss`, `f2_votes_q`, `f2_dwell_q`,
   `f2_cooldown_q`, and `f2_committed_q` when `f1_vld_q` is high; freezes when `!f1_vld_q`.
3. **Assemble (`state_q` publication, `:340-384`):** computes `predicted_d`, `warm_valid_d`,
   and `residual_skip_d` from `f2_*_q`, latching `state_q` on the third rising edge after
   `accept` (`work_valid_o = state_q.work_valid` pulses on edge 3).

**Why the 1-in-flight window gate preserves exact codec semantics at minimum area (`H-RL4` /
`PL-P2`):** `win_busy = win_q0 || win_q1 || win_q2` (`:197-210`) holds `ready_o` low for the
three transit cycles after `accept` (4-cycle inter-accept cadence; 3-cycle latency). Because
at most one sample traverses `f1 → f2 → state_q` at a time, **`state_q` in `f1` and `f2` is
mathematically identical to `state_q` at `accept`**. This avoids 3-way state-forwarding
multiplexers across `signature`/`votes`/`dwell`/`cooldown`/`predicted` (saving both area and
mux FO4) while keeping per-accepted-record behavior **100% bit-identical** to the 1-cycle spec
reference (verified across 169,381 accepted records in `policy`). In `island_top`, `valid_i`
pulses once per `gemm_start` (hundreds to thousands of cycles apart), so the 4-cycle window
incurs **zero system throughput loss**.

The silence mechanism (`codec.sv:167-171`):

```
evaluate  = f1_vld && (f1_new_batch || f1_features != state_q.signature)
candidate = evaluate ? policy_encode(f1_features) : state_q.candidate
```

A steady-shape job is **silent** — `f1_features == signature`, so `evaluate` stays
false and the committed candidate is reused without selecting the encoder result.
Re-evaluation is sparse *by construction*: only a batch boundary or a genuine feature
change triggers it. This is the "feature-hash silence" that keeps strategy equity.

The **dual-gate commit** (`codec.sv:311-323`) requires *both* `votes ≥ HoldWork`(3)
*and* `dwell ≥ DwellWork`(4) before `commit_o` pulses — hysteresis that holds the code
across a batch, counting **accepted records, never idle cycles**. `CooldownWork`(2)
suppresses re-speculation after a mispredict; `batch_last` clears `active`, ending the
batch hold.

## 5. Decode — `policy_decode` → `policy_t` (the steering tuple)

`pkg:1147-1158`, a constant `case` → the shared-array steering tuple:

```
policy_t = { dataflow[1:0], tile_m_log2[3:0], tile_n_log2[3:0],
             tile_k_log2[3:0], sparse_check, prefetch_depth[1:0] }
```

| Code | dataflow | tile_m | tile_n | tile_k | sparse_check | prefetch |
|---|---|---|---|---|---|---|
| BULK | 0 | 6 | 6 | 6 | 0 | 2 |
| WIDE | 1 | 4 | 8 | 6 | 0 | 3 |
| TALL | 2 | 8 | 4 | 6 | 0 | 2 |
| DECODE | 2 | 0 | 7 | 8 | 0 | 1 |
| ATTENTION | 0 | 5 | 5 | 6 | 0 | 2 |
| ROUTED | 2 | 3 | 5 | 7 | 0 | 1 |
| SPARSE | 1 | 5 | 6 | 7 | **1** | 1 |
| MOVEMENT (default) | 3 | 3 | 6 | 3 | 0 | 3 |

`policy_decode` is the codec's **decode stage**: one combinational lookup, zero state.
`sparse_check` is the residual-sparse-skip enable; `prefetch_depth` feeds `ar_max_i`.

## 6. Dual decode — `policy_topology` → `policy_topology_t`

`pkg:1008-1095`. The *second* decode: the shared-PE-array node shape.

```
policy_topology_t = { valid, apply, rows_log2[2:0], cols_log2[2:0],
                      reduction_log2[3:0], slots_log2[3:0],
                      element_bits_log2[2:0], gain_16ths[3:0] }
```

Per-code row/col caps (`policy_topology`): BULK/ATTENTION/SPARSE balanced `2/2`,
WIDE `row1/col3`, TALL `row3/col1`, **DECODE `col_cap=4`** (column-heavy — right for
`m≤1` GEMV), ROUTED `1/2`. A 15-legal-pair tournament (`row_log+col_log ≤ 4`) picks by
`gain→total→row_log`. `policy_reuse_gain(row,col)` (`pkg:985`) computes the
operand-reuse gain of each node shape — the *provable* benefit.

**Dual decode = `policy_t` (per-job steering) + `policy_topology_t` (array geometry).**

### hyp8 r17 request-ownership & parallel-branch decomposition (`178.0 → 27.25` FO4)

In frozen spec-reference `corev_apu/ai_island/g6lc_ai_policy_steer.sv`, `policy_topology` ran
combinationally *serially after* `code_o`. In hyp8 (`g6lc_ai_policy_steer.sv` +
`g6lc_ai_policy_topology.sv`), `sv-timing` principles **PL-P2** (*Late decision / early
preparation*), **H-RL1** (*Domain-invariant decoupling*), **H-RL3** (*Invariant-prefix /
elaboration saturation*), and **H-RL6** (*Bounded shift-add*) separate the two branches in
parallel under a single request-ownership token (`busy_q`, `request_q`):

- **Parallel candidate preparation (`g6lc_ai_policy_topology.sv`):** shape/alignment/gain
  work is independent of codec history, so `i_topology` evaluates `candidates[0..7]` for *all
  8 codes simultaneously* via a 5-level pipelined tournament `tree_q[0..4]` (`token_q[0..5]`).
  Service-pressure gating uses an elaboration-time `ServiceFree` bitmap (`&ServiceFree` elides
  runtime service math entirely at default parameters) and falls back for custom parameters to
  a bounded 17-step saturating shift-add (`gen_service_window`, zero variable multipliers or
  dividers).
- **Parallel codec + one-hot join (`g6lc_ai_policy_steer.sv`):** `i_codec` launches via
  `launch_q` (`T+1 → codec_valid @ T+4`) alongside `i_topology` (`valid_o @ T+7`, or up to
  `T+24` under `gen_service_window`). Once `codec_seen_q && topology_seen_q`, `publish`
  selects `candidates[codec_q.code]` through an 8-arm one-hot AND-OR mask (`H-PT2`) into
  `published_q` / `published_topology_q` and pulses `work_valid_o = work_q && !cancel`.
- **Subtle hyp8 protocol details (verified across 190,946 records in `policy_steer_cpp`):**
  1. `work_valid_o` and the 7 derived event strobes are combinationally masked by `!cancel`
     (`!(flush_i || !enable_i)`) so `i_subcode.start_i(work_valid_o)` cannot fire on a
     cancelled cycle, while all data registers (`published_q`, `published_topology_q`,
     `published_fmt_q`) hold strictly across clock edges.
  2. Prior to the first publication after reset/flush/disable (`!seen`), `published_q` holds
     `'0` so `policy_o` / `next_policy_o` read `17'h00000` (`0`), whereas spec-reference
     `corev_apu/ai_island/` (and `PolicyCodecEn=0`) combinationally decode `POLICY_BULK`
     (`17'h03332 = 13106`). Re-deriving `policy_o = policy_decode(published_q.code)` instead
     of storing 34 redundant decoded bits in `codec_q` and `published_q` saves 68 flops and
     restores reset parity (recorded in `state-and-verification.md`'s backport ledger).

## 7. Speculate — `policy_successor` → warm hints

`pkg:1134-1145`, the frozen 8-entry successor map:

```
BULK→ATTENTION  WIDE→BULK  TALL→WIDE  DECODE→DECODE(self-loop)
ATTENTION→WIDE  ROUTED→DECODE  SPARSE→WIDE  default→BULK
```

`codec.sv:340-353`: the predictor returns the committed code itself when
`continuous && candidate==code` — a decode batch that stays in `POLICY_DECODE`
predicts `POLICY_DECODE` (self-loop), which is the **sticky-decode** behavior for
mixed prefill→decode batches.

```
predicted_d     = (continuous && candidate==code) ? code : policy_successor(code)
warm_valid      = !batch_last && shape_valid && next_addr_valid
               && predicted_policy.prefetch_depth != 0 && !miss
               && (new_batch || cooldown == 0)
warm_addr       = next_addr_i          // predicted next tile's address
warm_bank       = warm_addr[6 +: BankBits]
```

`warm_valid` is gated by `prefetch_depth != 0` — only classes whose decode tuple
requests prefetch actually warm. **Strategy-relevance flagging is built into the
decode table.**

## 8. Residual skip

`residual_skip = shape_valid && selected_policy.sparse_check && exact_zero_i` —
the sparse class's skip only fires when the decode tuple *and* a proven exact-zero
operand both hold. `exact_zero_i` is a speculative input currently tied off (see
`state-and-verification.md`).

## 9. Commit strobe + telemetry — `policy_publish`

`commit_o` pulses on the dual-gate; `work_valid_o` publishes per job.
`g6lc_ai_policy_publish` joins `done`/`result` (either order) into a `snapshot_o` —
the PMU-bound record `{code, next_code, policy, format, topology, events}` at
`0x190–0x19C`. Telemetry only; never delays `gemm_done`.

## 10. Lane-grouping fit (the offline-PGO precedent)

`policy_dot_lanes_log2`/`policy_lane_groups_log2` (`pkg:103-114`) are **fitted to
measured RTL cycles**, not the cost model — derived from
`verif/regress/ai-gemm-codec-basis.py` (six provisioning points × five shape classes
× seven formats × every legal AR depth, digest-stable), plus a follow-up
8/32/64-lane run `ai-gemm-codec-basis-20260906T172019Z`. The rule is **"twice the
element width"** (`dot_lanes_log2 = element_bits_log2 + 1`): 8 lanes INT4, 16
INT8/FP8, 32 FP16/BF16, **64 FP32** — FP32 wins at 64 lanes for every shape class,
up to **+320.0%** vs the shipped 8-lane provisioning on 16×16, while INT4 gains
nothing past 8 and INT8/FP8 nothing past 16. Unknown formats fail closed to "gang
everything, split nothing." **Scope caveat (load-bearing): this fit is
k=16-specific** — usable lanes = `fmt_row_bytes(k)`, not element width; re-derive
against `k_bytes` before reuse elsewhere. Both functions are pure decisions —
**no datapath consumes them yet**, so they change no behaviour on their own.

## 11. Open consumer seams (why it's dormant)

| Seam | Locus | State |
|---|---|---|
| Speculative inputs | `island_top` → codec `sample_i`/`next_addr_i`/`mispredict_i`/`exact_zero_i`/`opcode_i`/`balance_i` | tied off — codec degenerates to per-job classification, hysteresis never engages across a batch |
| `batch_first`/`batch_last` | `island_top` | `= gemm_start` for both — no batch continuity, `continuous` never true, sticky-decode unreachable |
| `gemm_ar_max` | `island_top:1495` | hardwired `IslandCfg.MaxAROut`; `policy.prefetch_depth` never reaches `ar_max_i` |
| `subcode_*`, `warm_*`, `residual_skip_o`, `topology_o.apply` | `island_top` | unconnected or PMU-only |
| Descriptor codeword | `flags[26:24]` | reserved — `policy_code_t` exists only inside the island, not carried on the descriptor |
| Config gate | `ai_cfg_t` | `PolicyCodecEn=0` on live `AiCfgIsland`; only `AiCfgVaTurboTest` enables the chain |

The codec is **built, timed, and unit-tested** (`tb_g6lc_ai_policy_pipeline`: 5,568
topology comparisons, 23 publications, 29 flush/disable cases) — it is the *wiring*
that is incomplete, not the mechanism.
