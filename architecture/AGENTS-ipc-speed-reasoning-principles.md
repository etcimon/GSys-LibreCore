# Core & Memory IPC Speed-Reasoning Principles — Probabilistic Bottleneck Attribution, Common Denominators and Bounded Redesign Heuristics

**Status: methodology and architectural reasoning scaffold, not RTL.**
This document extends [`../AGENTS-rt-learning-philosophy-AGI.md`](../AGENTS-rt-learning-philosophy-AGI.md),
[`AGENTS-g6lc-opensbi-dev-heuristics.md`](AGENTS-g6lc-opensbi-dev-heuristics.md),
[`l2-l3-cache/memory-parallelism-parametering.md`](l2-l3-cache/memory-parallelism-parametering.md) and
[`RTL-PIPELINE-PLANS.md`](RTL-PIPELINE-PLANS.md) into a structured discipline for diagnosing,
extrapolating and resolving throughput (`IPC`) and latency bottlenecks across the LibreCore (`G6LC` /
`hyp8` / `hyp8_mc`) SystemVerilog codebase.

Per [`README.md`](README.md), nothing in `architecture/` is compiled or included in any flist. All
behavioral changes remain subordinate to [`../AGENTS.md`](../AGENTS.md) §0 (SoC / tape-out prime
directive: `G6LCCfg` / `HypCfg` parameterization, 8-FO4 timing discipline, `always_ff`/`always_comb`
cleanliness, licensing, and lockstep verification).

**North star:** locate the binding min-cut rate and recurrence law from counter-verified duty cycles,
lift local fixes to their generic structural common denominator, and never mistake an unbinding local
knob or an unmatched instrument parameter for architectural throughput progress.

---

## 0. Scope, sources and epistemic contract

| Lens | Source | Structure adapted for IPC & speed |
|---|---|---|
| Epistemic discipline | [`../AGENTS-rt-learning-philosophy-AGI.md`](../AGENTS-rt-learning-philosophy-AGI.md) | `PROPOSITION`, `SEGMENT CARD`, `THOUGHT`, `PATTERN CARD`, `JUDGEMENT`; relational observation; conditional transfer |
| Width & early detection | [`AGENTS-g6lc-opensbi-dev-heuristics.md`](AGENTS-g6lc-opensbi-dev-heuristics.md) | Archetype lift (`witness` $\neq$ `spec`), blame locality, executable red-line contracts |
| Series-cap algebra | [`l2-l3-cache/memory-parallelism-parametering.md`](l2-l3-cache/memory-parallelism-parametering.md) | Coupled series concurrency caps, Little's-Law floor, consumption-frontier invariant |
| Stage / cone partitioning | [`RTL-PIPELINE-PLANS.md`](RTL-PIPELINE-PLANS.md) | Initiation interval vs latency, reservation conservation (`reserved_next`), recurrence choices |
| Engineering prime directive | [`../AGENTS.md`](../AGENTS.md), [`../AGENTS-coding-philosophy.md`](../AGENTS-coding-philosophy.md) | Correctness before performance, `G6LCCfg`/`HypCfg` gating, 8-FO4 budget, RVFI/PMU observability |

**Calibration rule (per `AGENTS-rt-learning-philosophy-AGI.md` §7 & §11):**
Distinguish three quantities that must never be conflated:
1. **Measured regime duty-cycle shares** $P_w(B_k) = C_{w,k} / C_w \in [0, 1]$ from hardware/sim census
   counters (`[fe-supply]`, `[disp-supply]`, `[stall-census]`, `[mc_cache]`, `[mc_hub]`) on a named
   workload $w$ and frozen model identity.
2. **Instruction-mix / event conditional frequencies** $\pi_w(c) = N_{w,c} / N_{\text{ret},w}$ (e.g.
   compressed fraction $\pi_{\text{RVC}}$, taken-CF frequency $\pi_{\text{CF}}$, true-dependency chain
   density $\pi_{\text{dep}}$, L1/L2 miss or write-through store density $\pi_{\text{mem}}$).
3. **Provisional ordinal heuristic priorities** used to order engineering investigations when workload
   priors vary across deployments. Do not present ordinal workflow priorities as calibrated probabilities.

---

## 1. Probabilistic contribution model of IPC in a staged OoO pipeline

### 1.1 Coupled min-cut rate and additive CPI decomposition

A superscalar out-of-order core with decoupled queues (`FTQ` $\to$ `instr_queue` $\to$ `id_stage`
$\to$ `cfifo/pq/grp_q` $\to$ `g6lc_iq` $\to$ `IRO/EX/LSU` $\to$ `ROB/scoreboard/commit`) is an open
fork-join queueing network bounded by finite token pools (`NR_SB_ENTRIES`, `RobEntries`, `PrfEntries`,
`CF_CAP`, `IFifoDepth`, `NrLoadBufEntries`, `LsqStoreEntries`, `WTRK_DEPTH`, `MSHR_DEPTH`).

Over any steady-state interval of $N_{\text{ret}}$ retired instructions and $C$ cycles, sustained
throughput is governed simultaneously by two dual laws:

1. **Throughput min-cut bound (bandwidth-dominated regimes):**
   $$\text{IPC}_{\max}(\pi) \le \min_{s \in \mathcal{S}} \frac{W_s(\pi)}{\text{II}_s(\pi)}$$
   where $W_s(\pi)$ is stage $s$'s effective useful instructions per transfer for instruction mix $\pi$,
   and $\text{II}_s(\pi) \ge 1$ is its initiation interval in cycles per transfer. Raising $W_{s_1}$ or
   lowering $\text{II}_{s_1}$ while another stage $s_2$ has $W_{s_2}/\text{II}_{s_2} < W_{s_1}/\text{II}_{s_1}$
   transfers occupancy from upstream starvation (`starve`) to downstream backpressure (`backp`, `noq`,
   `cfifo`, `slots`, `held st_sb`) with **sub-proportional or zero net $\Delta\text{IPC}$**.

2. **Recurrence / Little's-Law bound (latency- and credit-dominated regimes):**
   For any feedback loop $r$ carrying token capacity $N_r$ across round-trip latency $L_r$ at per-instruction
   event probability $\pi_r$:
   $$\text{IPC}_{\text{rec},r}(\pi) \le \frac{N_r}{\pi_r \cdot L_r}$$
   - For a serial data-dependency chain ($N_r = 1$ live link per chain, $\pi_{\text{dep}} \to 1$),
     $\text{IPC} \le 1 / L_{\text{wake}\to\text{use}}$.
   - For branch misprediction recovery ($N_r = 1$ control stream, mispredict rate $\pi_{\text{misp}}$,
     refill + drain penalty $L_{\text{misp}}$), $\text{CPI}$ pays $\pi_{\text{misp}} \cdot L_{\text{misp}}$.
   - For non-aliasing write-through stores or demand cache misses across a series of $M$ trackers/queues,
     effective concurrency is $N_{\text{eff}} = \min_{m \le M} N_m$, so
     $\text{IPC}_{\text{mem}} \le \min\!\big(\frac{\min_m N_m}{\pi_{\text{mem}} L_{\text{mem}}},\; \frac{1}{\pi_{\text{mem}} \text{II}_{\text{sink}}}\big)$.

Combining both views yields the **probabilistic CPI attribution identity** used to rank RTL changes:

$$\text{CPI}(w) = \underbrace{\frac{1}{W_{\text{retire/issue}}(w)}}_{\text{structural width floor}}
  + \underbrace{P_w(\text{FE-starve} \wedge \neg\text{backp}) \cdot \bar{c}_{\text{FE}}}_{\text{I\$ II, fetch width, CF bubble}}
  + \underbrace{P_w(\text{DISP-gate} \wedge \neg\text{IQ-full}) \cdot \bar{c}_{\text{DISP}}}_{\text{decode/rename/grp\_q II \& credits}}
  + \underbrace{P_w(\text{IQ-dep-wait}) \cdot \bar{c}_{\text{WAKE}}}_{\text{wakeup/arb/false-RAW}}
  + \underbrace{P_w(\text{MEM/CMT-hold}) \cdot \bar{c}_{\text{MEM}}}_{\text{STQ/RTAB/L2/sink/port-0}}$$

### 1.2 Measured probabilistic contribution shift (`hyp8` / `hyp8_mc` campaign)

Every row below compares fixed checked work (`ret` identical up to predictor-shadow retirement telemetry)
across two waves of coupled RTL optimizations in `hyp_redesign_core_8fo4` — **Wave 1** (`P0..P3`: `wr_fifo`,
`READ_LB`, `FeNextlineTagged` + `!ov2_valid_o`, `IqEarlyWake` at `iss_pop`, `MultiAluWbEn` `NrWbPorts=7`,
symmetric `NrCommitPorts=4`) and **Wave 2** (`+ N1` `grp_q` `II=1` cut-through reload, `+ N3` post-`ov2`
epoch re-arm & continuous `II=1` `g6lc_loop_buffer`, `+ SB=64` scalar scoreboard, and matched
`SOFT_LADDER_BUILD_VLT_ARGS=-GDramLatency=80` on `hyp8-ipc2-mc-lat80b`):

| Workload ($w$) | Dominant $\pi_w$ signature | Baseline IPC (`hyp8-earlyb8-lat80`) | Wave-2 IPC (`hyp8-ipc2-scalar` / `hyp8-ipc2-mc-lat80b` @ `lat=80`) | Speedup | Primary regime shift observed in census |
|---|---|---|---|---|---|
| `mc_nopshort` | Short 48 B RVI loop ($\pi_{\text{RVC}}=0$, $\pi_{\text{CF}}=0.083$) | `0.5129` (`46,829` cy) | **`1.9058` / `1.8448`** (`12,602` / `13,019` cy) | **`3.72×` / `3.60×`** | `noftq`: `4,030` $\to$ `14–30`; `hlbuf`: `0` $\to$ **`11,997–12,000`** (`acc` dropped to `65–115`!); `cfifo`: `3,996` $\to$ **`0`**; `5,983/6,034` (`99.2%`) 4-wide retire cycles |
| `mc_aluind` | Short 40 B RVI ALU loop ($\pi_{\text{RVC}}=0$, $\pi_{\text{CF}}=0.10$) | `0.4557` (`21,986` cy) | **`1.5203` / `1.4751`** (`6,590` / `6,792` cy) | **`3.34×` / `3.24×`** | `noftq`: `2,030` $\to$ `14`; `hlbuf`: `0` $\to$ **`5,018–5,019`** (`acc=59`); `cfifo`: `2,000` $\to$ **`0`** |
| `mc_aluunroll` | Medium RVI ALU loop ($\pi_{\text{CF}}=0.029$, >64 B body) | `0.7077` (`19,244` cy) | **`1.2320` / `1.1690`** (`11,054` / `11,650` cy) | **`1.74×` / `1.65×`** | `cfifo=0`, `backp=0–1` (`0.0%` backend stall!); 100% pure `64b / 1.5 cy = 1.33` RVI I\$-line fetch bound |
| `mc_aluflat` | Long straight-line RVI ALU ($\pi_{\text{CF}}\approx 0.005$) | `0.8601` (`23,508` cy) | **`1.2329` / `1.1623`** (`16,400` / `17,395` cy) | **`1.43×` / `1.35×`** | Eliminated `ss_raw` false arch-RAW stalls + `cfifo` (`4,978` $\to$ `0`, `backp=0`); pure 64b RVI I\$ supply bound |
| `mc_nopstream4` | Straight-line 32-bit RVI stream ($\pi_{\text{RVC}}=0$) | `~1.000` | **`1.2958` / `1.2689`** (`46,779` / `47,771` cy) | **`1.30×` / `1.27×`** | `cfifo`: `15,200` $\to$ **`0`** (`backp=0–1`); exact match to $\frac{2\text{ RVI}}{1.5\text{ cy}} = 1.33\text{ IPC}$ (`READ->READ_V->READ_LB`) |
| `mc_nopstream2` | Straight-line 16-bit RVC stream ($\pi_{\text{RVC}}\approx 0.99$) | `1.7270` (`35,099` cy) | **`2.5309` / `2.4599`** (`23,951` / `24,642` cy) | **`1.47×` / `1.42×`** | `NrCommitPorts=4` + `MultiAluWbEn` + `SB=64` + `N1` (`cfifo=0`, scalar `backp=0`; MC **`11,537` 4-wide retire cycles**) |
| `mc_depchain` | Pure serial `ADD->ADD` chain ($\pi_{\text{dep}}\approx 0.90$, $N_r=1$) | `0.1356` (`29,637` cy, `9.01` cy/link) | **`0.2047` / `0.2008`** (`19,634` / `20,017` cy, `6.00` cy/link) | **`1.51×` / `1.48×`** | `IqEarlyWake` at `iss_pop` cut deterministic link latency `9.0` $\to$ `6.0` cy (`iq=17,917`, `cfifo=0`) |
| `st_stream` | Sequential write-through `SD` loop (`150k`-cy window @ `DramLatency=80`) | `0.0492` @ `lat=80` (`1,822` `aw_fire`, `81.0` cy/st) | **`0.3317` @ `lat=80`** (`12,416` `aw_fire`, `12.08` cy/st; `0.5685` @ `lat=0`) | **`6.74×` @ `lat=80`** | `wr_fifo` (`Depth=64`) + `L2EarlyBEn` + `L2WriteTrackDepth=16` unlocked overlapped DRAM writes (`81.0` $\to$ `12.08` cy/st at `lat=80`) |
| `mc_l2_write_read` | 64 KiB write-then-read-back (`ITER=1`, `tohost=1` checked @ `DramLatency=80`) | `0.0645` @ `lat=80` (`174,924` cy) | **`0.1092` @ `lat=80`** (`103,365` cy; `20,336` cy @ `lat=0`) | **`1.69×` @ `lat=80`** | Saved **`71,559` cycles** (`100%` of write-drain serialization eliminated; remaining `~83k` cy is `1,000` dependent L3 read misses $\times$ `80` cy) |

**Why single changes previously looked non-proportional:**
- Widening `NrIssuePorts` to `8` and `NrALUs` to `4` in baseline `hyp8_mc` yielded only `0.45–0.86` RVI
  IPC because **four upstream/downstream gates bound in series at $\le 1.0–2.0$ IPC**: (a) I\$ `READ ->
  READ_V` (`1.0` RVI/cy), (b) untagged next-line squelch + loop-buffer self-flush (`~11`-cy loop-end
  penalty), (c) `ss_raw` false arch-name stalls + port-0 `ALU0` hogging + `2` ALU WB ports, and (d)
  `NrCommitPorts = 2`.
- Conversely, once P1–P3 lifted execution and retirement capacity to `4` ALU/cy + `4` commits/cy (`2.496`
  IPC proven on RVC!), all four RVI compute benchmarks converged tightly onto **`1.15–1.295 IPC`** —
  revealing the *next* exact structural asymptote ($\frac{64\text{b fetch}}{32\text{b RVI} \times 1.5\text{ cy/win}} = 1.33\text{ IPC}$, coupled with `grp_q` `II=2` in `g6lc_ooo_dispatch.sv`).

---

## 2. Seven generic common denominators (structural archetypes of speed loss)

Across `core/` and `corev_apu/`, seemingly unrelated performance bottlenecks reduce to **seven generic
structural denominators**. Extrapolating through these denominators converts one-off point fixes into
systematic module-level redesign rules.

### GCD-1 · Empty-before-reload state handshakes (`II > 1` ping-pong)
- **Mechanism:** A buffer or FSM gates reload on `state_q == EMPTY` rather than `empty || consume_now`,
  inserting dead turnaround cycles even when upstream work and downstream space both exist.
- **SV loci & status:**
  - `core/cache_subsystem/g6lc_icache.sv:492,595`: `READ -> READ_V` cost 2 cycles per 64-bit window.
    `READ_LB` (`IcacheLineBufEn`) reduced sequential 128-bit line pairs from `4` cycles to `3` cycles
    (`1.50` cy/win), still paying `1` `READ` cycle per 16 B line because SRAM tag/data read for line
    $L+1$ is not overlapped with `READ_LB` of line $L$'s upper half.
  - **`core/ooo/g6lc_ooo_dispatch.sv:848,1002` (NEXT HIGH-LEVERAGE TARGET):**
    `head_empty = (grp_v_q == '0')` and `head_load = head_empty && (select_tail || ren_pub) && ...`
    forbid loading the next renamed group on the `grp_consume` (`grp_go && grp_done`) clock edge. Every
    buffered group in `pq_*_q` therefore suffers `II = 2` (`grp_v_q` active $\to$ `grp_v_q == '0'` bubble
    $\to$ `head_reload`), directly producing `cfifo = 15,200` / `grpv = 15,200` on `mc_nopstream4`.
  - `corev_apu/l2_cache/g6lc_l2_top.sv` & `corev_apu/axi_mem_if/src/axi2mem.sv:170`: single-transaction
    FSMs (`~25` cy/miss in L2; `~10` cy/line in `axi2mem`).
- **Generic redesign transformation:** Replace `load = is_empty && src_valid` with elastic cut-through /
  skid reload `load = (is_empty || (grp_go && grp_done)) && src_valid`, advancing `rvfi_issue_pointer_i`
  by `cons_lanes` (`issue_pointer_q + cons_lanes`) on same-edge reload so `trans_id` assignment remains
  exact without lengthening the 8-FO4 cone (precompute `ptr + k` muxed by registered `grp_lane_cnt_q`).

### GCD-2 · Sub-line / sub-array granularity truncation (stranded physical width)
- **Mechanism:** Hardware pays the area, power and SRAM/FU activation cost of a wide physical structure
  $W_{\text{phys}}$, then narrows a boundary to $W_{\text{narrow}} < W_{\text{phys}}$ and re-traverses
  the pipe for the discarded lanes.
- **SV loci & status:**
  - `core/cache_subsystem/g6lc_icache.sv` $\leftrightarrow$ `core/fetch_B/frontend.sv` $\leftrightarrow$
    `core/fetch_B/instr_queue.sv`: `ICACHE_LINE_WIDTH = 128` bits (4 RVI / 8 RVC instructions), while
    `FETCH_WIDTH = 64` bits (`INSTR_PER_FETCH = 4` halfwords = **at most 2 RVI instructions/cycle**),
    even though `hyp8_mc` already instantiates **`NrIssuePorts = 8`** decoders (`id_stage.sv:735`),
    8 rename lanes (`g6lc_rename.sv`), and 8 IQ banks (`g6lc_iq.sv`)!
  - `core/alu_wrapper.sv` $\leftrightarrow$ `core/ex_stage.sv`: `NrALUs = 4` were instantiated while only
    2 writeback paths existed (`MultiAluWbEn` resolved this by exposing `xalu_wb` ports `4..6`).
  - `core/commit_stage.sv`: `NrCommitPorts = 2` truncated an 8-wide core (`NrCommitPorts = 4` resolved
    non-store retirement up to 4/cycle).
- **Generic redesign transformation:** Match fetch/realign/queue parcel width to `ICACHE_LINE_WIDTH = 128`
  (`FETCH_WIDTH = 128`, `INSTR_PER_FETCH = 8` for `hyp8_mc`), raising peak RVI supply from `2.0` to
  `4.0` RVI instructions/cycle (`8.0` RVC/cycle) to feed the already-existing 8-wide decode/rename/IQ.

### GCD-3 · Coarse / unrenamed hazard & credit proxies (false serialization)
- **Mechanism:** A stall, steering or backpressure signal tests a conservative structural proxy (an
  unrenamed register index, lane-0 position, downstream response completion, or global speculation flag)
  instead of the exact resource or data-flow conflict.
- **SV loci & status:**
  - `core/issue_read_operands.sv:1305`: `ss_raw[p]` tested architectural `rs1/rs2 == rd` without gating
    on `oa_en[p]` (`!(OoOEn && ooo_renamed)`), causing false WAW/WAR stalls on renamed ports `1..7`
    (*fixed*).
  - `core/issue_read_operands.sv:658` & `core/ooo/g6lc_flu_reserve.sv:109`: `p != 0` forced port-0
    `LAT_ALU_LOW` onto `ALU0`, blocking `CTRL_FLOW`/`CSR`/`AES`/`MULT` on ports `1..7` (*fixed via
    `MultiAluWbEn`*).
  - `corev_apu/tb/g6lc_tb_dram_latency.sv:146`: holding `mst.b_ready` low until deadline serialized
    single-FSM `axi2mem` writes behind `DramLatency` (*fixed via `wr_fifo`*).
  - `core/fetch_B/frontend.sv:694`: gating `i_lbuf.fill_valid_i` with `~spec_req` conflated in-flight
    branch speculation (`speculative_d`) with FDIP prefetch (`want_pf_q`), permanently starving loop-buffer
    capture inside any loop with an unresolved back-edge (*fixed*).

### GCD-4 · Late feedback closure across staged recurrences
- **Mechanism:** Deepening a pipeline for 8-FO4 frequency (`DecodeStages=3`, `RenameStages=3`,
  `IqArbStages=2`, `AluStages=3`, `WbCaptureStages=1`) multiplies the cycle count of every control and
  wakeup loop closed at the end of the pipe.
- **SV loci & status:**
  - **Control recurrence (`frontend`):** Untagged `g6lc_fe_nextline` + compiled-out `CHK_TAGGED_BTB`
    under `TAGE_LITE && BPIndirectEn` forced every direct loop branch onto late Stage-S `ov2` (`~5` cyc
    redirect bubble). `FeNextlineTagged` closed the 1-cycle fetch-cursor loop safely with Stage-S
    `fallthrough_override` + `resolve_train` straddle guard (*landed*, `2.25×–2.56×` loop speedup).
  - **Data-dependency recurrence (`g6lc_iq` $\leftrightarrow$ `ex_stage`):** Waiting for `wb_valid_i` +
    registered `rsX_rdy` cost `9` cycles/link. Waking at `iss_pop` (`IqEarlyWake`, guaranteed stall-free
    post-IRO acceptance aligned to `g6lc_prf` step-2 write-through bypass) cut `9 -> 6` cycles/link
    (*landed*, `+50%` `mc_depchain`).
  - **Next extrapolation (`6 -> 3..4` cycles/link):**
    1. `IqArbStages = 1` (`-DG6LC_HYP8_ARB1`, `6 -> 5` cyc/link) once `g6lc_iq_arb` tournament cone is
       tree-balanced within FO4 budget;
    2. Speculative wakeup at `take_grant` (`T+0` instead of `T+2`) for `LAT_ALU_LOW`, routed directly to
       `alu.sv`'s **already-implemented** `fwd_a_i / fwd_b_i` (`result_d / result_q / result3_q`,
       `core/alu.sv:119-128`) whenever `WbReserve` + dedicated `xalu` ports guarantee zero `iss_q` stall
       (`6 -> 3..4` cyc/link = `2.25×–3.0×` dependent-chain IPC!).

### GCD-5 · Coupled series concurrency caps ($N_{\text{eff}} = \min_m N_m < \lambda L$)
- **Mechanism:** Token-bounded queues in series saturate at the smallest Little's-Law ratio $N_m / L_m$.
  Single-parameter ablations produce `0%` gain when another cap in the chain still binds, tempting false
  rejection of necessary capacity increases.
- **SV loci & status:**
  - **Core window (`instr_queue` $\to$ `CF_CAP=6` $\to$ `NR_SB_ENTRIES` $\to$ `RobEntries`):**
    On `mc_nopstream2`, `NR_SB_ENTRIES = 32` (`g6lc64_hyp8`) saturated `sb_free_cnt` (`slots = 19,433`,
    IPC `1.674`), whereas `NR_SB_ENTRIES = 64` (`g6lc64_hyp8_mc`) jumped to **`2.496 IPC`**. Raising
    scalar `G6LCConfigNrScoreboardEntries` to `64` (`PrfEntries = 128`) lifts that scalar ceiling.
  - **Load-miss MLP (`NrLoadBufEntries` $\to$ `rtabEntries=4` $\to$ `DcacheMshrDepth` $\to$ `L2MshrDepth`
    $\to$ `g6lc_l2_top`):** Documented in [`l2-l3-cache/memory-parallelism-parametering.md`](l2-l3-cache/memory-parallelism-parametering.md) —
    requires pipelining `g6lc_l2_top` hit/fill service alongside `rtabEntries` exposure in `G6LCCfg`.
  - **Store-drain MLP (`LsqStoreEntries` $\to$ `store_buffer` $\to$ `hpdcache_wbuf` $\to$ `L2WriteTrackDepth`
    + `L2EarlyBEn` $\to$ DRAM B-FIFO):** Even at `dram_latency=0`, `st_stream` retires `1` store per
    `7.04` cycles (`0.568 IPC`) because each non-coalesced 8 B `SD` traverses `hpdcache_wbuf` $\to$ hub
    $\to$ `g6lc_l2_top` as a separate write transaction (`aw_fire = 21,310` for `21,312` `SD`s!).
    **Enabling sequential write-combining / coalescing in `hpdcache_wbuf` (`8 × 8 B = 64 B` per `aw_fire`)
    reduces hub/L2/DRAM AW pressure by `8×`**, unlocking `>1.5–2.0 IPC` on streaming stores!

### GCD-6 · Fast-path / slow-control transit inversion (1-cycle leakage)
- **Mechanism:** Accelerating a data/supply path (`2 -> 1` cycle) allows younger items to overtake a
  registered redirect, epoch update, or trace sideband that previously relied on the slower cadence.
- **SV loci & status:**
  - `core/frontend/g6lc_fe_override.sv:215`: `READ_LB` delivered `W1` 1 cycle after `W0`, reaching
    Stage S before `ov2` incremented `fe_epoch` at `T+2`; fixed by qualifying `s_live` with `!ov2_valid_o`.
  - **`core/frontend/g6lc_loop_buffer.sv:338` (NEXT TARGET):** On cold loop iteration 1, `short_back`
    sets `capturing_q <= 1, arm_epoch_q <= epoch_0` at Stage S (`T`), then `ov2` increments `fe_epoch`
    to `epoch_1` at `T+2`. Because `capturing_q` remains `1` while `arm_epoch_q (epoch_0) != epoch_1`,
    subsequent iterations neither re-arm (`!capturing_q` is false) nor hit (`arm_epoch_q == epoch_i` is
    false)! **Fix:** reset/re-arm `capturing_q` whenever `capturing_q && (arm_epoch_q != epoch_i)` (or
    stamp `arm_epoch_d = epoch_i + 1` when arming on an `ov2`-triggering cold back-edge).
  - `third_party/core/g6lc_rvfi.sv:1234`: `DISPPIPE` decoupled `capture_pop` from `issue_pointer`,
    requiring explicit `paddr_valid` clear on `commit_ack` (*fixed*).

### GCD-7 · Port-0 asymmetric residuals in a symmetric multi-issue pipe
- **Mechanism:** Auxiliary datapaths or retirement rules remain hardcoded to lane `[0]` after primary
  issue/execute/commit paths are widened to `NP` / `NrCommitPorts`.
- **SV loci & status:**
  - `core/issue_read_operands.sv:2270`: `orig_instr_aes_bits` sampled `orig_instr_i[0]` even when `AES`
    issued on lane `p > 0` (*caught by `hyp8_zkn_kat` and fixed*).
  - **Remaining port-0 serialization (`core/commit_stage.sv`, `core/load_store_unit.sv`):**
    - `STORE` commits exclusively on port `0` (`held st_sb` stalls ports `1..3` whenever two stores sit
      close together, and `commit_stage` halts behind port-0 `store_buffer` drain).
    - `lsu_valid_i` is one-hot (`1` load or store issued per cycle across all 8 issue ports), capping
      load/store-dense kernels (`mc_loadhit` `0.251 IPC` with `iq=37,458`, `notissued ld=12,299`).
      Splitting **1 Load AGU + 1 Store AGU** (dual LSU issue into `load_unit` + `store_unit` in parallel)
      doubles memory-instruction issue bandwidth without duplicating the L1 tag array when stores push
      into `store_buffer` while loads probe L1 D\$!

---

## 3. Propositions for IPC & speed reasoning (`IPC-P1` – `IPC-P8`)

Modeled on `RT-P1..RT-P8` in [`../AGENTS-rt-learning-philosophy-AGI.md`](../AGENTS-rt-learning-philosophy-AGI.md):

```text
PROPOSITION IPC-P1 · Rate and latency are distinct obligations
  CLAIM     Throughput (IPC) is bounded by min_s(W_s / II_s) AND min_r(N_r / (pi_r * L_r));
            widening W without lowering II or L*pi moves queues from starve to backp.
  EVIDENCE  8-issue hyp8_mc stayed at 0.45-0.86 RVI IPC until I$ II, tagged nextline,
            early wakeup, 4-ALU WB and 4-port commit moved together; RVI then pinned at
            1.29 IPC on FETCH_WIDTH=64 (2/1.5=1.33) + grp_q II=2.
  REQUIRES  Compute both the bandwidth ceiling W_s/II_s and Little's-Law ceiling N_r/(pi_r*L_r)
            before predicting a speedup from width or depth.
  FORBIDS   Adding issue lanes, ROB entries or MSHRs without naming the currently binding term.
  FEEDS     IPC-H1, IPC-H2, IPC-T1

PROPOSITION IPC-P2 · Top-parameter and runtime provenance are part of the benchmark
  CLAIM     An A/B cycle or IPC comparison is valid only when build-time top parameters
            (e.g. DramLatency), clock-hold masks and checked work match across arms.
  EVIDENCE  Passing HYP8_BUILD_VLT_ARGS instead of SOFT_LADDER_BUILD_VLT_ARGS built
            hyp8-ipc1-mc-lat80 with dram_latency=0; [mc_cache] exposed dram_latency=0
            immediately, separating the 7.04 cy/st structural floor from lat=80 behavior.
  REQUIRES  Verify active parameter echoes in the simulation log (dram_latency=, CFG, ret=).
  FORBIDS   Comparing cycle counts across runs whose echoed hardware parameters differ.
  FEEDS     IPC-H1, IPC-T1

PROPOSITION IPC-P3 · Coupled series caps mask valid mechanisms under single-axis tests
  CLAIM     A zero-gain ablation on cap A neither refutes A nor proves A unneeded if
            series cap B currently clamps the same flow below A's threshold.
  EVIDENCE  L2EarlyBEn + L2WriteTrackDepth=8/16 measured 1.00x on st_stream while
            g6lc_tb_dram_latency serialized mst.b_ready; NrCommitPorts=4 measured 1.674 IPC
            on scalar SB=32 (slots=19,433) vs 2.496 IPC on MC SB=64.
  REQUIRES  Inspect the occupancy/grant-ratio chain across all series resources before
            discarding a non-improving component change.
  FORBIDS   Deleting a sound local throughput mechanism solely because a downstream cap bound.
  FEEDS     IPC-H3, IPC-T3

PROPOSITION IPC-P4 · Fast-path shortcuts owe a transit-order and epoch audit
  CLAIM     Reducing latency or II on a supply path can deliver younger tokens before a
            registered control/redirect/observer state has settled.
  EVIDENCE  1-cycle READ_LB delivered W1 into Stage S while W0's ov2_valid_o was still
            queued for g6lc_fe_redirect (hyp8_csr_flush_skip & mc_branchy regressions,
            repaired by gating s_live with !ov2_valid_o).
  REQUIRES  Trace T+0, T+1, T+2 arrival of fast-path items against every redirect, kill,
            epoch and RVFI sideband.
  FORBIDS   Assuming epoch equality alone squashes in-flight stages during a multi-cycle redirect.
  FEEDS     IPC-H4, IPC-T4

PROPOSITION IPC-P5 · Symmetric multi-issue requires symmetric sideband ownership
  CLAIM     Steering instructions off lane 0 exposes every sideband that implicitly read
            lane [0] instead of the active functional-unit lane.
  EVIDENCE  MultiAluWbEn let Port-0 ADD use xalu[0] and Port-1..3 issue AES; hyp8_zkn_kat
            failed immediately because orig_instr_aes_bits sampled orig_instr_i[0] only.
  REQUIRES  Grep every [0] index in IRO, EX, LSU, CSR, commit and RVFI when widening steering.
  FORBIDS   Expanding FU issue eligibility without auditing auxiliary operand/imm/PC latches.
  FEEDS     IPC-H5, IPC-T5

PROPOSITION IPC-P6 · Speculative or early wakeup requires stall-free producer determinism
  CLAIM     Waking a consumer k cycles before writeback is sound iff the producer's remaining
            transit to PRF/bypass visibility is an invariant constant (or transitive replay exists).
  EVIDENCE  Waking at iss_pop (after IRO issue_ack_o) guaranteed exact T+3/T+4 PRF bypass
            alignment across all stalls, flushes and 13/13 architectural smokes.
  REQUIRES  Anchor early wakeup to an irrevocable acceptance edge (or pair pre-ack wakeup
            with explicit stall-cancel / replay).
  FORBIDS   Enabling blind speculative countdowns upstream of an unreserved structural stall.
  FEEDS     IPC-H6, IPC-T2

PROPOSITION IPC-P7 · Frequency (FO4) and IPC form a product; neither may silently raid the other
  CLAIM     Real execution speed is Instructions/Second = IPC * F_clk; a change that gains
            +10% IPC by adding +40% FO4 to the critical path is a net speed regression.
  EVIDENCE  g6lc_iq_arb ARB1 saves 1 cycle/dep-link (+17% depchain IPC) at +22.1 FO4
            (32.2 -> 54.3 FO4), whereas iss_pop IqEarlyWake saved 3 cycles/dep-link (+51%)
            from registered flops within the 8-FO4 budget.
  REQUIRES  Prefer zero-FO4 registered bypass/preload/parallel-port mechanisms before
            collapsing pipeline stages; gate stage-collapse behind HypCfg opt-ins.
  FORBIDS   Unconditional combinational bypasses across module boundaries in hyp8 RTL.
  FEEDS     IPC-H7, IPC-T6

PROPOSITION IPC-P8 · Equivalence oracles must co-evolve with microarchitectural invariants
  CLAIM     Simulation-only translate_off reference models encode the old policy's assumptions
            and are first-class citizens of any redesign.
  EVIDENCE  flu_oracle in g6lc_flu_reserve.sv:248 encoded p!=0 for LAT_ALU_LOW, firing at
            cycle 307; g6lc_rvfi.sv:281 encoded 4 WB ports and sticky paddr_valid.
  REQUIRES  Audit all translate_off assertions/oracles in every modified and observer module.
  FORBIDS   Disabling assertions to pass; update the reference formula to the new contract.
  FEEDS     IPC-H8, IPC-T7
```

---

## 4. Thought patterns & heuristics for speed optimization

### 4.1 Speed analysis segment card

```text
IPC SEGMENT CARD
  BOTTLENECK HYPOTHESIS  Which min-cut rate W_s/II_s or recurrence N_r/(pi_r*L_r) currently binds?
  WORKLOAD ENVELOPE      Benchmark(s), instruction mix pi, working-set tier (L1/L2/L3/DRAM), DramLatency.
  INSTRUMENT CHECK       Model SHA, echoed top params (dram_latency, CFG), exact retired count ret.
  CENSUS VECTOR          [fe-supply] (acc, rsp, dblk, noftq, noq, hlbuf),
                         [disp-supply] (capture, starve, backp, cfifo, grpv, iq, rob, ren, slots),
                         [stall-census] (ipc, ack_full, empty, notissued, held, rtab/mshr/wbuf).
  COMMON DENOMINATOR     GCD-1..GCD-7 class and all series-coupled caps on the same flow.
  CANDIDATE CHANGE       Config-gated RTL change, FO4 cone impact, and transit/sideband invariants.
  PROSPECTIVE PREDICTION Numeric target for IPC AND predicted counter migration (which counter drops,
                         which next counter rises).
  SAFETY / ORACLE GATE   Leaf TB + 3-target lint + directed correctness smokes (CSR/AMO/MMU/Zkn/replay).
  RESULT & NEXT CEILING  Measured delta, falsified/confirmed prediction, newly exposed binding cap.
```

### 4.2 Thought patterns (`IPC-T1` – `IPC-T6`)

```text
THOUGHT IPC-T1 · Locate the active min-cut from conservation of cycles
  TRIGGER   IPC is below target width W on workload w.
  I HOLD    [fe-supply], [disp-supply], [stall-census], and [mc_cache]/[mc_hub].
  I ASK     Is dispatch starved (starve >> backp -> frontend supply/redirect binds) or
            backpressured (backp >> starve -> which sub-term: cfifo/grpv, slots/rob, iq, ren, st_sb)?
  I ACCEPT  A causal attribution where stall shares sum to >=90% of (1 - IPC/W_max).
  I REJECT  Tuning frontend predictors when noq/backp dominates, or widening EX when starve dominates.
  YIELDS    The exact binding module and its GCD-1..GCD-7 class.

THOUGHT IPC-T2 · Count flip-flops on the recurrence before touching RTL
  TRIGGER   A control loop (branch/loop) or data loop (RAW wakeup, load-use, store-ack) limits IPC.
  I HOLD    Every register edge T+0 .. T+k from producer decision to consumer action.
  I ASK     Which intermediate edge is the earliest point where the outcome is irrevocable,
            and does the consumer's storage already bypass at the meeting edge?
  I ACCEPT  An exact cycle diagram matching measured cyc/link within <=0.2 cycles (e.g. 9.01 -> 6.00).
  I REJECT  "Early wakeup" proposals that lack a cycle-exact proof of operand availability at read.
  YIELDS    A bug-free deterministic shortcut (like iss_pop -> g6lc_prf step-2 bypass).

THOUGHT IPC-T3 · Unbundle series caps simultaneously
  TRIGGER   A throughput flow traverses multiple queues/FSMs in series.
  I HOLD    Required concurrency N* = lambda * L and the vector of caps (N_1, ..., N_M) and IIs.
  I ASK     Which caps have N_m < N* or II_m > 1/lambda?
  I ACCEPT  A joint intervention raising min_m(N_m) >= N* and max_m(II_m) <= 1/lambda.
  I REJECT  Sequential one-at-a-time ablations that discard valid fixes when downstream still clamps.
  YIELDS    Step-function throughput unlocks (e.g. 1.674 -> 2.496 IPC; 174.9k -> 20.3k write/read).

THOUGHT IPC-T4 · Stress the 1-cycle seam with directed adversarial smokes
  TRIGGER   Any II reduction (2->1 cyc), early wakeup, or wider port steering lands.
  I HOLD    The fast-path change and the existing correctness smoke suite.
  I ASK     What happens on: (a) +4 same-line jump over a dead instruction, (b) straddled RVC/RVI
            branch at byte +6, (c) flushing CSR (satp/mstatus), (d) non-lane-0 AES/CSR/CF,
            (e) store->load forwarding & memory-order replay?
  I ACCEPT  100% pass across directed smokes with exact retirement/checksum parity BEFORE claiming IPC.
  I REJECT  Benchmarking IPC on a model with any unexplained smoke mismatch.
  YIELDS    Zero-regression speed improvements.
```

### 4.3 Ranked heuristic table (`IPC-H1` – `IPC-H8`)

| Heuristic | Trigger | Priority | Smallest decisive action | Defer / reject when |
|---|---|---|---|---|
| `IPC-H1` — Verify instrument & `ret` parity | Any new build or A/B run | Precondition | Check `dram_latency=`, `CFG` params, `pe=0`, and invariant `ret` count | Parameters or retired work differ |
| `IPC-H2` — Fix `II > 1` ping-pongs before adding width | `dblk`, `cfifo`, `grpv`, or FSM busy > 25% of cycles | Highest ROI / area | Pipeline `empty \|\| consume_now` reload or sub-line buffer (`READ_LB`, `grp_q` cut-through) | Downstream execution/commit is already 100% saturated |
| `IPC-H3` — Match parcel width to physical array width | `FETCH_WIDTH < ICACHE_LINE_WIDTH` or `NrWbPorts < NrFUs` | High | Expose already-paid SRAM/ALU width (`128b` fetch, `MultiAluWbEn`, `hpdcache_wbuf` 64B coalesce) | Workload is purely serial dependency-bound (`iq > 85%`) |
| `IPC-H4` — Close control/wakeup loops at earliest irrevocable edge | High `noftq`, `hmis`, or `iq` dependency wait | High | Tagged cursor prediction (`FeNextlineTagged`), `iss_pop` wakeup, or `WbReserve`-backed ALU forward | Producer can still stall after wakeup without replay |
| `IPC-H5` — Purge unrenamed & lane-0 hazard proxies | `notissued` high while FUs sit idle | High | Gate arch-RAW by `!ooo_renamed`; decouple lane-0 `ALU0` from `CTRL_FLOW`/`CSR`/`AES`; split LD/ST AGU | True data/ordering hazard (`st_unresolved`, head-only AMO) |
| `IPC-H6` — Size series buffers to $\lceil \lambda \cdot L \rceil$ | `slots`, `rob`, `rtab_full`, or `wtrk_full` > 15% | Medium-High | Lift all binding series caps together (`NR_SB_ENTRIES`, `rtabEntries`, `WTRK_DEPTH`) | A single-stream FSM (`II_sink`) dominates latency |
| `IPC-H7` — Audit `[0]` sidebands & `T+1` redirect shadows | Every multi-port or `II=1` edit | Mandatory gate | Check `s_live` vs `ov2`, `orig_instr_*`, `pc_n`, `rvfi` slot clear on `commit_ack` | Never skip |
| `IPC-H8` — Check `FO4 * CPI` product | Stage collapse (`ARB1`, `DEC1`, combinational bypass) | Mandatory gate | Keep stage-collapse behind `HypCfg` opt-in; check `sv-timing` / OpenSTA makespan | Critical path grows more than CPI shrinks |

---

## 5. Worked judgments from the hyp8 IPC record

```text
JUDGEMENT IPC-J1 · Echoed top-parameter mismatch invalidates cross-build latency attribution
  GIVEN    hyp8-ipc1-mc-lat80 initially echoed dram_latency=0 (because run_hyp8_integration.py
           reads SOFT_LADDER_BUILD_VLT_ARGS, not HYP8_BUILD_VLT_ARGS), measuring 0.5685 IPC
           (7.04 cy/st) on st_stream and 20,336 cy on mc_l2_write_read.
  AND      Rebuilding with SOFT_LADDER_BUILD_VLT_ARGS=-GDramLatency=80 (hyp8-ipc2-mc-lat80b)
           echoed dram_latency=80 and measured 0.3317 IPC (12.08 cy/st, 6.74x over baseline
           0.0492 IPC) on st_stream and 103,365 cy (1.69x over baseline 174,924 cy) on
           mc_l2_write_read.
  THEN     Retain BOTH measurements with their distinct scopes: 7.04 cy/st is the zero-DRAM-delay
           L1/Hub/L2/axi2mem structural floor, and 12.08 cy/st (6.74x) / 103.4k cy (1.69x) is the
           verified DramLatency=80 improvement of wr_fifo + L2EarlyBEn + L2WriteTrackDepth=16.
  BECAUSE  IPC-P2 and RT-P1 separate instrument-parameter provenance from RTL attribution.

JUDGEMENT IPC-J2 · 1-cycle fetch supply requires immediate stage-S suppression behind ov2
  GIVEN    READ_LB reduced sequential 64b fetch cadence from 2.0 to 1.5 cycles/window.
  AND      hyp8_csr_flush_skip (case 2) and mc_branchy failed with duplicate/wrong-path execution
           immediately after short forward jumps (+4 bytes into the buffered upper half).
  THEN     Suppress Stage S (`!ov2_valid_o`) in the 1-cycle shadow before g6lc_fe_redirect bumps
           fe_epoch, rather than reverting READ_LB or adding PC-specific exceptions.
  BECAUSE  IPC-P4 and GCD-6 identify the general 1-cycle transit-vs-redirect race.

JUDGEMENT IPC-J3 · Write-combining across unequal L1/L2 line sizes belongs post-coherence-hub
  GIVEN    g6lc64_hyp8_mc uses 16-byte L1 coherence lines (DCACHE_LINE_WIDTH=128) above 64-byte
           L2/L3 lines (L2LineWidth=512), and st_stream @ DramLatency=80 stalled 86.8% of cycles
           on hub->L2 write backpressure (mem_nready=130,228, 12.08 cy/store).
  AND      g6lc_coherence_hub decouples AW acceptance from wq W-beat launch by 1 cycle while
           arbitrating AR independently on the same interface.
  THEN     Instantiate the 64-byte g6lc_axi_write_combiner at the post-hub trunk (hub_mem_req ->
           g6lc_l2_top) rather than upstream of the hub, and never gate W completion of an already
           accepted aw_pend on !ar_valid (instead accept W and immediately seal for the waiting AR).
  BECAUSE  Post-hub placement preserves exact 16-byte L1 snoop invalidations and global multi-core
           read/AMO/CMO ordering with 1/4th the buffer area, collapsing l2_posted 12,324 -> 2,662
           (7.993 stores/burst) and mem_nready 130,228 -> 0 (0.3319 -> 0.5676 IPC, 11.54x vs base).
```

---

## 6. Extrapolated module-level roadmap toward `2.0 – 4.0+` sustained RVI IPC

Applying `IPC-T1..T4` and `GCD-1..GCD-7` across Waves 1–4 (`hyp8-ipc4d-scalar` / `hyp8-ipc4e-mc-lat80`)
yields six concrete, config-gated architectural upgrades — four now **landed & verified in `hyp/`** and
three sub-items queued for canonical `core/` / `corev_apu/` redesign before the next `sv-timing` emit:

| Rank | Target bottleneck (measured signature) | Generic denominator | Specific SV modules & functional changes | Status / Measured quantitative effect |
|---|---|---|---|---|
| **N1** | **`grp_q` `II=2` dispatch ping-pong** (`cfifo=15,200`, `grpv=15,200` = `32%` of cycles on `mc_nopstream4`) | **GCD-1** (`II > 1` empty-before-reload) | `core/ooo/g6lc_ooo_dispatch.sv` (`head_avail = head_empty \|\| grp_consume`, `cf_load_idx`, `ld_sbe.trans_id` + `grp_lane_cnt_q`). | **LANDED & VERIFIED (Wave 2):** `cfifo` dropped from `15,200` $\to$ **`0`** across all benchmarks. |
| **N2** | **64-bit RVI fetch ceiling (`FETCH_WIDTH=64`)** (non-loop RVI asymptote `1.23–1.30 IPC` vs RVC `2.46–2.53 IPC`) | **GCD-2** (sub-line truncation) | `config_pkg.sv`, `g6lc_icache.sv`, `pmp_data_if.sv`, `g6lc_loop_buffer.sv`, `g6lc_bp_top.sv`: `FetchWidth = 128` (`INSTR_PER_FETCH = 8`) + sub-line PMP (`fetch_hi_allow_o`) + 2-beat NC gather (`nc_hi_q`). | **LANDED & VERIFIED IN `hyp/` (Wave 4):** `mc_nopstream4` **`1.30` $\to$ `1.904` scalar / `1.847` MC IPC (`+46.9%`/`+45.5%`)**; `mc_aluflat` **`1.23` $\to$ `1.761` / `1.620` IPC (`+42.8%`/`+39.2%`)**; `mc_aluunroll` **`1.23` $\to$ `1.726` / `1.644` IPC (`+40.0%`/`+40.3%`)**; `mc_nopstream2` **`2.667` / `2.536` IPC**. |
| **N3** | **Loop-buffer epoch strand & non-aligned 128b loop headers** (`hlbuf=0` on cold `ov2` arm and on `+4/+8/+12` loop headers at `ALIGN=4`) | **GCD-6 + GCD-2** (epoch transit skew + sub-block alignment) | `core/frontend/g6lc_loop_buffer.sv` + `frontend.sv`: post-`ov2` epoch re-arm (`arm_epoch_q != epoch_i`) + block-aligned cursor `>=1` PC generation (`(base & ~15) + cursor<<4`). | **LANDED & VERIFIED IN `hyp/` (Waves 2 & 4):** `mc_nopshort` jumped **`0.513` $\to$ `1.908` (W2) $\to$ `2.259` scalar / `2.216` MC IPC (`4.40×` / `4.32×`)**; `mc_aluind` **`0.456` $\to$ `1.799` / `1.708` IPC (`3.95×` / `3.75×`)**. |
| **N4** | **Serial ALU & load-use dependency links** (`mc_depchain` `9.01 -> 5.0` cy/link; `mc_loadhit`) | **GCD-4** (late wakeup recurrence) | (a) `iqi_take[0..2]` `T+1` deterministic wakeup + `load_early_valid_o` (`T_ld`) load wakeup + `lsu_hold` decoupling (**LANDED Wave 3:** `mc_depchain` **`5.0` cy/link (`1.80×`/`1.76×`)**, `mc_loadhit` **`0.286` / `0.275` IPC**); (b) deferred `take_grant` (`T+0`) wakeup + `4×4` cross-ALU `A2`/`A3` crossbar (`3.0–4.0` cy/link). | **Wave 3a LANDED (`5.0` cy/link);** Wave 3b (`3.0–4.0` cy/link) deferred to canonical `core/` before next `sv-timing` emit. |
| **N5** | **Uncoalesced 8B WT stores & 1-port LSU issue** (`st_stream` `81.0` cy/st @ `lat=80` $\to$ `7.04` cy/st) | **GCD-2 + GCD-5 + GCD-7** (uncoalesced writes, series trackers, 1-port LSU) | (a) `rtabEntries=8` + `L2WriteTrackDepth=32` (**LANDED Wave 3**); (b) post-hub `64 B` `g6lc_axi_write_combiner` + L2 Beat-0 hit fast path (**LANDED IN `hyp/` Wave 4:** `l2_posted: 12,324 -> 2,662`, `mem_nready: 130,228 -> 0`, `st_stream` **`0.0492` $\to$ `0.5676 IPC` (`11.54×` @ `lat=80`, `7.04` cy/st)**); (c) deferred split **1 Load AGU + 1 Store AGU** + dual-store commit (`< 3.0` cy/st). | **Waves 3 & 4b LANDED (`11.54×` @ `lat=80`);** split Load/Store AGU + dual-store commit deferred to canonical `core/`. |
| **N6** | **Data-dependent branch mispredict & TAGE SRAM scaling** (`mc_branchy`) | **GCD-4 + GCD-5** (recovery latency & predictor table capacity) | (a) `g6lc_fe_nextline.sv` 2-bit confidence hysteresis + `4×128` TAGE / 64-entry loop predictor (**LANDED Waves 3–4**); (b) deferred `tc_sram`-backed `>=512`-entry geometric-history server TAGE + pre-`WbCaptureStages` branch redirect. | Confidence hysteresis & `4×128` TAGE landed; `tc_sram` TAGE + fast redirect deferred to canonical `core/`. |

