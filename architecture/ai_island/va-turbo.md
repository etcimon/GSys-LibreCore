# VA-Turbo recipe plane — `va_turbo_*` (the arithmetic-changing compartment)

V/A-Turbo (**Virtual Analog Turbo**) is the island's *only* compartment permitted to
change arithmetic. It is deliberately gated separately from steering: `VaTurboEn`
requires the whole `Policy*` chain **and** `IslandFpEn`, so a steering bit can never
reach a result-changing recipe. This file documents the selector algebra in
`include/g6lc_ai_policy_pkg.sv` and its host mirror in `ai-tensor-ir`.

Normative status: `../ai-matrix/va-turbo.md` — **exact operand reuse is DONE only on
`AiCfgVaTurboTest`; live `g6lc64` keeps `VaTurboEn=0`; no approximate arithmetic,
area, or throughput claim is made.**

## 1. The recipe namespace — `{bank[1:0], subcode[2:0]}` → 5-bit id

`id = {r.bank, r.subcode}` gives 32 slots (`va_turbo_select` `pkg:632`). The id
decodes through `va_turbo_arith` (`pkg:435-500`) into a `va_turbo_arith_t`
`{kind, eps_ppm, needs_param, narrows_storage, quant_levels}`:

| ID range | Bank | `va_arith_kind` | eps source | narrows_storage | quant_levels |
|---|---|---|---|---|---|
| 0–3 | A repr | EXACT | 0 | no | — |
| 4,5,7 | A repr | REL | `round_eps(mantissa 10/7/3)` | yes | — |
| 6 | A repr | FULL | `quant_eps(127, flat)` | yes | 127 |
| 8–15 | B concurrency/placement | EXACT | 0 | no | — |
| 16,17 | C reuse/predictive | EXACT | 0 | no | — |
| 18 | C | REL (param) | `round_eps(10/7)` or `quant_eps(127)` or `round_eps(2)` (FP8-E5M2) | yes | 127 cond. |
| 19,20 | C | FULL | `quant_eps(127, flat)` | 20 only | 127 |
| 21,25,30,31 | D approx | REL (param) | `trunc_eps(approx_param)` | no | — |
| 22,23,24 | — | EXACT | 0 | no | — |
| 26 | D | REL (param) | `eps=0xfffff` (saturated) | no | — |
| 27,28 | D | REL | `eps=250000` ppm (log-multiply class) | no | — |
| 29 | D | FULL | `quant_eps(7, flat)` | yes | **7** (INT4) |

`va_arith_kind_e`: `EXACT=0` (bit-identical, eps=0), `REL=1` (per-product relative),
`FULL=2` (bound referenced to full scale `K·max|a|·max|b|`), `NONE=3` (unspecified,
unusable). **All 32 ids have specified arithmetic** — `p.supported` tracks whether a
*selection predicate* exists, not whether the slot is defined.

`va_turbo_arith` takes `flat_q8` = operand flatness `(fa+fb)` in Q8 — only ever
*tightens* (absent/out-of-range falls back to worst case 2.0, never looser).

## 2. The error model — eps → bound → budget

Three pure functions compose the bound:

- **`va_turbo_bound_ppm(arith, kappa_q8)`** (`pkg:507`) — `eps × kappa`, where
  `kappa ≥ 1` absorbs cancellation (`sum|p| / |sum p|`). `kappa` is **data-dependent
  and therefore an input, never an assumption** — `kappa=1` would silently assume no
  cancellation. `EXACT→0`, `NONE`/missing-kappa → `0xfffff` (fail closed).
- **`va_turbo_accum_bound_ppm`/`va_turbo_accum_sites`/`va_turbo_total_bound_ppm`**
  (`pkg:564-608`) — the block-floating-point accumulation term. The float dot
  re-centers its block exponent every `mac_step` window and reduces *exactly* inside
  it, rounding once per window — so a K-dot has `ceil(K/window)` roundings, not K.
  `sites = 2·windows − 1` (the first fold is a plain copy, rounds nothing).
  `VA_FP32_RNE_PPM = 1` (2⁻²⁴ charged as a whole ppm, always rounds up).
  `total = product + accum + floor`, every term ADDS (sound), overflow → `0xfffff`.
- **`va_turbo_budget_ppm(level)`** (`pkg:625`) — the geometric ladder:
  `level L → 100<<(L−1)` ppm, saturating at `1e6`. **Level 0 = off, budget 0** — no
  non-exact recipe can pass. The earlier linear-in-16ths encoding was a *range
  error* (useful budgets span FP16's ~1000 ppm to log-multiply's 250,000 ppm).

## 3. The request — `va_turbo_request_t` (~40 fields, `pkg:116-227`)

Everything the selector needs is caller-supplied evidence — the hardware never
assumes a bound:

- **Identity/shape:** `enable, level[3:0], bank[1:0], subcode[2:0], code, numfmt,
  m/n/k[15:0], regular_layout, independent_jobs`.
- **Resource feasibility:** `ready_jobs, free_accumulators, bank_groups`.
- **Proof bits:** `exact_zero_proven, lossless_proven, range_safe, scale_valid,
  accuracy_valid, relative_domain_valid`.
- **Lossless narrowing:** `lossless_narrow_valid, lossless_narrow_target[2:0]` —
  operands proven to round-trip exactly into the target (common for BF16/FP16
  weights widened to FP32). Moves the error site from per-*product* to per-*window*
  (the accumulation epsilon ~1 ppm instead of the storage epsilon ~7,828 ppm —
  measured worst 6.63 ppm over 40 trials at the same 1.917× traffic saving). **Not
  bit-identical** — regrouping is real, just ~1,180× smaller.
- **Reuse:** `reuse_a_valid, reuse_b_valid`.
- **Measured bounds:** `error_bound_q4[7:0]` (ladder index, rounded up),
  `kappa_valid/kappa_q8[15:0]` (element-level), `kappa_window_valid/kappa_window_q8[23:0]`
  (24-bit — a Q8.8 word saturated at 255.996 but the measured worst-ELEMENT windowed
  kappa of a native FP32 tile is 962.3; the 16-bit field was refusing a guarantee on
  *metadata width*, not arithmetic), `window_log2[4:0]`, `abs_floor_valid/abs_floor_ppm`
  (subnormal/underflow term — *adds*, never loosens the relative part),
  `flatness_valid/flatness_q8[9:0]`, `worst_case_waived` (auditable waiver of the
  analytic gate — reported as `bound_waived`, an *empirical* not *proven* promise).
- **Stacking:** `prior_bound_ppm[19:0]` + `prior_bound_waived` — bound already
  incurred by an earlier stage, carried so `va_turbo_stack_request` composes in ONE
  pass. A *bound*, not an epsilon: added **after** the `eps×kappa` multiply (adding
  before made the multiplicand data-dependent and stalled ABC tech-mapping >30 min).

## 4. `va_turbo_select` — the admission algebra (`pkg:632-950`)

Pipeline: decode arith → budget → per-product bound → **window upgrade** →
stack-carry → eligibility predicates → per-id selection → final gates.

**Window upgrade** (`pkg:670-689`): prefer the moving-window bound *only* when the
caller's `window_log2` equals the datapath's real re-centering granularity
(`va_turbo_window_log2(numfmt, pow2_log2(lane_bytes))`) and `kappa_window ≥ 256`.
Otherwise fall back to the element-level bound — pessimistic but never optimistic.
The window **adds** the accumulation + floor terms; it never replaces the
per-product term, so the reported bound can only grow.

**Eligibility** (`pkg:698-707`): fails closed unless the whole config chain holds
(`VaTurboEn ∧ PolicySubcodeEn ∧ PolicyBenefitEn ∧ PolicyCodecEn ∧ IslandFpEn ∧
MatrixEn ∧ Queues>0`), `r.enable`, `level≠0`, format known, not `POLICY_MOVEMENT`,
`m/n/k ∈ [1,256]`, `lane_bytes` pow2 ∈ [8,256], `min_group_bytes` pow2 ≤ lane_bytes,
`max_groups` pow2 ≤ 32.

**Selection predicates** (`pkg:709-716`) bucket the 32 ids:
`fallback_only={0,8,24}`, `lossless={1,3,17}`, `zero_skip={2}`, `conversion={4-7,18-20,29}`,
`grouping={9-15}`, `reuse_only={16}`, `control_only={22,23}`, `approx_products={21,25-28,30,31}`.

**Final gates** (`pkg:800-945`): `bound_ppm ≤ budget_ppm` (or `bound_waived`), plus
the accuracy/relative-domain/range/scale predicates per recipe class. Output
`va_turbo_plan_t` carries `{supported, eligible, apply, recipe, target_numfmt,
groups_log2, tail_outputs, split_rows, reuse_a/b, skip_products, convert,
approx_products, arith_kind, eps/bound/budget/accum/floor ppm, bound_waived,
window_log2, window_matched, lossless_narrowed, eps_per_window, row_bytes}`.

## 5. `va_turbo_compose` — stacking two plans (`pkg:1279-1413`)

Composes plan `a` + plan `b` into one `va_turbo_plan_t`. Hard rules:

- **Both inputs must be real applied plans** (`a.apply && b.apply`) — composing an
  unapplied plan would manufacture permission the selector refused.
- **Idempotence:** `compose(a,a) == a` exactly (one operand store ⇒ one conversion;
  FP32→BF16→FP8 collapses to FP32→FP8).
- **Conflict → refuse:** two different conversion targets, or two different nonzero
  `groups_log2`, or grouping composed with opposite `split_rows`.
- **The ordering hazard:** residency keys include `numfmt`, so a narrowing that
  changes format is a residency *miss by construction*. Composing convert+reuse is
  valid **only** when `resident_at_target` — convert once at load, then reuse across
  jobs. Default is refusal.
- **Error accounting:** per-product eps terms ADD (each stage perturbs the product
  before reduction); `arith_kind` = weaker of the two; **the window is recomputed
  from the composed target** — never summed (it is a property of the endpoint, not
  the path).
- **Budget re-gate:** composed `bound_ppm ≤ budget_ppm(r.level)` unless waived —
  stacking must not launder the budget one stage at a time.

`va_turbo_stack_request` (`pkg:1190`) carries a prior stage's `bound_ppm` into the
next `va_turbo_select` so a stack is selected in one pass.

## 6. Host mirror — `ai-tensor-ir` (`lib.rs`)

The Rust side mirrors the selector for host-side planning *without* touching RTL:

- **`va_turbo_decode(id, approx_param, flat_q8)`** (`:633`) — same 32-id → arith-kind
  table; returns `VaTurboDecode` (all action bits `false`, `apply=false` — a decode
  is descriptive, not permissive).
- **`VaTurboGates::chain()`** (`:1045`) — the config-chain conjunction
  (`va_turbo_en ∧ subcode ∧ benefit ∧ codec ∧ island_fp ∧ matrix ∧ queues>0`).
- **`va_turbo_permission`** (`:1073`) — the **five predicates** `va_turbo_select`
  requires: `gates ∧ level_nonzero ∧ consumer ∧ profile ∧ window`.
  `VaTurboPermission.permitted` = their conjunction; **`apply` stays `false`** — the
  selector is not connected to the MAC path.
- **`va_turbo_applied_level(level)`** (`:1007`) — **always returns 0.** Only level 0
  is applied; a higher level stays a budget check until an error-bound witness
  exists. This is the load-bearing "no approximate arithmetic is live" fact.
- **`PromotionGates`** (`:683`) — the four promotion gates, all required:
  `concurrency_measured ∧ held_out_pair ∧ gain_threshold_recorded ∧ beyond_tile_proxy`.
- **`va_turbo_from_witnesses(exact, gates)`** (`:818`) — builds a `VaTurboDecision`
  from `GateWitness` records; each gate must be `passed`, exact must be `exact_reuse`.
  A ppm figure does **not** satisfy a gate (`ppm_satisfies_promotion → false`).
- **`select_workload(m,n,k)`** (`:553`) — the *exact-only* automatic choice: decode
  shape (`m≤1,n,k≥2`) → `reuse_b` + recipe 16; transposed (`n≤1,m≥2`) → `reuse_a` +
  recipe 16. `apply` stays `false`; `withheld` counts the non-exact ids.
- **`admit_withheld`** (`:599`) — lists non-exact ids that pass `permission` **and**
  `va_turbo_recipe_claim_fits` (analytic bound + measured ppm + kappa both fit the
  level). Still `apply=false` — listing ≠ arming.

## 7. MMIO surface

| Offset | Name | Semantics |
|---|---|---|
| `0x0F00` | `REG_REUSE_EPOCH` | reuse epoch; applied only when `VaTurboEn`; new epoch misses, same hits |
| `0x0F04` | `REG_VA_TURBO_LEVEL` | requested level `[3:0]`; applied `[11:8]` reads **0** — MAC path does not read it |
| `0x0F08` | `PMU_VA_TURBO_LEVEL` | latched copy on GEMM completion |
| `0x0F0C` | `REG_VA_TURBO_RECIPE` | requested `{bank[1:0],subcode[2:0]}` `[4:0]`; applied `[12:8]` reads 0 |
| `0x0F10` | `PMU_VA_TURBO_RECIPE` | latched copy on completion |
| `0x0F14` | `REG_VA_TURBO_WINDOW` | evidence-window claim bit; cleared by any level/recipe/epoch write |
| `0x0F18` | `PMU_VA_TURBO_WINDOW` | latched copy on completion |

A level/recipe/window write clears the window bit; the claim records that
level+recipe+epoch still match the evidence — it does **not** change the product.

## 8. Why it is dormant (the honest state)

- `va_turbo_applied_level` returns **0** always — no level above 0 reaches arithmetic.
- `va_turbo_select` computes plans, but `island_top` routes them to PMU only; the
  MAC path reads none of the applied fields.
- Exact operand reuse (`reuse_a`/`reuse_b`, recipe 16) is the *only* behavior
  verified end-to-end, and only on `AiCfgVaTurboTest`.
- Every approximate recipe awaits the four `PromotionGates` witnesses
  (`concurrency_measured`, `held_out_pair`, `gain_threshold_recorded`,
  `beyond_tile_proxy`) — evidence that does not yet exist for the live plane.

The plane is a **complete, sound, fail-closed admission algebra** wrapped around an
unconnected consumer. The completion path is: wire the applied plan into the
sequencer's operand fetch/convert path *behind* the existing gates, then accumulate
the promotion witnesses on real workloads before any level > 0 is claimed.
