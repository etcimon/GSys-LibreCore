# Performance-Improving Algorithms & Measured >60× GPT-2 Cycle Reduction

**Scope:** end-to-end algorithmic, mathematical, and SystemVerilog microarchitectural
account of how the hyp8 `ai_island` + gated `Storamic` subsystem + `ai-tensor` runtime
reduce transformer GEMM and autoregressive decode cycle counts by **60.07×–70.92×** on
live 512-MAC/cycle decode shapes (and **2.63×–4.03×** across full multi-layer GPT-2
inference and square tiles), while preserving bit-exact / IEEE-RNE numerical contracts,
8-FO4 structural pipelining, and fail-closed safety gates.

> **Provenance & evidence boundary.** Every cycle and beat figure in §1 is a **measured
> hardware counter reading** (`PMU_OFF_CYCLES` `0x0188`, `PMU_OFF_R_BEATS` `0x0180`,
> `PMU_OFF_W_BEATS` `0x0184`, and phase counters `0x0F50–0x0F5C`) from Verilator `5.008`
> simulation of the timing-reworked hyp8 RTL
> (`build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/` +
> `hyp_redesign_storamic_8fo4/`) driven through `ai_tensor.storamic_rtl.StoramicRtlDevice`
> (`ai-tensor/tools/run_gpt2_storamic_rtl_bench.py`). Cycle counts measure **architectural
> clock cycles of the built RTL geometry**, not physical silicon MHz/TOPS or post-route
> STA closure. On the shipped production `g6lc64_ai` package, `VaTurboEn` and `Policy*En`
> remain `1'b0` until the runtime ownership and promotion gates in `va-turbo.md` §6 close.

---

## 1. Measured RTL Benchmark Results (`>60×` Decode & End-to-End GPT-2)

### 1.1 Live 512-MAC/cycle GPT-2 Autoregressive Decode (`PeLanes=512, AccTile=1024×512×512, ReuseBSlots=2, StoramicEn=1`)

Compiled with `--storamic` (`+define+G6LC_STORAMIC +define+G6LC_STORAMIC_MODEL`, zero
LiteDRAM files in the build closure, `Storamic` `CTRL_ID = 0x5354_524D` `"STRM"`):

| Workload / Mechanism Under Test | Cold `PMU_CYCLES` | Cold `r_beats` | Resident `PMU_CYCLES` | Resident `r_beats` (`LB` cyc) | Measured RTL Cycle Reduction | Numerical & State Check |
|---|---:|---:|---:|---:|---:|---|
| **Single-panel GPT-2 decode (`1×512×512`, INT8)** | `133,478` | `32,832` | **`1,882`** | `64` (`LB = 0`) | **`70.92×`** (`−98.59%` cycles, `513×` fewer read beats) | Bit-exact `C[1,512]` vs PyTorch `int32` |
| **Dual-slot `ReuseBSlots=2` alternating decode (`2 × 1×256×512`, INT8)** | `133,836` | `32,896` | **`2,228`** | `128` (`LB = 0` on both slots) | **`60.07×`** (`−98.34%` cycles, `257×` fewer read beats) | Both half-bank slots co-reside across tokens without eviction |
| **`distilgpt2` `d_model=768` (`1×768×512` via `va_panels` `512 + 256`)** | — | — | — | — | — | **Bit-exact** `C[1,768]` vs PyTorch `int32` |
| **Storamic ST-025 stick `save → power_cut → restore`** | `save=81,923` `cut=81,924` `restore=81,923` | — | Post-restore cold `1×256×512`: `66,918` | `16,448` | Eliminates host weight reload after power cut | Live RAM verified zeroed on cut; post-restore `C` **bit-identical** |

**Why Storamic reaches `70.92×` vs. `57.4×` on 1-cycle SRAM (`README.md`):**
On `gen_sim_axi` (`axi2mem` + 1-cycle `sram`), streaming the 256 KiB `B[512×512]` panel
costs ~1.00 cycle/beat (`~33,880` cold → `590` resident = `57.4×`). On **Storamic**
(`g6lc_storamic_axi_memory` + `g6lc_storamic_sim_mem`), external memory beats traverse
registered address validation plus the `MIdle → MGrant → MResponse` command seam (~4
cycles/beat). Skipping all `32,768` weight beats via `FLAG_REUSE_B` saves `~131,596`
cycles while the 256-beat C write is partially hidden by trail-storing (§6), amplifying
the net hardware speedup to **`70.92×`** on a full panel and **`60.07×`** across two
alternating half-panels.

### 1.2 Seven-Format Narrowing + Residency Stack (`m=8, n=8, k=16, PeLanes=8`)

Side-by-side comparison of gate-off `StoramicEn=0` (`gen_sim_axi`) and `StoramicEn=1`
(`Storamic` `ProfileModel`), verified bit-for-bit against `ai_tensor.numfmt.gemm_native`
across all 22 runs (`stc_cycles = 0` on every row because intra-row/inter-row trail store
hides C writeback behind `MAC`):

| Format & Residency Stage | `r_beats` | `w_beats` | Gate-Off (`StoramicEn=0`) `LA / LB / MAC → Total` | Storamic (`StoramicEn=1`) `LA / LB / MAC → Total` | Storamic Speedup vs `FP32` Cold |
|---|---:|---:|---:|---:|---:|
| `FP32` cold (`4 B/elem`) | `128` | `32` | `83 / 84 / 643 → 849` | `275 / 276 / 739 → 1,329` | `1.000×` |
| `FP32` resident `A+B` | `0` | `32` | `0 / 0 / 643 → 682` (`1.245×`) | `0 / 0 / 739 → 778` | `1.708×` |
| `BF16` / `FP16` cold (`2 B/elem`, `lm_head` precision) | `64` | `32` | `58 / 59 / 387 → 543` (`1.564×`) | `147 / 148 / 483 → 817` | `1.627×` |
| `FP8-E4M3` / `FP8-E5M2` / `INT8` cold (`1 B/elem`) | `32` | `32` | `56 / 57 / 259 → 411` (`2.066×`) | `83 / 84 / 355 → 561` | `2.369×` |
| `INT8` resident `B` (`FLAG_REUSE_B`) | `16` | `32` | `56 / 0 / 259 → 354` (`2.398×`) | `83 / 0 / 355 → 477` | `2.786×` |
| **`INT8` resident `A+B` (`FLAG_REUSE_A \| FLAG_REUSE_B`)** | **`0`** | **`32`** | **`0 / 0 / 259 → 298` (`2.849×`)** | **`0 / 0 / 355 → 394`** | **`3.373×`** |
| `INT4` cold (`0.5 B/elem`, nibble-packed) | `16` | `32` | `55 / 56 / 195 → 345` (`2.461×`) | `58 / 59 / 291 → 447` | `2.973×` |
| **`INT4` resident `A+B`** | **`0`** | **`32`** | **`0 / 0 / 195 → 234` (`3.628×`)** | **`0 / 0 / 291 → 330`** | **`4.027×`** |

### 1.3 End-to-End PyTorch `GPT2LMHeadModel` KV-Cache Inference on Live hyp8 + Storamic RTL

Driving a 2-layer HuggingFace `GPT2LMHeadModel` (`c_attn`, `attn.c_proj`, `mlp.c_fc`,
`mlp.c_proj` × 2 blocks + `lm_head` = `9/9` projections offloaded through
`AiTensorLinear`, `0` host fallbacks, 4-token prompt prefill + 3 cached `M=1` greedy
decode steps):

- **Baseline (`quant="none"`, FP32 `accmode=01` K-chained, cold):** `223,617` total
  `PMU_CYCLES` (`80,049` prefill + `3 × 47,856` KV-decode), `37,072` Storamic `r_beats`.
- **Qualified `distilgpt2-va-select` recipe (`quant="int8-dynamic"` grouped transformer
  blocks + `FP16` K-chained `lm_head` + `FLAG_REUSE_B`):** **`85,165` total `PMU_CYCLES`**
  (`32,413` prefill + `3 × 17,584` KV-decode) → **`2.626×` end-to-end cycle speedup**
  (**`2.722×` per KV-decode step** even on miniature `32×64` test dimensions),
  **`10,064` `r_beats` (`3.684×` read-beat reduction = `0.271×` read traffic)**, `63`
  hardware `POLICY_DECODE` (`code=3`) commits on `M=1` steps, **`logit_cosine_vs_fp32 =
  0.999999`**, and **100% identical generated token IDs**.

---

## 2. The Governing Cycle Equation & Roofline Physics

Every optimization in the island answers to one physical decomposition of a single GEMM
job's makespan in `g6lc_ai_gemm_seq`:

$$T_{\text{job}} = T_{\text{ctrl}} + T_{\text{LA}}(m,k,b_e) + T_{\text{LB}}(n,k,b_e) + T_{\text{LC}}(m,n,\text{acc}) + T_{\text{MAC}}(m,n,k,b_e) + T_{\text{STC\_tail}}(m,n)$$

where $b_e \in \{0.5, 1, 2, 4\}$ is bytes per element, bus width is $W_{\text{bus}} = 8$
bytes/beat (`64` bits), and issue width is $L = \text{PeLanes} \cdot \text{OutCols}$
lane-bytes/cycle:

1. **Operand read terms ($T_{\text{LA}}, T_{\text{LB}}$):**
   $\text{beats}_A = \lceil m \cdot k \cdot b_e / 8 \rceil$,
   $\text{beats}_B = \lceil n \cdot k \cdot b_e / 8 \rceil$.
   In autoregressive LLM generation (`M = 1`, KV cache active), $\text{beats}_A = k \cdot b_e / 8$
   is tiny (`64` beats at `k=512` INT8), whereas $\text{beats}_B = n \cdot k \cdot b_e / 8$
   is **512× larger (`32,768` beats = 256 KiB per `512×512` panel)**. Without weight
   residency, **98.6% of total execution cycles** are spent streaming static weights across
   the 64-bit memory bus while the 512-MAC/cycle array sits idle.
2. **Compute term ($T_{\text{MAC}}$):**
   Each output element $(i, j)$ requires $\lceil k \cdot b_e / \text{PeLanes} \rceil$
   pipelined dot-product steps (`1` step for `k=512` INT8 at `PeLanes=512`; `4` steps for
   FP32; $\lceil k / (2 \cdot \text{PeLanes}) \rceil$ for nibble-packed INT4), plus pipeline
   fill/drain (`Latency = $clog2(2·PeLanes) + 5`).
3. **Output retirement floor ($T_{\text{STC\_tail}}$):**
   `C` is **never** resident (`README.md:319`) — every job writes $m \cdot n$ 32-bit results
   ($\lceil m \cdot n / 2 \rceil$ 64-bit beats) to memory so downstream host/core operators
   (LayerNorm, softmax, GELU, residual add) observe coherent results. Hiding $T_{\text{STC}}$
   inside $T_{\text{MAC}}$ via trail-storing (§6) collapses $T_{\text{STC\_tail}}$ to only
   the last few elements after the final MAC commits.

Each of the six architectural mechanisms below targets a specific term of $T_{\text{job}}$
without compromising exactness or clock frequency.

---

## 3. Algorithm 1 — Exact Operand Residency & Dual-Half-Bank Directory (`>60×` Decode Lever)

### 3.1 Intrinsic Purpose (Why It Exists)
In autoregressive sequence generation (GPT-2, LLaMA, control policies), token $t$ and
token $t+1$ multiply **different** `[1, K]` activation vectors `A` against the **identical**
`[N, K]` weight panels `B`. Similarly, when `M > AccTileM` or `N > AccTileN`, tiled GEMM
reuses the same `A` row-panel across `N`-columns or the same `B` column-panel across
`M`-rows. Re-fetching an unchanged panel from DRAM/Storamic wastes 98%+ of cycles and
memory energy. Crucially, however, an accelerator behind a shared SoC memory map **cannot
blindly cache pointers**: if CPU software mutates the buffer, changes tensor stride/format,
or aliases `C` over `B`, stale SRAM contents would silently corrupt math.

### 3.2 Conceptual Algorithm
**Epoch-Versioned, Geometry-Keyed Exact Residency with Asymmetric Half-Bank Partitioning:**
- **Complete identity key:** A resident slot matches if and only if *all six* coordinates
  match simultaneously: `(ptr, rows, k, ld, numfmt, reuse_epoch)`. Including `numfmt`
  prevents cross-format aliasing (e.g., reinterpreting INT8 bytes as INT4 nibbles forces
  a clean reload); omitting `m` from the `B` key allows a weight panel loaded at prefill or
  token $t$ to hit at token $t+1$ even if `m` changes; including `reuse_epoch` (`0x0F00`)
  gives software an $O(1)$ global invalidation generation counter (`ReuseLease`).
- **Dual-slot half-bank partitioning (`ReuseBSlots = 2`):** Instead of doubling SRAM macro
  area to hold two panels, the existing `OperandWordsBGrp` SRAM is logically bisected into
  `SlotWordsB = OperandWordsBGrp / 2` (`slot 0` at base `0`, `slot 1` at base `SlotWordsB`).
  - A **half-fitting ("small") panel** ($n_{\text{grp}} \cdot 2^{\text{pitch\_sh}} \le \text{SlotWordsB}$)
    claims one half-slot (`big_q[cur_q] = 0`) and **co-resides** alongside the other half-slot,
    allowing two alternating panels (e.g., two `256×512` INT8 panels on the integer strip,
    or `512×512` + `256×512` = `768×512` INT8 panels on the FP island where
    `MaxElementBytes=4` makes `BankB = 1 MiB` and `SlotWordsB = 512 KiB`) to hit on every
    token with **zero thrashing**.
  - A **full-bank ("big") panel** ($> \text{SlotWordsB}$, up to `OperandWordsBGrp`)
    seamlessly claims the entire SRAM (`b_base_q = 0, big_q[cur_q] = 1`) and invalidates
    the companion slot so capacity is never stranded.
- **Fail-closed safety invariants:** Residency is automatically suppressed or dropped if
  (a) `C`'s output byte span overlaps `A` or `B`, or (b) any AXI `RRESP` or `BRESP` beat
  returns `SLVERR`/`DECERR`.

### 3.3 SystemVerilog Implementation (`g6lc_ai_gemm_seq.sv:1862-2085, 3826-3836, 3960-3968`)
- **Parallel associative lookup (`:1885-1895`):**
  ```systemverilog
  hit_vec[s] = valid_q[s] && ptr_q[s] == ptr_b_i &&
               32'(n_saved_q[s]) == n_i && 32'(k_saved_q[s]) == k_i &&
               ldb_saved_q[s] == ldb_i && fmt_q[s] == numfmt_i &&
               epoch_q[s] == reuse_b_epoch_i;
  ```
  At `ST_IDLE && start_i` (`:1944-1954`), `reuse_b_skip_q <= reuse_b_i && hit_any` latches
  the hit decision, selects `cur_q <= hit_any ? hit_idx : victim_q` (round-robin
  `victim_q` advances on misses), and **tentatively clears `valid_q[cur_q] <= 1'b0`** so
  an aborted or errored job can never leave a half-overwritten bank marked valid. Only clean
  retirement at `ST_DONE` (`:1978-1988`) re-asserts `valid_q[cur_q] <= cacheable_q && !invalidated_q && !err_q`.
- **Half-slot vs. whole-bank placement (`:1897-1905, 1961-1971`):**
  `small_c = SlotsB > 1 && ai_slot_small(n_grp_c, pitch_sh_c, SlotWordsB)` checks
  `(n_grp_c << pitch_sh_c) <= SlotWordsB`. Constant elaboration table `slot_base_tab[s] = s * SlotWordsB`
  supplies `b_base_q`, which offsets `b_bank_addr` (`:2379`) by simple addition with no
  multiplier. If `small_c` lands while the other slot holds `big_q[s] == 1`, that overlapping
  `big` slot is invalidated (`:1964-1965`).
- **Sequential disjointness proof (`g6lc_ai_gemm_span.sv`):**
  Runs three `g6lc_ai_mul_seq` shift-add multipliers in parallel during `ST_CHK` to compute
  exact 65-bit byte extents `[pa, pa_end)`, `[pb, pb_end)`, `[pc, pc_end)` and asserts
  `span_disjoint_a` / `span_disjoint_b` (`C` overlaps neither `A` nor `B`), gating
  `reuse_a_safe` and `reuse_b_safe`.
- **Zero-cycle FSM state bypass (`:3829-3835, 3960-3965`):**
  - `A` hit + `B` hit: `ST_CHK → ST_MAC` directly (`T_LA = 0, T_LB = 0`, `r_beats = 0`).
  - `B` hit only (the GPT-2 decode case): `ST_CHK → ST_LA` (loads 64 beats of `A[1,512]`)
    `→ ST_MAC` directly, bypassing `ST_LB` completely (`LB = 0` cycles, saving `32,768`
    AXI beats and `131,596` cycles on Storamic → **`70.92×`** / **`60.07×`**).

---

## 4. Algorithm 2 — Power-of-Two Shift-Addressed Flat-Panel Bank Re-Pitching

### 4.1 Intrinsic Purpose (Why It Exists)
A naive matrix accelerator wires its operand scratchpads as rigid 2D arrays
`A_mem[AccTileM][AccTileK/Lanes]` and `B_mem[AccTileN][AccTileK/Lanes]`. Whenever a layer
is narrower than `AccTileN` (e.g., `256` columns) but deeper in `K` (e.g., `K = 1024`),
rigid 2D indexing refuses $K > \text{AccTileK}$ even though 50% of the SRAM sits dark!
That forces host software to split `K` into multiple `accmode=01` jobs, multiplying
descriptor overhead, forcing `ST_LC` C-reloads/stores, and **destroying single-slot weight
residency** because multiple K-blocks overwrite each other in the bank. Conversely,
arbitrary compact `i * row_words` linear addressing requires a hardware multiplier on
every SRAM read/write address cone, blowing the 8-FO4 timing budget.

### 4.2 Conceptual Algorithm
**Dynamic Power-of-Two Row Pitch (`Flat Panels`):**
- Provision each bank as a flat 1D pool of `PeLanes`-byte words (`OperandWordsA`,
  `OperandWordsBGrp`).
- For each job, compute the smallest power-of-two number of bank words that holds one row
  of $k_{\text{bytes}} = k \cdot b_e$ bytes:
  $$\text{pitch\_words} = 2^{\text{pitch\_sh}}, \qquad \text{pitch\_sh} = \lceil \log_2 \max(1, \lceil k_{\text{bytes}} / \text{PeLanes} \rceil) \rceil$$
- Admit any shape where $m \cdot 2^{\text{pitch\_sh}} \le \text{OperandWordsA}$ and
  $n_{\text{grp}} \cdot 2^{\text{pitch\_sh}} \le \text{OperandWordsBGrp}$.
- Because the row stride in SRAM is $2^{\text{pitch\_sh}}$, **every 2D `(row, k_offset)`
  address reduces to a barrel shift plus bit-slice addition — zero multipliers, zero
  dividers**, while turning the `K` limit into a flexible **byte capacity** (`256×1024`
  INT8 fits in the exact same 256 KiB as `512×512` INT8 as **one job and one resident key**).

### 4.3 SystemVerilog & `ai-tensor` Implementation (`g6lc_ai_gemm_seq.sv:1622-1650, 2364-2381`)
- **Balanced CLZ pitch encoder:** `ai_flat_pitch_shift(k_bytes, LaneShift)` in
  `g6lc_ai_island_cfg_pkg.sv` computes `pitch_sh_c` via a balanced leading-zero tree
  (replacing an earlier serial bit-scan cone) and registers `pitch_sh_q` (`ready_fo4 = 14.5`),
  checked every cycle against reference `ai_flat_pitch_shift_ref` (`:1632`).
- **Shift-only bank address generation (`:2366-2380`):**
  ```systemverilog
  // ai_flat_row_word(row, pitch_sh_q, t_byte, LaneShift) = (row << pitch_sh_q) + (t_byte >> LaneShift)
  a_bank_addr(i, t) = ai_flat_row_word(i, pitch_sh_q, t, LaneShift);
  b_bank_addr(t, j) = ai_flat_row_word(j >> ColShift, pitch_sh_q, t, LaneShift) + b_base_q;
  ```
- **Lockstep host lowering (`ai-tensor/python/ai_tensor/device.py:95-132, 150-185`):**
  `Caps.pitch_bytes` and `Caps.max_k` evaluate the identical power-of-two shift formula from
  RO `CAP_OFF_BANK_{A,B}_BYTES` (`0x0098/0x009C`), and `choose_va_blocking` scores named
  `va_panels(macs)` (`512×512`, `512×256`, `1024×128`) by `(fewest_tiles, -exact_panels, -pn)`
  so `distilgpt2`'s `768`-column layers deterministically split into `512 + 256` panels
  with stable, non-aliasing residency keys.

---

## 5. Algorithm 3 — K-Block-Aligned Grouped Quantization, Selective Mixed Precision & Dual-Phase `accmode=01` Chaining

### 5.1 Intrinsic Purpose (Why It Exists)
Even on cold loads (prefill, uncached multi-layer sweeps where model weights exceed on-chip
SRAM), narrowing operands from `FP32` (`4 B`) to `BF16`/`FP16` (`2 B`), `INT8`/`FP8` (`1 B`),
or `INT4` (`0.5 B`) delivers a **quadratic-like double win**: it shrinks external memory
traffic $T_{\text{LA}} + T_{\text{LB}}$ by $2\times\text{–}8\times$ **and** increases
elements reduced per PE cycle (`PeLanes / b_e`, or `2·PeLanes` for INT4), shrinking
$T_{\text{MAC}}$ simultaneously — **with zero approximate-MAC hardware**. However, naive
whole-matrix INT8 quantization destroys LLM accuracy (`+56%` perplexity on `distilgpt2`
due to activation outliers and the high-entropy tied `lm_head` vocabulary projection).

### 5.2 Conceptual Algorithm
1. **K-split-aligned symmetric group quantization (`quant="int8-dynamic", group_k=128`):**
   Quantize weights once per `(out_channel, K-group)` and activations per `(token_row, K-group)`
   with $s = \max |x| / 127$. Because `group_k ≤ k_block` aligns with the island's K-tile
   split, each K-group executes as an **exact `i8 × i8 → i32` island GEMM**, and the host
   applies `a_scale * w_scale` during the FP32 cross-group sum — **finer group scales add
   zero extra island descriptors** ("1,350 blocks cost nothing", `README.md:451`).
2. **Sensitivity-aware mixed precision (`int8-g128-fp16-lmhead`):**
   Keep the 24 transformer projections in `INT8 g128` (`1 B/elem`) while keeping `lm_head`
   in native **`FP16`** (`2 B/elem`), cutting total `distilgpt2` weight bytes to **`0.369×`**
   of FP32 at **−0.1% / −0.3% perplexity improvement** and **0.973 / 0.9745 top-1 agreement**
   (`distilgpt2-va-select.json`).
3. **Bit-exact ordered FP32 K-chaining (`flags.accmode = 01`):**
   For ungrouped `FP16`/`BF16`/`FP32` layers whose $K$ exceeds a single bank tile (such as
   `lm_head` with $K = 768 > 512$), host K-summing in FP32 would change rounding order.
   Instead, tile 0 runs with `accmode=00` and tiles $1..G-1$ run with `accmode=01`
   (`ST_LC`), seeding the island's internal FP32 accumulator from the prior tile's `C`
   word so the multi-tile result is **bit-for-bit identical** to one monolithic reduction.

### 5.3 SystemVerilog Implementation (`g6lc_ai_gemm_seq.sv:1750-1765, 3625-3680`, `g6lc_ai_desc_engine.sv`)
- **Two-stage capability & legality enforcement (`g6lc_ai_desc_engine.sv`):**
  `desc_compute_mode_legal` admits structural `accmode ∈ {0, 1}`, while `AccumulateEn`
  (published at RO `CAP_OFF_ACCMODE` `0x0094`) gates execution; ungranted `accmode=01`
  fails closed with `ST_UNSUPPORTED` in 2 cycles without touching memory.
- **Dual-phase ping-pong accumulator (`acc_q[2][OutCols]`, `:1755-1757, 3631, 3670-3674`):**
  To prevent `ST_LC` seed loads and the 22-cycle CSA `g6lc_ai_fp_mac` / `g6lc_ai_gemm_fp32_add`
  fold from serializing consecutive output elements, `g6lc_ai_gemm_seq` provisions **two
  interleaved accumulator phase banks** indexed by `sum_ph_q` and `commit_ph_q`, keeping
  the pipelined dot unit fed without bubble cycles between columns.

---

## 6. Algorithm 4 — Commit-Watermarked Intra-Row Trail C-Store & Pipelined AR Lookahead

### 6.1 Intrinsic Purpose (Why It Exists)
Once Algorithms 1–3 shrink or eliminate `A`/`B` read traffic, two secondary bottlenecks
emerge:
1. **The C-write tail:** On a `1×512×512` decode hit (`T_LA = 64` cycles, `T_LB = 0`,
   `T_MAC ≈ 530` cycles), waiting until `ST_MAC` finishes to write `512` 32-bit outputs
   (`256` 64-bit AXI beats) would add ~260–1,000 serial `ST_STC` cycles — **nearly doubling
   resident latency**.
2. **AR burst address math & stall instability:** Computing next-burst addresses, page/stripe
   boundaries (`dram_burst_fits_stripe`), and remaining beat counts combinationally on the
   `ar_valid` path creates a >60-FO4 cone; conversely, recomputing `ar_id` dynamically while
   `ar_valid && !ar_ready` violates AXI4 §A3.2.1 channel stability.

### 6.2 Conceptual Algorithm & SystemVerilog Implementation
1. **Commit-watermarked intra-row & inter-row trail C-store (`g6lc_ai_gemm_seq.sv:2400-2413, 4112-4340`):**
   - An independent retirement cursor `(stc_i_q, stc_j_q)` trails behind the **committed**
     C-bank watermark `(c_rows_done_q, c_cols_done_q)` (not the issue cursor `i_q/j_q`,
     preventing premature reads of still-in-flight float pipeline results!).
   - Readiness predicate (`:2409-2412`):
     ```systemverilog
     assign trail_ready = stc_i_q < 32'(c_rows_done_q) ||
                          (!n_q[0] && n_q >= 32'(TrailMinCols) &&
                           32'(c_cols_row_q) == stc_i_q &&
                           c_cols_done_q >= stc_j_q + 32'(2 * TrailMinPairs));
     ```
     For wide rows ($n \ge 32$, even $n$ — including `1×512` GPT-2 decode!), as soon as
     `TrailMinPairs = 4` column pairs (`8` elements = `4` 64-bit beats) commit into the
     even/odd C banks (`c_bank = j & (PeLanes-1)`, enabling single-cycle `DualCRead` +
     `WideCStore` 64-bit packing), `ST_MAC` issues AXI `AW`/`W` bursts **concurrently with
     ongoing dot products**. On narrow rows ($n < 32$), `TrailMinCols` suppresses intra-row
     splitting to avoid extra `AW` handshakes, trailing whole rows (`stc_i_q < c_rows_done_q`).
     Result: **`stc_cycles = 0`** across every measured case in §1.2!
2. **3-stage lookahead AR burst planner (`g6lc_ai_gemm_arplan.sv`) + incremental row offsets (`:2425-2435`):**
   - Row byte offsets `ar_a_off_q` and `ar_b_off_q` advance by `stride_a_q`/`stride_b_q`
     additions on row wraps (`0` multipliers, guarded by SVA miter `:2437-2439`).
   - `g6lc_ai_gemm_arplan` pipelines burst sizing across 3 stages (`S1` cursor capture →
     `S2` 4 KiB/stripe `beats_for_rem` cap → `S3` element count & `row_last`) into a
     depth-2 candidate FIFO per operand so `ST_LA`/`ST_LB` pop precomputed `ar_*_pre_{addr,nb,lane}`
     in 1 cycle up to `ar_max_eff` outstanding bursts (`:3868-3879`), holding `ar_hold_slot_q`
     under `!ar_ready` to guarantee strict AXI4 `ARID`/`ARADDR` stability.

---

## 7. Algorithm 5 — Structural 8-FO4 Pipelining Without Throughput or Codec Drift

Reducing cycle count only reduces wall-clock latency ($t = \text{cycles} \times T_{\text{clk}}$)
if $T_{\text{clk}}$ is not degraded by wide reduction trees or control-plane critical paths.
The hyp8 redesign applies five `sv-timing` structural algorithms (`ALGORITHMS-EXPERTS.md`)
that slash combinational depth while keeping steady-state throughput at **1 dot/cycle** and
keeping policy/codec math **100% bit-identical**:

| Module | Unpipelined Bottleneck | hyp8 Structural Algorithm & SV Mechanism | FO4 Screen & Exactness Invariant |
|---|---|---|---|
| **`g6lc_ai_pe_dot_pipe`** (`pe_dot_pipe.sv:21-75`) | 8×8 signed multiply + $\lceil\log_2(2\cdot 512)\rceil = 10$ carry-propagate 32-bit adders in 1 cycle (`~130` FO4) | **Baugh-Wooley nibble-row split + growing-width tree:** `M1` registers raw AND-shifted partial-product rows `pp_lo[0..3]` / `pp_hi[0..3]` (zero carry chain); `M2` sums 4-row halves; `M3` merges `p_lo + (p_hi<<4)`; `T1..Tk` runs 1 adder level/cycle at narrow `(16 + level)` bit-width (`2·Lanes` products $\le 2^{24}$ never overflow before `O1` sign-extend) | `~130 → ~10` FO4; **1 dot/cycle** throughput; bit-identical to `g6lc_ai_pe_dot` (area saved on intermediate tree flops) |
| **`g6lc_ai_pe_dot_float_pipe`** (`pe_dot_float_pipe.sv:49-85`) | `LEVELS=9` serial min-exponent search in `S2` (`~80` FO4) + mantissa align + tree + RNE pack | **Associative boundary rebalance (`A39`, r94/r127-ab):** pre-reduces exponent minima across `2^EXP_GROUP_LEVELS` lanes *in parallel with* `S1`'s per-lane mantissa multiply (hiding half the tree inside `S1`'s slack), leaving `EXP_TAIL_LEVELS` in `S2`; matched `LATENCY = LEVELS + 5` with `pe_dot_pipe` so one sequencer metadata shift register serves both | Latency-neutral rebalance; IEEE-754 RNE block-FP bit-identical (`s2_block_exp_d == ref_min` SVA) |
| **`g6lc_ai_policy_codec`** (`policy_codec.sv:197-210`) | Monolithic `policy_evaluate` feature/hysteresis/successor cone (`149.7` FO4) | **Domain-isolated 3-stage pipeline + 1-in-flight window gate (`H-PT1/H-RL4`):** `f1_*_q` (capture) → `f2_*_q` (vote/dwell/cooldown) → `state_q` (publish), gated by `win_busy = win_q0 \|\| win_q1 \|\| win_q2` on `ready_o`. Holding 1 sample in flight guarantees `state_q` at `f1`/`f2` equals `state_q` at accept — **eliminating 3-way state-forwarding muxes** while `gemm_start` pulses hundreds of cycles apart (`0%` system throughput loss) | `149.7 → 36.90` FO4; **100% bit-exact** per accepted GEMM (`POLICY_DECODE` committed `63×` in §1.3) |
| **`g6lc_ai_policy_steer` + `topology`** (`policy_topology.sv:90-145`) | Serial `i_codec.code_o → policy_topology` evaluation (`178.0` FO4) | **Early parallel candidate preparation (`PL-P2 / H-RL1`, r17):** `policy_steer` runs 3-stage `i_codec` **in parallel** with 5-stage tournament `g6lc_ai_policy_topology` (`tree_q[0..4]` computing `candidates[0..7]` for *all 8 codes* ahead of time via elaboration `ServiceFree` / 17-step shift-add), joining at `publish` via an 8-arm one-hot AND-OR mux | `178.0 → 27.25` FO4; zero variable multipliers/dividers; `!cancel` masks publish strobes cleanly |
| **`g6lc_ai_policy_subcode` & `desc_engine`** (`policy_subcode.sv:459-675`, `desc_engine.sv:264-360`) | Combinational 32×32 / 32×64 products (`96.4` & `111.9` FO4) | **Bounded sequential shift-add (`H-RL4/H-RL6`):** `subcode` time-multiplexes **one** 32×32 `g6lc_ai_mul_seq` across `COST`/`SERVICE`/`TOTAL` with barrel shifts `(rb<<r)+(rb<<c)`, 64-entry `reuse_gain_tab` LUT, `ready_q`/`busy_q` companion flops (`r7/R1`), and fixed `EvaluationCycles=32` accounting; `desc_engine` runs 3 parallel `mul_seq` in `ST_SPAN` | `96.4 → 30.40` & `111.9 → 34.40` FO4; winners & scores **100% bit-identical** to frozen reference |

---

## 8. Algorithm 6 — Gated Storamic Primary-Memory Attachment, Stick Persistence & LiteDRAM Exclusion

### 8.1 Intrinsic Purpose (Why It Exists)
Edge/autonomous and server checkpointed deployments face two system-level memory problems
that conventional volatile DRAM (`LiteDRAM` DDR4) cannot solve alone:
1. **Cold-boot / power-gate weight reload tax:** If an SoC power-gates its memory/compute
   domain between inference bursts, volatile DRAM loses multi-hundred-MB LLM weights,
   forcing slow host/flash VirtIO reloads before the island can execute a single token.
2. **Mutually exclusive memory-controller silicon/simulation closure:** When a target SKU
   backs SoC main memory with **Storamic** (`g6lc_storamic_attach`), co-elaborating or
   compiling `LiteDRAM` (`g6lc_ai_dram_channels`, `g6lc_ai_litedram_wrap`, `litedram_core.v`)
   wastes area, introduces asynchronous PHY/CDC clocks, and risks silent split-brain
   address decoding.

### 8.2 Conceptual Algorithm & SystemVerilog Implementation
- **Compile- and elaboration-gated mutual exclusion (`g6lc_ai_dram_backend.sv:81-112, 422-452`, `g6lc_storamic_soc_cfg_pkg.sv:25-53`):**
  - `if (StoramicEn || StoramicCheckpointEn) begin : gen_storamic` sits at highest priority
    in `g6lc_ai_dram_backend`, binding the SoC/island AXI4 slave port directly to
    `g6lc_storamic_attach` (`ProfileModel` under `+define+G6LC_STORAMIC_MODEL`) while
    holding DDR stripe beat counters at `'0` (`STORAMIC_SOC_FALSE_CAPABILITY`).
  - Under `+define+G6LC_STORAMIC` (`run-hyp-island.sh --storamic`), `gen_need_litedram` is
    compiled out via `` `ifdef G6LC_STORAMIC `` and all LiteDRAM RTL files are stripped from
    the build closure. Any attempt to co-enable `StoramicEn=1` with `G6LC_HAVE_LITEDRAM`,
    `G6LC_AI_DRAM_CLASS1`, `DramClass != 0`, or `NrChannels != 1` triggers an immediate
    elaboration/init `$fatal` (`STORAMIC_BACKEND_CONFLICT`, verified by `storamic_litedram_excl`).
- **4-domain FO4-decomposed AXI4 memory frontend (`g6lc_storamic_axi_memory.sv:139-270`):**
  Applies `sv-timing` `A38` functional state decomposition into four orthogonal state
  machines (`wq` AW/W/B, `rq` AR/R, `mq` `MIdle → MGrant → MResponse` seam arbiter, and
  `sq` 33-bit epoch/sequence allocator with byte-lane saturation `gen_alloc_base_lane`),
  paired with narrow extracted `g6lc_storamic_axi_lanes` and `g6lc_storamic_axi_req_check`
  submodules (replacing 144-FO4 65-bit combinational cones) so out-of-window accesses
  deterministically retire with AXI `SLVERR` (`2'b10`) without touching storage.
- **Atomic dual-bank non-volatile checkpointing (`g6lc_storamic_sim_mem.sv:96-171`):**
  Implements `ST-025` stick-level `ScanIdle / ScanSave / ScanRestore / ScanClear` over an
  inactive/active dual-bank checkpoint store (`checkpoint_bank_q`). A `save_i` pulse copies
  live `i_sram` weights into the inactive checkpoint bank and atomically flips publication
  on completion (a mid-save `power_cut_i` aborts publication and preserves the prior valid
  checkpoint); `power_cut_i` zeros volatile RAM (`ScanClear`); `restore_i` streams the
  committed image back into `i_sram`, allowing the AI island to resume bit-exact GPT-2
  decode immediately upon `restore_done_o` (§1.1).

---

## 9. Multiplicative Composition Summary

The >60× headline reduction is not a single trick — it is the **orthogonal composition** of
five exact layers across `ai-tensor`, `g6lc_ai_island_top`, and `g6lc_storamic_attach`:

1. **Host capability & recipe lowering (`ai-tensor`):** `int8-dynamic` K-group-128 blocks +
   `FP16` `accmode=01` `lm_head` shrinks model weight bytes to **`0.369×`** (`3.68×` fewer
   measured Storamic read beats, `0.999999` logit cosine) while `va_panels` cuts layers to
   exact bank/slot boundaries.
2. **Shift-addressed flat panels (`pitch_sh_q`):** turns `AccTileK` into a byte capacity so
   wide-K panels fit in a single job and single residency key with zero-multiplier addressing.
3. **Dual-slot exact weight residency (`ReuseBSlots=2`):** eliminates 100% of `ST_LB`
   external weight reads (`32,768 → 0` B beats) across autoregressive tokens, delivering
   **`70.92×`** single-panel and **`60.07×`** dual-half-panel measured RTL speedups on
   Storamic.
4. **Watermarked intra-row trail C-store + 3-stage AR lookahead:** overlaps output writeback
   with `ST_MAC` (`stc_cycles = 0`) and saturates read bursts on cold loads.
5. **8-FO4 structural pipelining + Storamic ST-025 persistence:** keeps `pe_dot_pipe`,
   `pe_dot_float_pipe`, and the `policy_*` plane on short register-to-register cones at 1
   dot/cycle while preserving resident weights across power cuts without LiteDRAM.
