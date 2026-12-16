# L2 sub-code evaluator — `policy_subcode` (analytic) → measured autotuner (inferred)

The second layer above the L1 codec: a per-window evaluator that refines the tuning
into **sub-codes** — candidate `(row,col)` group shapes plus a reuse/reduction plan —
ranked by cost, cached, and committed when the gain clears a threshold. Today it is an
**analytic cost model** (`cost = groups × service`); the inferred elevation turns it into
a **measured pattern autotuner** that borrows the GEMM engine's own PMU as its
instrument. See `workload-autotuning.md` for the full methodology; this file documents
both the built scaffold and the inferred target.

RTL: `g6lc_ai_policy_subcode.sv` (r32 rank + r40 SHAPE/fact-ownership decomposition).
Package helpers: `g6lc_ai_policy_pkg.sv` (`policy_reuse_gain`, `policy_rowbytes`,
`policy_aligned_log2`, `policy_normalize_sample`).

## 1. Parameters (the tuning knobs)

| Param | Live/default | Role |
|---|---|---|
| `MinSavingsCycles` | 2 | minimum net win to commit a sub-code |
| `SwitchCycles` | 2 | cost of switching geometry |
| `FormatStepCycles` | `32'h11111111` | per-format service step (4-bit × 8 formats) |
| `FormatMinReductionLog2` | `32'h00000000` | min reduction log2 per format (8×4-bit) |
| `GroupShapeLog2` | `24'h4420ca` | 4 candidate `(row_log2,col_log2)` group shapes, 6 bits each (3+3) |
| `ReadBytesPerCycle` | port-derived | service divisor (must be pow2 in [1,4096]) |
| `CacheEn` | = `PolicySubcodeCacheEn` | enables `cache_match`/`cache_hit_o` |
| `EvaluationCycles` | 32 (localparam) | fixed evaluation tax in the commit threshold |

`GroupShapeLog2=24'h4420ca` unpacks to four `(r,c)` pairs — the candidate node shapes
the tournament iterates. Each is asserted `r≤4 && c≤4 && r+c≤4` (16 output slots).

## 2. The 9-state hyp8 FSM (`96.4 → 30.40` FO4, r7 R1 + r25 + r26 + r30 + r32 + r40)

```
IDLE ─┬─ (!eligible) ────────────────────────────────────────────────────────► IDLE (1-cyc valid_o)
      ├─ (cache_match) ──► CACHED ───────────────────────────────────────────► IDLE (1-cyc CACHED)
      └─ (eligible) ────► SHAPE → PREP → COST → SERVICE → TOTAL → RANK → COMPARE ─┬─► SHAPE (index_q < 7)
                                                                                   └─► IDLE  (index_q == 7)
```

`typedef enum logic [3:0] {IDLE, PREP, COST, SERVICE, TOTAL, COMPARE, CACHED, RANK, SHAPE}`
(note: enum declaration order differs from transition order; `SHAPE` precedes `PREP`, and
`RANK` precedes `COMPARE`):

- **Handshake companion flops (`r7 R1`, `sv-timing` Part XII.4):** `ready_o = ready_q` and
  `busy_o = busy_q` are 1-cycle-delayed companion flops (`ready_q <= enable_i && !flush_i &&
  !cancel_i && state_q == IDLE`, `busy_q <= state_q != IDLE`, `:459-469`) isolating
  high-fanout `state_q` launch load. Consequently `busy_o`/`ready_o` lag `state_q` transitions
  by 1 clock (while `state_q != IDLE` still prevents spurious re-entry on the post-start edge).
- **IDLE** — precomputes `m_align_q[0..7]` / `n_align_q[0..7]` (`genvar` masks, `H-PT2`) and
  `group_shape_q` on `start_i`; pulses `valid_o <= 1` immediately when `!eligible`, branches
  to `CACHED` on `cache_match`, or initializes `index_q = 0` and enters `SHAPE`.
- **SHAPE (`r40`)** — registers candidate `(r, c)` and `shape_sum_q = r + c` ahead of `d` and
  `candidate_ok`.
- **PREP** — latches `r_q, c_q, depth_q, tail_q, mgroups_q, ngroups_q, candidate_q,
  candidate_ok_q, full_q` (`r25/H-RL4`); `threshold_q` / `threshold_ok_q` are maintained as a
  registered fact off `base_cost_q` (`r26`, `A134`).
- **COST / SERVICE / TOTAL (`r30` shared sequential multiply)** — time-multiplex **one**
  32×32 shift-add `g6lc_ai_mul_seq` (`20 FO4`, `:155-184`):
  - `COST`: `mgroups_q × ngroups_q → groups_q`, while `rb_full_q`/`rb_tail_q` register in
    parallel at **0 added cycles** (`r25/H-RL4`) and `(1<<r)+(1<<c) × rb_*` is computed with
    exact barrel shifts `(rb_*_q << r_q) + (rb_*_q << c_q)` (`H-RL6`, zero multipliers).
  - `SERVICE`: `full_q × full_service_q` (+ `tail_service_q → service_q`).
  - `TOTAL`: `groups_q × service_q → cost_q`.
  `g6lc_ai_mul_seq` completes in **1 cycle** when either operand is zero (e.g. `full_q == 0`
  when `K < depth`) and **33 cycles** (`1` launch + `32` shift-add) when both are non-zero.
  Because `i_mul` has no synchronous abort input, `mul_pending_q` / `mul_owned_q` (`:166-175`,
  `PL-P2`) drain any cancelled multiply before relaunching and mask unowned `done` pulses.
- **RANK (`r32`) / COMPARE** — `RANK` registers `better_q`, `candidate_choose_q`, and
  `best_choose_q`; `COMPARE` updates `base_cost_q` (`index_q == 0`) or `best_*`, loops
  `index_q` `0..7` back to `SHAPE`, and publishes on `index_q == 7`.
- **CACHED** — 1-cycle `cache_match` hit path (`selected_cycles_o = best_cost_q +
  (best_index_q != 0 ? SwitchCycles : 0) + 1`).
- **Codec-exactness invariant (`:641-643, 674`):** although the FO4-decomposed tournament takes
  variable physical cycles (`~48–824` cycles across 8 candidates), the analytic decision
  threshold and `selected_cycles_o` continue to charge the fixed **`EvaluationCycles = 32`**
  constant — keeping `subcode_o`, `topology_o`, `baseline_cycles_o`, and `selected_cycles_o`
  **100% bit-identical** to frozen spec-reference `corev_apu/ai_island/g6lc_ai_policy_subcode.sv`
  (verified across 13,574 cases / 117.98M checks in `policy_subcode_cpp`).

## 3. The analytic cost model

```
inputs_per_group = (1<<r) + (1<<c)                 // A+B operand rows per group
full_bytes/tail_bytes → full_service/tail_service  // ceil(bytes/ReadBPC), floored at FormatStepCycles
service_q         = combine(full,tail by depth/tail_q)
cost_q             = groups_q × service_q          // sequential multiply
base_cost_q        = baseline topology cost
commit iff         winner_cost + Switch + Evaluation + MinSavings < base_cost
```

`reuse_gain_tab[r][c]` is an `8×8` constant table **equal to `policy_reuse_gain(r,c)`**
— asserted in sim (`assert reuse_gain_tab[r][c] == policy_reuse_gain(r,c)`). The gain
is geometry-derived (operand reuse of a `(rows,cols)` node shape), the *provable*
benefit.

`cache_match = CacheEn && cache_valid_q && eligible && baseline_i==base_q &&
m_i=={7'd0,m_q} && n_i=={7'd0,n_q} && k_i=={7'd0,k_q} && numfmt_i==fmt_q &&
input_group==group_q` (`:478-480`) — a single-entry cache keyed on exact
`{baseline topology, m, n, k, numfmt, input_group}`.

`input_group` maps the L1 code: `DECODE→1, ROUTED→2, SPARSE→3, else→0`.

## 4. Outputs (currently unconnected on live)

`subcode_o[2:0]`, `topology_o` (`policy_topology_t`), `baseline_cycles_o`,
`selected_cycles_o`, plus telemetry `ready_o/busy_o/valid_o/evaluated_o/cache_hit_o`.
All are **PMU-routed or unconnected** in `island_top` — the evaluator computes a
winner that nothing consumes on the shipped plane.

## 5. Measured FO4 state (sv-timing provenance)

`// order expect:` + OpenSTA seeds record structural estimates, **not STA closure**:

| Net | ready_fo4 | Note |
|---|---|---|
| `base_cost_q`, `baseline_cycles_o`, `best_cost_q`, `cache_hit_o`, `subcode_o`, `topology_o` | 12.5 | registered, clean |
| `cost_q` | **60.3** | leading cone — the groups×service multiply |
| `service_q` | **59.3** | byte/service cone |
| `selected_cycles_o` | 17.0 | registered output |

The two ~60-FO4 cones are the analytic cost/service terms — the exact logic the
inferred autotuner *replaces* with measured accumulation, which is also why they are
the timing risk to retire.

## 6. Inferred elevation — the measured pattern autotuner

The gap between the built scaffold and the target is **what the cost basis is**:

| Aspect | Built (analytic) | Inferred (measured autotuner) |
|---|---|---|
| Cost basis | `cost = groups × service` (constant tables) | **Measured `PMU_CYCLES`/`GBPS`** over a warm-up window — the GEMM engine is its own instrument |
| Candidates | 4 `(r,c)` group shapes via `GroupShapeLog2` + `reuse_gain_tab` | same groups + va-turbo recipe candidates, ranked by *measured* gain |
| Threshold | `base_cost > Switch + Eval(32) + MinSavings` | elevation threshold **lowers** with pattern-recognition confidence |
| Cache | single-entry `{baseline,numfmt,group}` | **pattern-keyed CAM** of measured winners over `{code,prev_code,numfmt,m/n/k buckets,batch_pos,epoch}` |
| Rejection | none (analytic can't regress) | **evict + reshuffle** on measured regression (rolling error > bound) |
| States | 9-state analytic FSM | same scaffold + `WARMUP`/`MEASURE`/`ELEVATE`/`REJECT` |
| Outputs | PMU/unconnected | wired `subcode_o`/`topology_o` → `cluster_dispatch.slice_cols` + sequencer steering |

The elevation preserves the FSM shape: `COST/SERVICE/TOTAL` become the *measurement*
states (accumulating real PMU deltas instead of computing `groups×service`),
`COMPARE/RANK` become the elevation decision, `CACHED` becomes the pattern-cache hit.

**Why this is the right instrument:** `PMU_CYCLES`/`PMU_GBPS` (`0x180–0x18C`) already
report per-GEMM measured cycles/bytes — the autotuner runs candidates on *real jobs*
and reads the engine's own counters. No profiler, no extra hardware, no wide datapath.
It is a slow control loop (per-window, not per-cycle), so it fits the ~9-state
envelope and sits behind `PolicySubcodeEn`/`PolicySubcodeCacheEn` without touching
the MAC path.

See `workload-autotuning.md` for the full codec-of-policy methodology, the pattern
cache, warm-up moving window, rejection/reshuffle, node shapes, provable MAC/s gains,
and the six directed tests.
