<div align="center">

# GSys LibreCore

**A source-available, Linux-capable RISC-V application-class super-processor — and the super-intelligence agentic custom-build platform that carries it from core to silicon through bios and pytorch to any GHz desired.**

<img src="superprocessor.jpg" alt="GSys LibreCore — artistic rendering of a RISC-V processor die" width="760"/>

<img src="made-in-canada.jpg" alt="Made in Canada" width="760"/>

<p>
  <a href="https://etcimon.github.io/GSys-LibreCore/">
    <img src="docs/website/public/docs-button.svg" alt="DOCS — GSys LibreCore Engineering Handbook & Guides" width="440"/>
  </a>
</p>

[![RTL: CERN-OHL-S-2.0](https://img.shields.io/badge/RTL-CERN--OHL--S--2.0-0a6b7c?style=flat-square)](LICENSE.CERN-OHL-S)
[![Tooling: MIT](https://img.shields.io/badge/tooling-MIT-0a6b7c?style=flat-square)](LICENSE.MIT)
[![Commercial licence](https://img.shields.io/badge/commercial_licence-available-cb007b?style=flat-square)](LICENSE.GSys-Commercial)
[![Derived from CVA6](https://img.shields.io/badge/derived_from-OpenHW_CVA6-666?style=flat-square)](docs/heritage.md)
[![Docs](https://img.shields.io/github/actions/workflow/status/etcimon/GSys-LibreCore/deploy-docs.yml?branch=master&label=docs&style=flat-square)](https://etcimon.github.io/GSys-LibreCore/)

**Repository:** [github.com/etcimon/GSys-LibreCore](https://github.com/etcimon/GSys-LibreCore) ·
**Documentation:** [etcimon.github.io/GSys-LibreCore](https://etcimon.github.io/GSys-LibreCore/)

[Licensing](#licensing) · [Quick start](#quick-start) · [What's in the core](#what-is-in-the-core) ·
[Build platform](#the-build-platform) · [Commercial licence](#commercial-licence--contact) ·
[Contributing](#contributing) · [Heritage](docs/heritage.md)

</div>

> [!WARNING]
> **Available for Contracts, Information Requests & On-Demand Consultation**
>
> The developer of GSys LibreCore is open for engineering contracts, information requests, and on-demand consultation work:
> - **Contact:** Etienne Cimon (Engineering)
> - **Email:** [etienne@cimons.com](mailto:etienne@cimons.com)
> - **Phone (9:00 AM – 5:00 PM EST):** [418-431-0381](tel:+14184310381) or [418-261-4923](tel:+14182614923)

---

**GSys LibreCore** (shorthand **LibreCore**, code prefix **`G6LC`**) is a 6-stage RISC-V core that
boots Linux, with an optional out-of-order backend, two-thread SMT2, TAGE-class branch prediction,
and a coherent multi-core L2/L3 uncore. It is a derivative of the
[OpenHW Group CVA6](https://github.com/openhwgroup/cva6), itself descended from the PULP Platform
*Ariane* core from ETH Zurich and the University of Bologna.

It ships with an unusual amount of surrounding machinery: a self-contained **Bun + TypeScript build
platform** that provisions its own toolchain and drives lint, formal, simulation, regression, board
bring-up, vendored uncore IP and foundry/PDK adaptation from one typed control surface; a **Rust
static-timing analyser** (`sv-timing/`); and a layered set of `AGENTS*.md` guides that make every
level of the stack legible to a super-intelligence (SI) agent.

> **Status.** Active development, pre-release. The core boots Linux under OpenSBI in simulation.
>
> **Architecture / performance-plane readiness** (plan of record under
> [`architecture/`](architecture/), especially
> [`architecture/README.md`](architecture/README.md) live RTL summary +
> [`remaining-upgrade-sequence.md`](architecture/remaining-upgrade-sequence.md)).
> Evidence tiers: **leaf** — the unit compiles and its directed tests pass;
> **gate** — leaf evidence plus a clean isolated lint/synthesis archive gate;
> **integration** — the feature composes with its neighbours in a directed
> multi-block testbench; **boot** — a pre-silicon boot milestone is green;
> **deferred** — tracked, not done. Tiers name the evidence scope actually
> obtained; they are not a readiness percentage.
>
> | Plane | Tier | Status | Docs |
> |---|---|---|---|
> | **Branch prediction (U1/U2)** | gate | **Landed** — TAGE_LITE fabric (`g6lc_bp_*`), gshare/loop/ITTAGE/statcor/ckpt, FTQ/FDIP/loop buffer; primary 64b target; further growth (full TAGE-SC, multi-level BTB) open; no STA yet | [`branch-prediction/`](architecture/branch-prediction/) |
> | **Speculative execution (FSE)** | integration | **S0–S6 landed** — `DeepSpecEn` depth plane, SpeculativeSb cancel, BP ckpt restore, younger LSU cancel, SMT same-hart cancel, `spec-deep-tests`; default packages stay shallow | [`speculative-execution/`](architecture/speculative-execution/) |
> | **Multi-issue** | gate | **Live** — `SuperscalarEn` / `NrIssuePorts` 1–8 (auto 1 or 2); dual-issue production path; wider issue on OoO server packages | issue/ID/EX + config |
> | **Full OoO backend (`OoOEn`)** | gate | U4 `SliceOoOEn` off by default; U5 **live** — rename/ROB/IQ/LSQ/PRF/memdep, cancel-mask recovery; `g6lc64_ooo_int` is the bring-up/verification baseline, `g6lc64_ooo_int2` is a legal target at the M1d ring-8 window while `g6lc64_smt2_ooo_int`/`g6lc64_ooo_int2_l3` adopted the deterministic ring-16 window (`NrScoreboardEntries=16`, `BPCkptDepth` 16 — T10d/N1b; the M3 ring-32/TAGE/FTQ uplift was measured and not adopted — T9f); T9g/M4 lifted the FP guard for single-hart and drained-handoff OoO — `g6lc64_ooo` is legal single-hart FP and `g6lc64_ooo_int2_l3` is RV64GC+B — while `g6lc64_ooo_server` stays an opt-in/unqualified target (mixed-residency FP and `COH_FILTERED` legs) | [`out-of-order/`](architecture/out-of-order/) |
> | **SMT2 over OoO (`NrHarts=2`)** | boot | **Mixed residency production** on `g6lc64_smt2_ooo_int` (T9d/M2 — probe matrix, isolation mutations, drained-overlay exactness and strict boots re-baselined on the eWT tree; T10d/N1b adopted ring 16 — mixed boot PASS 10,459,588 cycles and the FO4 screen closes at 31.0 — while the T9f/M3 ring-32 window bundle stays off); in-order `g6lc64_smt2` runs the drain-friendly fine-grain switch; multi-core mixed residency stays qualification-gated (`G6LC_OOO_SMT_MIXED_QUALIFY`) and `int2`/`int2_l3` keep the drained handoff; OpenSBI dual-issue soft-ladder residuals remain | [`multi-threading/`](architecture/multi-threading/) |
> | **OoO coherence (`COH_OOO`)** | integration | Promoted 2026-09-24 for the `g6lc64_ooo_int2` envelope (2 WT cores × 2 harts, L2, no L3): SRAM sharer-signature filter, hub response ownership/ordering repairs, accepted-physical-address load validation through retirement; the composed hub + real-L2 bench excludes the stale-refill counterexample; same-id R ordering guard, local AMO/CAS apply-event coverage, PMU group-2 events, credit-consistent L2 MSHR depth and the signature-SRAM DFT plan followed. Post-boot repairs (2026-09-25): writers acquire signature presence, WT repair copies are invalidation-bounded, NC ACKs stay out of the repair queue, CLINT MSIP read lanes fixed — the directed cross-core shared-line and four-hart boot/release programs pass in the isolated two-core route. Deferred: matched multicore firmware/compliance runs, in-order WT re-runs, foundry macro/MBIST insertion, STA/power/area — [`AGENTS-todo.md`](AGENTS-todo.md) | [`core/ooo/AGENTS-ooo-contract.md`](core/ooo/AGENTS-ooo-contract.md) · [`multi-core/`](architecture/multi-core/) |
> | **Multi-core cluster / L2 / L3** | boot | `NrCores` 1…8, `g6lc_cluster`, coherence hub, scaled CLINT/PLIC, L1 inv adapters; L2 done (concurrent fills, hit-under-miss merging, killed-fill retention, OoO-gated write fairness); L3 + server stream prefetcher config-gated. 2026-09-26: WT cores now allocate in the L2 (`WtAxiAllocEn` — the shim was modifiable-only, measured 0 hits before), inclusion is a package policy (`L3InclusiveEn`), tags can live behind `tc_sram` (`L2TagSramEn`), and the non-inclusive-L3 packages `g6lc64_ooo_int2_l3` / `g6lc64_smt2_l3` pass their strict SMT2 OpenSBI boots. 2026-09-27: `L2WriteUpdateEn` merges an eligible write-through into a resident L2/L3 line instead of purging it — boot L2 misses ~103k→~1.5k, strict boots 17,993,674 / 18,244,344 / 13,814,448 cycles, latency-40 boots −11.5 % / −13.2 % with the first boot-workload `l3_hit`; disabled packages stay bit-identical. M1a adds end-to-end CBO: a `cmo_*` core sideband + `g6lc_cmo_engine` broadcast/match-invalidate L1/L2/L3 for `cbo.inval` (the old WT decode hung the store buffer), `clean`/`flush` gate on the L2/L3 write-idle trackers, `cbo.zero` drains as a commit-queue burst; allocation/write-update/CMO are now on for every eWT package (smt2/smt2_ooo_int anchors re-baselined) and `CohMaxOutstanding` is measured at 8 on the int2 packages. 2026-09-28: `L2PostedWriteEn` posts writes and bypass reads through L2/L3 trackers — hits and misses are served while writes drain (B still comes from memory, routed per-id), `wr_stall` on the mixed credits burst is 0 at OT8, and the L40 write/read kernel drops to 518,507/543,093 cycles. M1d then puts every postable write on one reserved downstream write id `WR_ID`, so AXI same-id ordering preserves the merge order and the different-id same-line AW hold (the measured ~100 % of posted-write holds) disappears for posted-vs-posted pairs. 2026-09-29: M5 adds a demand-miss-trained L2 stream/stride prefetcher (`L2PrefetchEn`) — scan/write-read kernels gain 8–13 %, pointer chase is neutral, but both strict boots pay ~+0.3 %, so it ships **off** pending a burst-throttling policy | [`multi-core/`](architecture/multi-core/) · [`l2-l3-cache/`](architecture/l2-l3-cache/) |
> | **Stream8** | leaf | `g6lc64_stream8`, `mc-spo-veri` 9/9, AMOCAS W/D/Q, H-edge 3/3; optional suite (not default CI) | [`stream8-class.md`](architecture/stream8-class.md) |
> | **SI island (`Xg6lcai`)** | integration | **FP island shipped on `g6lc64_ai`** (2026-09-30: seven formats INT8/INT4/FP8×2/FP16/BF16/FP32, 512 MAC/cycle, flat-panel byte-capacity banks, two-slot VA-Turbo residency, accumulate mode, wide C store); measured on the SoC model: decode `1×512×512` INT8 cold 34,136 cycles / resident 590 (57×), B stream at 1.00 cycles/beat; scaling ladder V1 wide port (leaf 60.4 B/cycle, SoC point owed) → V2 column array (RTL, OutCols 1/2/4 verified) → V3/V4 `g6lc_ai_cluster_dispatch` (RTL + island-top elaboration, leaf-verified; nameplates 49/98 TOPS are **derived**); bounded formal on the flat-panel arithmetic; oracle-controlled SoC suite; `g6lc64_smt2_ai` two-hart SI package runs the SI subset; **island on any package** (2026-10-01): `+define+G6LC_AI_OVERLAY` or a generated `<pkg>_ai` pin, coherent outputs by construction (`AiCfg.DmaInvalEn` -> CMO writer port, CAP `0xA0`), every core enqueues (arbiter + island ticket stream), CVXIF at the commit head under OoO -- leaves + mutations green, SoC discriminators queued; **ai-tensor** PyTorch/Diffusers backend with qualified INT8/BF16 recipes and a calibrated cost model | [`ai-matrix/`](architecture/ai-matrix/) · [`scaling-100tops.md`](architecture/ai-matrix/scaling-100tops.md) · [`log-2026-09.md`](architecture/ai-matrix/log-2026-09.md) |
>
> Defaults keep **netlist identity** for small targets: `OoOEn=0`, `SliceOoOEn=0`,
> `NrHarts=1`, `L2En=0` / `L3En=0`, `DeepSpecEn=0`, `AiMatrixEn=0`. Profiles opt in via
> `g6lc64_{smt2,smt2_ooo_int,ooo_int,ooo_int2,server_math,server_math_v,stream8,ai}_config_pkg.sv`;
> `g6lc64_ooo` (single-hart FP) and `g6lc64_ooo_int2_l3` (drained multi-hart FP) are
> `check_cfg`-legal since T9g/M4; `g6lc64_ooo_server` and FP under mixed residency
> stay refused/opt-in (`G6LC_OOO_FP_QUALIFY` leg). Remaining verification depth and software
> residuals (soft-ladder freelist / dual-`c.mv` / FDT; full Linux handoff; RVV live cosim;
> default-on advanced CI) are tracked in the router program:
> [`router-core-upgrade-program.md`](architecture/router-core-upgrade-program.md).
>
> Publication blockers — counsel review of the commercial licence and CLAs, trademark clearance, and
> the JEDEC/RISC-V-International identification registers — are tracked openly in
> [`AGENTS-todo.md`](AGENTS-todo.md). Do not tape out against this tree without reading them.

---

## Start here (new contributors)

1. **[`AGENTS.md`](AGENTS.md) §0** — tier boundaries, governance, and the
   SoC-readiness checklist every change must satisfy.
2. **[`AGENTS-coding-philosophy.md`](AGENTS-coding-philosophy.md)** — the
   engineering rules the RTL follows: correctness before performance, config
   gating, reset/clock discipline, verification parity.
3. **The layer guide for your area:**
   - OoO / coherence — [`core/ooo/AGENTS-ooo-contract.md`](core/ooo/AGENTS-ooo-contract.md)
     (the contract), then [`core/ooo/AGENTS-ooo-plan.md`](core/ooo/AGENTS-ooo-plan.md)
     (the working plan).
   - SMT2 / OpenSBI — the reasoning guides under
     [`architecture/multi-threading/`](architecture/multi-threading/).
   - Timing — [`sv-timing/AGENTS.md`](sv-timing/AGENTS.md), then
     [`sv-timing/ALGORITHMS-EXPERTS.md`](sv-timing/ALGORITHMS-EXPERTS.md).
   - Measured optimizations — [`AGENTS-optimization-tool.md`](AGENTS-optimization-tool.md).
   - Tooling — [`build-platform/AGENTS.md`](build-platform/AGENTS.md).
4. **Traceability files** — [`AGENTS-specs-to-impl.md`](AGENTS-specs-to-impl.md)
   and [`AGENTS-dts-validation.md`](AGENTS-dts-validation.md) record which spec
   chapter and device-tree node each ISA-visible change answers to.
5. **[`AGENTS-todo.md`](AGENTS-todo.md)** — the deferred-obligation ledger:
   what is knowingly not done, and what evidence would close it.

---

## Licensing

LibreCore is **dual-licensed**, and the split is deliberate.

### The open path — free, royalty-free, forever

The RTL is offered under the **[CERN Open Hardware Licence v2 — Strongly Reciprocal](LICENSE.CERN-OHL-S)**
(`CERN-OHL-S-2.0`). You may use, study, modify, simulate, prototype on FPGA and tape out, at no
charge and with a royalty-free patent grant (§7.1). There is one condition, and it bites only when
you **ship a Product**:

> Your recipients either receive the **Complete Source**, or are told where to find it (§4), and your
> modifications stay under the same licence (§3.3(d)).

**That is the point: the delivered processor is inspectable.** Unlike software copyleft, CERN-OHL-S
§1.5 defines a "Product" to include physical objects, so reciprocity reaches the die and the
bitstream — not just the RTL.

Things people expect to be encumbered and are not:

- **Private development is entirely unencumbered.** §4's obligations run to *recipients*; there is
  no recipient until you Convey. Internal simulation, FPGA bring-up and silicon exploration owe
  nothing.
- **Contractors are covered.** §5 lets you hand source or products to design houses, verification
  vendors and DFT/backend teams working on your behalf under confidentiality.
- **No registration, no notification, no fee.** Forking and complying requires nobody's permission.

Tooling, build platform, timing analysis, documentation, verification scripting and reference
software are plain **[MIT](LICENSE.MIT)**.

### The commercial path — when reciprocity does not work

If you cannot satisfy §4 — most commonly because you integrate **proprietary soft IP** on the same
die (CERN-OHL-S §1.7(b)(i) requires an "Available Component" to be a *physical part*, so closed RTL
falls inside the Complete Source you would have to publish), or because a **foundry NDA** forbids
publishing your PDK adaptation — a royalty-bearing **[GSys Commercial License](LICENSE.GSys-Commercial)**
is available. It also carries the warranty and IP indemnification that CERN-OHL-S §6 explicitly
disclaims.

Royalties are payable to Etienne Cimon, who owns the **GSys** brand (**not** a
trademark). Commercial relationships are administered through **Multimedia
Protection Inc.**, the contracting entity. **GlobecSys Inc.** is a separate
corporation and is not the contracting entity. See [Commercial licence & contact](#commercial-licence--contact).

### Three things stated up front

Because you would otherwise discover them the hard way:

1. **~25% of the product surface is still upstream-sized.** Comparing **tracked blob sizes** of
   upstream `openhw/master` against this tree on the claim surface only —
   **RTL SystemVerilog under `core/` + `corev_apu/`**, plus **`sv-timing/`**, **`build-platform/`**,
   and **`docs/website/`** (no logs, no gitignored workspace, no whole-repo noise). Measured
   2026-09 via `git ls-tree -r -l` on the claim surface, against `openhw/master` `a962460e`:

   | Slice | `openhw/master` | HEAD | upstream ÷ HEAD |
   |---|---:|---:|---:|
   | **Claim surface** (RTL SV + `sv-timing/` + `build-platform/` + `docs/website/`) | 2.54 MiB / 197 files | 10.33 MiB / 942 files | **~25%** |
   | RTL SV alone (`core/` + `corev_apu/` `*.sv`/`*.svh`/`*.v`/`*.vh`) | 2.54 MiB / 197 files | 6.45 MiB / 585 files | ~39% |

   So **~75% of that surface is LibreCore growth** — almost all of it `sv-timing/`,
   `build-platform/`, and `docs/website/`, which have **no** upstream counterpart. The
   remaining **~25%** is upstream CVA6/Ariane material (ETH Zurich, University of Bologna, Thales
   DIS, CEA, Univ. Grenoble Alpes/Inria/TIMA, OpenHW Group, SiFive, lowRISC, PlanV, PULP Platform,
   UC Regents) under permissive Solderpad/Apache/BSD terms. **You already hold that upstream
   material for free, from its authors** — the commercial licence does not sell it
   ([`LICENSE.GSys-Commercial` §4.2](LICENSE.GSys-Commercial)). What is purchased is the LibreCore
   delta. (RTL-only, the same method is still ~39% upstream-sized — useful for auditors who only
   care about the processor tree.)
2. **Reciprocity binds the LibreCore delta only.** Upstream CVA6 stays permissive and can always be
   fetched pristine from `openhwgroup/cva6`.
3. **Two files we could have claimed, we didn't.** `core/include/ariane_pkg.sv` (+39 lines in 806)
   and `corev_apu/clint/clint.sv` (+8 in 264) carry LibreCore modifications too small to justify
   relicensing someone else's file. They remain wholly under ETH Zurich's Solderpad licence. The
   measurements are in [`AGENTS-licensing.md`](AGENTS-licensing.md).

### Per-file map

Licensing is **tier-directed**: every file resolves to a tier via
[`.licensing-tiers`](.licensing-tiers), governed by [`AGENTS-licensing.md`](AGENTS-licensing.md),
with machine-readable provenance in [`REUSE.toml`](REUSE.toml).

| Tier | Contents | Licence |
|---|---|---|
| **R** | LibreCore-original RTL + reference device trees | `CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial` |
| **T** | build platform, `sv-timing`, verification scripting, docs, reference software | `MIT` |
| **U** | upstream / third-party material — **unchanged, verbatim** | Solderpad, Apache-2.0, BSD-3-Clause |
| **F** | FPGA zero-stage bootrom — a **separate GPL work**, excluded from both LibreCore licences | `GPL-2.0-or-later` |

Also: [`NOTICE`](NOTICE) (Source Location + the product-marking requirement) ·
[`TRADEMARKS.md`](TRADEMARKS.md) (the GSys die mark, granted as a badge of compliance) ·
[`docs/heritage.md`](docs/heritage.md) (lineage and attribution).

---

## Quick start

The build platform installs its own toolchain. You need `git` and a shell; it fetches Bun itself.

```sh
git clone --recurse-submodules https://github.com/etcimon/GSys-LibreCore.git
cd GSys-LibreCore

source ./setenv.sh          # Windows PowerShell:   . .\setenv.ps1
g6lc-build status           # SoC target + toolchain + workspace, at a glance
```

`g6lc-build` is the brand-forward name; **`cva6-build` remains a permanent equivalent alias**, since
it is baked into the agent guides, verification scripts and CI.

```sh
g6lc-build probe            # full host capability matrix + install playbook (installs nothing)
g6lc-build tools install sim   # provision Verilator, Spike, Icarus, RISC-V GCC into workspace/
g6lc-build diag run         # fast compartmentalised gates (lint/paths/caps)
g6lc-build verify           # the real gate: lint sweep + formal + sim + synth smoke
g6lc-build test --open-source   # every suite runnable on the open-source toolchain
```

Everything installed or produced lands under `build-platform/workspace/` (gitignored). Nothing is
written outside the repo.

The wrappers also work with no shell setup: `./build.sh test --list` (Windows: `.\build.ps1 test --list`).

### Remote gates

`g6lc-build verify --lint --synth --remote --target <pkg>` regenerates the
isolated gate scripts `build-platform/workspace/build/remote/remote-{lint,synth}.sh`;
`python verif/regress/remote/run_ooo_coherence_gate.py --root . --prepare <zip>`
captures an isolated source snapshot into an archive; and
`g6lc-build remote py -- <runner> --tag <tag> ...` executes it on the remote
test harness and pulls artifacts back. Remote runs are isolated uploads — the
shared mirror is never rsynced.

### Booting Linux under OpenSBI

```sh
g6lc-build tools install dual-hart      # RISC-V GCC + OpenSBI (SMT2 dual-hart)
bash verif/regress/opensbi-linux-boot.sh    # functional boot gate (Spike)
bash verif/regress/smt-linux-r3-cosim.sh    # RTL co-simulation boot (needs Verilator; Linux/WSL)
```

The manual (non-build-platform) flow described in [`tutorials/`](tutorials/) remains fully supported.

---

## What is in the core

Baseline: a 6-stage, single-issue, in-order RV64 core implementing I, M, A, C with M/S/U privilege
levels, separate TLBs, a hardware PTW, branch prediction and external debug — enough to boot a
Unix-like OS. It has configurable size, and the original design goal was short critical paths.

LibreCore adds, all **config-gated and optional** so minimal targets still elaborate:

| Area | What |
|---|---|
| **Out-of-order backend** | `core/ooo/` — ROB, RAT, physical register file, freelist, issue queue, LSQ, memory-dependence predictor, rename/dispatch; 2- and 4-issue profiles, cancel-mask mispredict recovery |
| **SMT** | `core/smt/` — SMT2: two hardware threads (`NrHarts`) per core with per-hart PC/CSR/RF/RAS/GHR banks and a drain-friendly fine-grain switch (`SmtPolicy` RR / switch-on-miss / hybrid); on OoO profiles residency switches by drained handoff or mixed residency — **mixed is production** on single-core `g6lc64_smt2_ooo_int`, multi-core stays qualification-gated |
| **Branch prediction** | `core/frontend/g6lc_bp_*` — TAGE, ITTAGE, gshare, loop predictor, statistical corrector, checkpointing; plus FTQ, FDIP and a loop buffer |
| **Caches** | way prediction, RRIP/DRRIP replacement, HPDcache victim selection |
| **Coherent uncore** | `corev_apu/{coherence,l2_cache,l3_cache}/` — coherence hub, LR/SC tracker, invalidation bus, L2, inclusive L3, server prefetcher; four `coh_policy_t` policies — `COH_WRITE_INVAL`, `COH_BROADCAST`, `COH_FILTERED` (tagged snoop filter, default when `NrCores>1`), `COH_OOO` (SRAM-backed signature filter for the OoO fabric) |
| **OoO coherence** | `COH_OOO` — the load tag/check stage exports the accepted physical address with its TID/hart/size; the LSQ keeps that record until retirement and replays a not-yet-retired load whose line was modified by a remote core, a sibling hart or a local committed store, through the existing precise cancel path (PMA non-idempotent loads never replay) |
| **Vector** | Ara RVV attach at the accelerator boundary (`g6lc_ara_attach`) |
| **ISA extensions** | Zba/Zbb/Zbs, Zicbom/Zicboz, Zacas, hypervisor (H), Sstc |

Profiles are selected by config package — alongside the unchanged upstream
`cv{32,64}a6*` targets, `core/include/` carries the LibreCore set:
`g6lc64_smt2` (in-order SMT2), `g6lc64_ooo_int` (single-hart integer OoO
bring-up/verification baseline), `g6lc64_smt2_ooo_int` (SMT2 over the integer
OoO backend, mixed residency), `g6lc64_ooo_int2` (two WT cores with an allocating
L2 and `COH_OOO`), `g6lc64_ooo_int2_l3` and `g6lc64_smt2_l3` (the same two shapes
plus a non-inclusive 1 MiB L3 with SRAM-backed tags; qualification-only),
`g6lc64_server_math` (in-order H+Sstc math/KVM host with HPDCACHE
and L2), `g6lc64_server_math_v` (the same plus RVV through the Ara attach),
`g6lc64_stream8` (stream8 class), `g6lc64_stream8_l3` and
`g6lc64_server_math_l3` (the two in-order packages plus the same
non-inclusive 1 MiB L3; M6),
`g6lc64_ai` (Xg6lcai SI island), and
`g6lc64_ooo` / `g6lc64_ooo_server` — FP-on-OoO packages: `g6lc64_ooo` is legal
single-hart FP since T9g/M4, `g6lc64_ooo_server` remains opt-in/unqualified.

A performance model lives in `perf-model/`. Ecosystem pointers: [`RESOURCES.md`](RESOURCES.md).

<img src="docs/03_cva6_design/_static/ariane_overview.drawio.png"/>

---

## SI optimization path and current status

The SI-island optimization work treats runtime decisions as a **compressed policy
codec**, not a learned profiler. Shape buckets, opcode class, native sparsity
samples, continuity and compute/movement balance select one of eight 3-bit
codewords. Hysteresis and feature-signature silence limit reevaluation; current
and successor decodes provide tile/dataflow/prefetch choices and discardable
address/bank hints. Skipping still requires an independent exact-zero proof.

| Layer | Current status (2026-10-01) | Evidence boundary |
|---|---|---|
| T2 GEMM (`g6lc64_ai`) | **FP island shipped**: INT8, INT4, FP8 E4M3/E5M2, FP16, BF16, FP32 (grant `0x00FB`, SP24 refused); 512 lanes; flat-panel byte-capacity banks (A 2 / B 1 / C 2 MiB); two-slot resident-B directory; accumulate mode; intra-row trail + wide C store | Verilator SoC model of the built geometry (cycles, not timing): `1×512×512` INT8 cold 34,136 / resident 590; `1×768×512` two panels both resident (39×); 8-lane bench 226 records seven formats, both float pipes |
| Scaling ladder | V1 wide port plumbing (join upsizer, 512-bit channel; leaf: 60.4 B/cycle island stream); V2 `OutCols` column array (RTL, 1/2/4 verified, island gate strict lint 0); V3/V4 `g6lc_ai_cluster_dispatch` (RTL, island top elaborates Clusters 1/2/4, 2- and 4-cluster C bit-identical to the single engine) | V1 SoC point not yet measured; V2 measured on the bench only; V3/V4 leaf only — 16.4 / 49.2 / 98.3 TOPS are **nameplates**, decode stays bytes-bound |
| Verification | oracle controls (`ai_must_pass`/`ai_must_fail`, `ORACLE INVALID`), bounded formal on the flat-panel/stripe/slot arithmetic (mutation fails), C1–C4 run-time contracts, directed leaves per lever, `+ai_pmu_trace` records | a pass is positive evidence only with the controls in the run; remote runs serialized one harness at a time |
| SMT2 + SI | `g6lc64_smt2_ai` (two harts, dual issue, per-hart SI banks) builds; `ai_dot4`/`mma`/queue/MMIO smokes pass; two-hart bench `HARTS=1` control: 4 decode jobs, 135,931 wall cycles (33,872 each); DTS ready; strict boot admitted | boot not run (~24 h at the FP-island model's ~140 cycles/s); `HARTS=2` rerun owed (ELF queue-1 region fixed); sideband `ai.enq` hang on the two-hart core under triage |
| Island on any configuration | `+define+G6LC_AI_OVERLAY[_INT]` splices `config_pkg::AiCfgIsland` + CVXIF into any package; pinned `g6lc64_{ooo_int2_l3,stream8_l3,smt2_ooo_int}_ai` packages + DTS (drift-tested); `AiCfg.DmaInvalEn` invalidates every island write through the CMO engine after its B and holds completion until done (`CAP_OFF_COH`); `g6lc_ai_enq_arb` + island-allocated tickets; CVXIF issues only at the commit head under OoO; `IslandFpEn` no longer needs RVF/RVD | L0 lint sweep + SoC-top lint clean; leaves with oracle negatives and RTL mutations PASS (`ai-matrix-directed` 226/3/1, the 3 are pre-existing LiteDRAM-wrap items); SoC `ai_coh_stale`/`ai_mc_enq`/OoO SI subset **not yet run**, DMA-invalidation cost unmeasured |
| Host software (`ai-tensor`) | PyTorch `AiTensorLinear`/`Conv2d` + Diffusers; qualified recipes (LLM INT8 g128 + FP16 head; UNet INT8 g64 or BF16); `cost_model` calibrated on the measured points; QEMU B1 contract emulator boots OpenSBI and passes the queue smoke | virtual evidence (PSNR/perplexity, bytes), never RTL timing |
| Policy codec / benefit steering | Isolated, verified RTL; off in production | control decisions, not throughput |

The **~50× VA-Turbo figure** is a measured **mixed-residency** result, not a
scaling nameplate: on the live `1×512×512` INT8 SoC decode point, operand
residency plus intra-row C trailing takes the job from cold **33,880 → resident
590 cycles** (**57.4×**), and the two-panel `1×768×512` layer reaches
**39.3×** — the B stream drops to zero loads on hits while only MAC work and C
writes remain. The mechanism is exact operand reuse: on the directed
one-engine square job, **A-only or B-only** halves the operand beats and gives
**1.152×** INT8 / **1.122×** FP32, while **A+B** removes all operand reads and
gives **1.359×** / **1.279×**; on the decode axis resident B reaches
**1.806×/1.859×** at n=8 and **A+B 2.074×/2.107×**. **C is not a resident
operand** — residency only removes A/B read traffic. Scaling is a separate
derived figure: the live 1×512-MAC/cycle island at 2 GHz (2.048 INT8 TOPS)
versus the 8×4096-MAC sketch at 1.5 GHz (98.3 INT8 TOPS) is a **48×** nameplate
ratio, gated on the fabric carrying 512 bytes/cycle (512 GB/s at the truncated
1 GHz class-0 clock), and `VaTurboEn` remains off in production. Its GPT-2
proof is narrower than a QEMU throughput run: `tools/va_select.py` executes
pinned `distilgpt2@2290a626` on `software-reference-v2` at live AccTile
geometry and selects INT8 K-group-128 blocks with an FP16 `lm_head` —
**0.369× FP32 weight bytes**, perplexity **−0.1 % / −0.3 %**, top-1
**0.973 / 0.9745** on calibration/held-out. B1 QEMU parity
(`b1-parity-20260929-r10-queue`) separately proves OpenSBI plus the v2
descriptor/queue path (`ai.enq`/`ai.qfence`/`ai.poll`, ticket and completion
word), not GPT-2 inference. So the ~50× is measured cycle residency on the SoC
model, the 48× is a fabric-gated nameplate analysis, and neither is measured
MAC/s or model inference throughput.

### VA-Turbo recipe namespace — banks, k-groups and the error framework

`va_turbo_select` (`corev_apu/ai_island/include/g6lc_ai_policy_pkg.sv`) decodes a
request into a bounded execution plan over a 5-bit namespace
`{bank[1:0], subcode[2:0]}` — 32 IDs in four 8-entry banks. Two frameworks
explain every ID: the **cycle model** `cycles ≈ steps + β(fmt)·read_beats + 11`
(`steps = m·n·⌈k_bytes/lanes⌉`; β = 1.14 FP32 / 1.28 FP16 / 1.56 INT8 / 2.13
INT4 — residency is worth *more* after narrowing, so the stack is mildly
super-multiplicative), which fixes which work term a family can move; and the
**bound kind** each recipe declares, because relative and absolute error are not
interchangeable.

| Family (IDs) | `steps` | `beats` | Retirement |
|---|:-:|:-:|:-:|
| narrowing (1/3/17, 4–7, 18–20, 29) | yes | yes | – |
| residency (16, 17) | – | yes | – |
| zero-skip (2) | yes | – | – |
| grouping (9–15) | – | – | yes — **blocked: one C write port** |
| approx arithmetic (21/25/27/28/30/31) | – | – | – (needs an RTL consumer that does not exist) |

**Bank A — representation (0–7):** how data is stored. **Bank B — concurrency
& placement (8–15):** how work is grouped; all EXACT, all measured at zero
speedup today because `steps` floors at `m·n` through the single C port.
**Bank C — reuse & predictive compression (16–23):** what is held and the
parametrised codecs — shape data once at load, then let the residency key make
every later job a hit. **Bank D — approximate arithmetic (24–31):** what the
MAC itself computes.

| ID | Bank | Recipe | Mechanism & required evidence | Bound |
|--:|---|---|---|---|
| 0 | A | Native fallback | No transformation; never asserts `apply` | EXACT |
| 1 | A | Lossless repack | Proven exact narrowing — elements round-trip into a narrower container; integer target = 0 ppm, float target pays 1 ppm regroup | EXACT |
| 2 | A | Zero-skip | Skips MAC steps on **proven** integer-zero products (`exact_zero_proven`); float zero-skip forbidden (0×inf/NaN ≠ 0) | EXACT |
| 3 | A | Lossless repack | Twin of 1 | EXACT |
| 4 | A | FP32→FP16 codec | Fixed target; FP32 source + `range_safe` | REL 977 ppm |
| 5 | A | FP32→BF16 codec | Fixed target | REL 7,828 ppm |
| 6 | A | FP32→scaled-INT8 codec | Needs `scale_valid`; error is absolute per element, hence FULL | FULL, 127 lv (~7,892 ppm) |
| 7 | A | FP32→FP8 E4M3 codec | Needs `scale_valid` — 8 bits cannot cover range unscaled | REL 128,907 ppm |
| 8 | B | Baseline control | `fallback_only` | EXACT |
| 9 | B | 2 outputs share A | Column pair, `groups_log2`=1; needs independent banks + free accumulators; pair inherits `reuse_b` | EXACT |
| 10 | B | 4 outputs share A | `groups_log2`=2; refused rather than silently downgraded | EXACT |
| 11 | B | Pack independent jobs | `separate_jobs`; `ready_jobs` + independence proof | EXACT |
| 12 | B | 2-job pack | `separate_jobs`, `group_limit`=2 | EXACT |
| 13 | B | Occupancy grouping | Rows for TALL/`n=1`, else columns; emits `tail_outputs` | EXACT |
| 14 | B | Read-order reorder | `order_only`, `groups_log2`=0; needs ≥2 bank groups | EXACT |
| 15 | B | Job pack (max) | `separate_jobs`, `group_limit`=`max_groups` | EXACT |
| 16 | C | **Resident A/B** | `reuse_a`/`reuse_b` skip the operand stream on a key hit `(ptr, shape, ldb, fmt, epoch)` — the only measured node and only harness consumer | EXACT |
| 17 | C | Narrow + resident B | Lossless narrowing composed with `reuse_b` — the pattern `va_turbo_compose` generalised; needs `reuse_b_valid` | EXACT (≤1 ppm regroup) |
| 18 | C | Caller codec | `approx_param[1:0]`: 0 FP16 / 1 BF16 / 2 INT8 / 3 **FP8 E5M2** (code 3 made E5M2 reachable — its 265,625 ppm bound existed with no path to it); needs `reuse_a_valid` — convert once at load, reuse at target | REL/FULL by param |
| 19 | C | Predictive quant | INT8 quantise *without* narrowing — lowers entropy in place for a later compression stage | FULL, 127 lv |
| 20 | C | Narrowing INT8 | Quantise + shrink; needs `approx_param_valid` | FULL, 127 lv |
| 21 | C | Truncated mantissa | `approx_param` = retained bits; trunc ladder `1e6(2u−u²)` | REL trunc |
| 22 | C | Prefetch plan | `control_only` — scheduling advice, zero arithmetic change; still needs a fresh window | EXACT |
| 23 | C | Context separation | `control_only` — isolates execution contexts | EXACT |
| 24 | D | Baseline control | `fallback_only` | EXACT |
| 25 | D | Truncated products | Trunc-mantissa, parametrised bits | REL trunc |
| 26 | D | **Invalid** | No established bound derivation; `eps = 20'hfffff` — a refusal sentinel, never a number | NONE |
| 27 | D | Mitchell product | `(1+ma)(1+mb) ≈ 1+ma+mb` drops the `ma·mb` term; reports the *uncorrected* ¼ supremum (not the textbook 11.1% log-domain figure) | REL 250,000 ppm |
| 28 | D | Mitchell variant | Metadata identical to 27; correction unspecified → deliberately **not emulated** | REL 250,000 ppm |
| 29 | D | INT4 codec | 7-level quantise + narrow; needs `approx_param_valid`; predicted top of the stack | FULL, 7 lv (147,961 ppm) |
| 30 | D | Truncated products | Trunc-mantissa | REL trunc |
| 31 | D | Truncated products | Trunc-mantissa | REL trunc |

**Bound kinds:** EXACT (reorganises work, arithmetic untouched, error
identically zero) · REL (per-product relative) · FULL (integer quantisation —
per-element error is absolute; a quantised small element can be perturbed 100%,
so no relative bound exists) · NONE (refusal). **Admission is dual-gated:** both
the analytic bound and the caller's measured ppm must fit the geometric level
ladder (`100 ppm × 2^level`, saturating at 100%); `κ = sum|p|/|sum p|` absorbs
cancellation, is data-dependent, is a *required* input, and `κ < 1` fails
closed. A measured bound that fits its level is only as good as its sample —
GPT-2 selection therefore measures error on a calibration passage and
re-measures on a disjoint held-out passage. Recipes whose corrections can only
*reduce* error (21/25/27/28/30/31) report the uncorrected supremum.

**The evidence window is the per-node reset:** `REG_OFF_VA_TURBO_WINDOW`
(`0x0F14`) arms the caller's claim that level, recipe and epoch still match the
evidence; a write to any of those registers clears it, and the host
`EvidenceWindow` additionally tracks tensor identity, numeric format and
approval profile — coordinates that are *not* in the register map. **Composition
(`va_turbo_compose`)** unions orthogonal fields, refuses conflicts (two
conversion targets, two group geometries), adds per-product error terms (an
exact stage contributes 0, so lossless stacking is free and stacking can never
launder error), re-gates the budget from the *request* rather than inheriting an
input plan's level, and recomputes the window from the endpoint — `mac_step` is
a property of the final format, so summing stage windows would charge a window
that never existed. `va_turbo_compose(a,a) = a` is an exact law.

**Three things called "grouping" that are different:** (1) *k-group
quantisation* — the GPT-2 recipe quantises weights per (row, K-group-128) and
dequantises each island K block before the fp32 sum; the group is the *scale
granularity* along the reduction axis and costs no extra device work because the
K-split already exists (1,350 blocks in the 256-token pass). (2) *va_panels /
named-panel schedule* — the catalog `512×512×k`, `512×256×k`, `1024×128×k`
(`k ≤ 512`) cut with fewest descriptors → most exact panels → wider N; the
768-column layer lands on one 512 + one 256 panel, which is what the two-slot
resident-B directory alternates hits on. (3) *flat panel mapping* — rows stored
at a per-job `2^pitch` turn the K bound into a byte capacity, so a `256×1024`
INT8 panel is one job and one resident key instead of an accumulate-chained
pair.

**The ai-tensor parameterisations that implement it.** `AiTensorLinear`
(`ai-tensor/python/ai_tensor/torch_backend.py`) exposes `quant` — the host-side
recipe knob the GPT-2 selection ran over:

| `quant` | Parameterisation | Storage | Island execution |
|---|---|---|---|
| `none` | Layer's own float dtype, as the device grant admits | fp32/bf16/fp16 | native exact |
| `int8-dynamic` | Symmetric INT8: weights quantised per *(channel, K-group)* once at construction; activations quantised per *(row, K-group)* at call time; scale = group abs-max (clamped 1e-12) / 127 | 1 B/elem + f32 scales `[rows, groups]` | exact i32 accumulation on the island per K group; host dequantises each block with `a_scale × w_scale` and sums in fp32 |
| `fp8-e4m3` / `fp8-e5m2` | Same grouping; scale maps the group max onto the format's largest finite value; codes are RNE + saturating | 1 B/elem | island multiplies the raw FP8 pairs and accumulates f32 per K group; host applies the two group scales |
| `bf16` / `fp16` | Weights cast once, activations cast per call — a *precision* recipe, no scales | 2 B/elem | island BF16/FP16 multiply with ordered FP32 accumulation, K-chained through accmode 01 |

`group_k` (default 128) is capped to the layer's `k_block` — the island K block
itself: on flat-panel parts `caps.max_k(m, n, elem_bytes)` (byte-capacity banks),
on legacy parts `AccTileK`. The group *is* the K-split boundary, so finer scales
cost no extra device work — that is the "1,350 blocks cost nothing" claim in the
GPT-2 pass. Grouped layers therefore issue **one island job per K group**;
ungrouped float jobs instead take the largest K the banks admit for that `m`
(decode `m=1` is bound by the B bank alone) and chain through accmode 01, whose
seeded reduction is bit-identical to one long ordered reduction. An island
refusal falls back to `nn.functional.linear` and is recorded in `stats` —
offload is opportunistic, never silent.

**What the GPT-2 example actually uses:** `quant="int8-dynamic", group_k=128`
on every transformer block (24/24 offloaded at live AccTile geometry on
`software-reference-v2`), with `lm_head` kept **FP16** — the tied head is both
the most sensitive layer and 47% of the weight bytes, and quantising it failed
top-1 at every tested group size (INT8 g128 → 0.855, g64 → 0.847), while
per-row/per-channel W8A8 without grouping failed outright (+56% perplexity,
top-1 0.553). The selected recipe — INT8 K-group-128 blocks + FP16 `lm_head` —
is what yields 0.369× FP32 weight bytes at perplexity −0.1%/−0.3% and top-1
0.973/0.9745. The Diffusers path selects `int8-dynamic` g64 or `bf16` for UNet
by the same mechanism.

**Execution reality:** only IDs **0 and 16** run on hardware, and 16 only on
`AiCfgVaTurboTest` — production `g6lc_ai_island_top` ties runtime reuse off
until a descriptor/MMIO ownership ABI exists. Every approximate ID is
`emulated-only`, `apply` stays false until a measured error bound exists, and
`VaTurboEn = 0` in the live package. The measured stack composes 0 → 16 →
1/3 → 4/5/6/20 → 29: FP32 669 → +residency 523 → BF16-lossless 349 →
INT8-lossless 189 → **INT8 + residency 139 cycles = 4.813×**, with
INT4 + residency ~75 cycles (~8.9×) predicted only. See
[`architecture/ai-matrix/va-turbo.md`](architecture/ai-matrix/va-turbo.md) §8–§9
for the derivation tables and [`log-2026-09.md`](architecture/ai-matrix/log-2026-09.md)
for the receipts.

**Read of the whole namespace.** `va_turbo_select` routes every ID through one
of eight class gates (`g6lc_ai_policy_pkg.sv:709`), each gate carrying its own
predicate — so a recipe can never acquire evidence it did not ask for:

| Class gate | IDs | Gate predicate |
|---|---|---|
| `fallback_only` | 0, 8, 24 | none — always selectable, never applies |
| `lossless` | 1, 3, 17 | proven exact-narrow target; integer target = 0 ppm, float accumulator adds the 1 ppm regroup site |
| `zero_skip` | 2 | integer format + `exact_zero_proven`; float formats refused |
| `conversion` | 4–7, 18–20, 29 | FP32 source + `range_safe`; FP8 targets need `scale_valid`; 18 needs `reuse_a_valid`; 20/29 need `approx_param_valid` |
| `grouping` | 9–15 | `regular_layout`; `separate_jobs` needs `independent_jobs`; `order_only` needs ≥2 bank groups; group size bounded by `max_groups`/`group_limit`/`free_accumulators`/`bank_groups` and the `min_group_bytes`/`row_bytes` floors |
| `reuse_only` | 16 | `reuse_a_valid` or `reuse_b_valid` |
| `control_only` | 22, 23 | no arithmetic resource — still requires a fresh window |
| `approx_products` | 21, 25–28, 30, 31 | needs a compiled-consumer bit + approval-profile bit + armed window; none exist |

**How codecs, subgroups and recipes are founded on the evidence principle:**
every mechanism exists to make error a *per-node* claim that resets on a
context change, and to refuse rather than assume when evidence is absent —

| Mechanism | Principle it enforces |
|---|---|
| Bound kind per ID | Error is per-node: EXACT / REL / FULL are not interchangeable (a quantised small element can be perturbed 100%, so integer recipes take absolute FULL bounds — treating them as REL would badly understate integer error) |
| eps ladder | Supremum, not expectation: correction terms that can only *reduce* error are excluded, so the bound never encodes an unmeasured improvement |
| Required evidence | Fail-closed admission: missing `scale_valid` / `range_safe` / `approx_param` / `κ<1` → refuse, never assume; `20'hfffff` is a sentinel, not a number |
| `fmt` in the residency key | A codec **changes the node**: narrowing rewrites `numfmt`, so the residency key misses by construction — the valid pattern is convert-once-at-load then reuse-many, which is exactly what recipe 18's `reuse_a_valid` gate encodes |
| Work-term ownership | A recipe can only save the term it touches: narrowing → `steps`+`beats`, residency → `beats`, grouping → retirement (blocked), approx arithmetic → nothing measurable without a datapath consumer |
| supported vs eligible vs apply | `supported` = a selection predicate exists; `eligible` = metadata/resource predicates pass; `apply` additionally needs `VaTurboEn` + subcode/benefit/codec/float gates + matrix plane + queue, runtime enable and level >0, a compiled-consumer bit, an approval-profile bit, and the armed window — listing ≠ arming |

The **heuristic sub-bank** follows the same principle at the data level: it is
*generated from measurement*, not authored — each candidate `(precision,
groups)` entry carries its own measured p95 tile error, entries outside the
budget and precision classes the accuracy study found dominated (BF16 at 10× the
FP16 error at identical `k_bytes`, FP8 E4M3/E5M2 at 3.3×/6.5× the INT8 error,
INT4 at ~25% tile error, both approximate-multiplier topologies that buy no
concurrency) are refused, and a short bank is **reported short** rather than
padded — padding to 8 or 32 with unmeasured topologies would be the "stub that
looks like a capability" failure mode the principle exists to prevent. Legitimate
growth paths are `3 precisions × 4 tile-k classes = 12` entries and lane
provisions at 32/64 lanes, each needing the accuracy harness re-run per tile-k.
Three of eight requested entries are admitted today: FP32 (exact), FP16 (0.0296%
measured error), INT8 (1.4892%).

**The geometric budget ladder.** `va_turbo_budget_ppm` doubles per level from
100 ppm — level *L* admits `100 × 2^L` ppm, saturating at 1,000,000 ppm (100%).
Level 0 is the native/exact plane. Worked bounds: FP16 at κ=1 (977 ppm) fits
level 5 and fails level 1; the documented INT8 tile error of 18,527 ppm fails
level 8 (12,800) and fits level 9 (25,600). A level above 0 additionally
requires a *measured* ppm — the analytic bound cannot see the data, and a
measured bound is only as good as its sample — so admission is always
dual-gated, never one-or-other. `va_turbo_compose_ppm` =
`(eps_ppm × κ_q8 + 255) >> 8` fails closed on `κ < 1` or a composed bound above
100%. `REG_OFF_VA_TURBO_LEVEL` (`0x0F04`) stores the request;
`PMU_OFF_VA_TURBO_LEVEL` (`0x0F08`) copies the *applied* level when the job
completes — which today is always 0, because `apply` never asserts.

**Per-node evidence, and where tensors enter.** The "node" is the tuple
`(level, recipe, epoch, tensor identity, format, approval profile)`; five
registers hold its claim — `REUSE_EPOCH` `0x0F00`, `VA_TURBO_LEVEL` `0x0F04` +
PMU `0x0F08`, `VA_TURBO_RECIPE` `0x0F0C` + PMU `0x0F10`, `VA_TURBO_WINDOW`
`0x0F14` + PMU `0x0F18`. A write to level, recipe or epoch clears the window
claim (on the virtual card, even a rewrite of the same value); the PMU copies
are taken at job completion, so a later write cannot rewrite a finished job's
evidence. Tensor interplay happens at exactly four seams:

| Seam | Tensor dependency |
|---|---|
| Residency key | Per-operand `(ptr, shape, ldb, fmt, epoch)` — the B key `ptr_b, n, k, ldb, fmt, epoch` omits `m` (a weight panel survives across decode tokens), the A key `ptr_a, m, k, lda, fmt, epoch` omits `n` (an activation tile survives across output columns). Overlap, a GEMM error or a C-store error drops residency; a completion-beat error does not. `fmt` is in the key, so a conversion recipe misses by construction — convert-once-then-reuse |
| Epoch invalidation | `ReuseLease::invalidate` advances `0x0F00` after a writer touches A or B — hardware does not snoop the writer. New epoch misses, same epoch hits; a regressed epoch misses with one slot but still hits with `ReuseBSlots ≥ 2` while that panel remains resident |
| κ and flatness | `κ = sum|p|/|sum p|` is computed from the *actual* operand tensors — it is the measure of cancellation and cannot be defaulted; `flat_q8` parameterises the FULL quantisation bound by the tensor's observed flatness, and `kappa_window_q8` carries the accumulation-window term when `window_matched` |
| Measured ppm | Per-tensor sample, not a property of the recipe: GPT-2 bounds are measured on a calibration passage and re-measured on a disjoint held-out passage; the 18,527 ppm INT8 figure is bound to that tile and data |

Tensor identity is deliberately *not* in the register map — the host
`EvidenceWindow` records it alongside format and approval profile and clears its
own claim when any changes; the hardware trust boundary remains the conjunction
of the five `apply` predicates, none of which currently exist in a production
consumer.

### The ai-tensor seams that make it executable (SI Tensor)

Every host-side customization is a *mirror* of a hardware contract — host pitch
= RTL pitch, host reuse flags = RTL key fields, host group boundary = RTL K
block, host caps = published CAP words — so the optimizations hold because the
host reads `Caps` and computes the same answer the sequencer will, never an
approximation of it.

| Seam | Customization | What it unlocks | Evaluation |
|---|---|---|---|
| Capability geometry | `Caps.bank_{a,b}_bytes` → `flat_panels`; `pitch_bytes` = `next_pow2(⌈row_bytes/lanes⌉)`; `fits`/`max_k` | Byte-capacity K bound: a `256×1024` INT8 panel is **one job + one resident key** instead of an accumulate-chained pair; `max_k` makes decode `m=1` bound by the B bank alone — the honest asymmetry | Load-bearing: flat panels are what make residency survive the K-split at all; host fit uses the same shift-addressed formula as `gemm_seq`, so a prediction can't disagree with admission |
| Named-panel schedule | `va_panels(macs)` catalog `512×512×k / 512×256×k / 1024×128×k`; `choose_va_blocking` = fewest descriptors → most exact panels → wider N; `_adjacent_reuse` derives `reuse_a`/`reuse_b` from tile indices | The 768-column layer deterministically lands on 512+256 — the alternation `ReuseBSlots=2` exploits; hits predicted from schedule *shape*, same key fields computed positionally | Correct by construction, and gated: `exact_reuse_for_call` sets flags only when the tiling shows an adjacent tile can skip — a K-split correctly reads both operands because consecutive K blocks differ in `ptr_b` |
| `AiTensorLinear` | `group_k = min(group_k, k_block)`; weights quantise per *(channel, K-group)* once at construction, activations per *(row, K-group)* at call; i32 accumulates **on the island**, only `a_scale × w_scale` dequant on host | The scale group **is** the K block, so finer scales cost zero extra device work (the 1,350-block pass adds no jobs); the right static/dynamic asymmetry; no new ISA needed | Weights-static/activation-dynamic is the correct split; K-group is what made INT8 reach top-1 where per-row/per-channel W8A8 failed |
| Dual-path `_island_matmul` | Ungrouped floats chain K blocks through `flags.accmode=01` (`c_init` seeds each reduction from previous C); grouped jobs run one job per group + host fp32 sum | Long-K is **bit-identical** to one ordered reduction, no host re-summation; `Caps.accumulate` gate refuses `c_init` unless `CAP_ACCMODE` grants it | Same fail-closed principle as the recipe namespace — never silently ignored |
| Calibrated cost model | `IslandModel` from measured AI_JOB records (8 B/cycle, 1.005 cy/beat, 512 lanes, ~70 fixed); `archetype` keys on workload class A1 decode / A2 prefill / A3 conv / A4 K-chain, never a model name; `RECIPES` = measured-best per class | Offload/host and recipe-per-layer decisions from the CAP window; A1→INT8 g128+FP16 head, A3→INT8 g64 (g128 measurably failed 30.7 vs 35.0 dB PSNR); `recipe_for` refuses ungranted formats | Derived, never overrides a measured record, never a TOPS claim |
| Emulation/quality harness | `va_turbo.py`/`pipeline.py` carry `steps + β·beats + 11` with β validated out-of-sample on the lane axis (16-point spread = 0) plus `MEASURED_DECODE*` n-sweeps; `va_turbo_net.py` runs a real transformer stack (LN/softmax/GELU/residual stay FP32); `policy.py` `reuse.bind` emulates the key/`last_read` semantics across soft island, QEMU, virt card, TCP agent | Recipes are measurable *before they exist*; per-tile error compounding through a real architecture is answered; the same schedule yields the same hit/miss verdict on every backend | Honest caveat retained: random-weight nets measure *propagation*, not trained-model accuracy — GPT-2 perplexity is the only real-checkpoint evidence |

The six seams in detail:

1. **Capability geometry (`device.py` `Caps`).** `flat_panels` is true only when
   the island publishes both `CAP_OFF_BANK_A_BYTES` and `CAP_OFF_BANK_B_BYTES` —
   a part publishing 0 keeps the legacy `k ≤ AccTileK` box, honestly. On
   flat-panel parts, `pitch_bytes` reproduces the sequencer's row addressing:
   `next_pow2(⌈row_bytes/lanes⌉)` lane-words per row, so bank addresses are a
   shift (the RTL asserts `PeLanes` power-of-two for exactly this). `fits` boxes
   a job by `n·pitch ≤ bank_b` and `m·pitch ≤ bank_a` with `k ≤ 0xFFFF`;
   `max_k` inverts it — the largest pitch that fits *both* banks — so the host
   computes the same admission answer `ST_CHK`/`cap_ok_c` will. That is what
   turns a `256×1024` INT8 weight panel into **one job and one resident key**
   instead of an accmode-chained pair that alternates `ptr_b` and can never hit.

2. **Named-panel schedule (`device.py` `va_panels`/`choose_va_blocking`/
   `_adjacent_reuse`).** The panel catalog is geometric, not learned: at 512 MAC
   issue it is `512×512×k`, `512×256×k`, `1024×128×k` (half- and quarter-N
   variants of the full tile). Selection ranks candidates by **fewest
   descriptors, then most exact panels, then wider N**. Reuse is then *derived
   positionally*: for adjacent tiles `(prev, tile)`, `reuse_b` iff the previous
   tile shares `j0/t0/tn/tk` (same B address, shape, leading dimension — `m`
   deliberately absent, as the RTL key does), `reuse_a` iff it shares
   `i0/t0/tm/tk`. `tile_can_reuse`/`exact_reuse_for_call` and the directed
   `plan_gemm_s8_va_turbo_test` enable the flags **only** when this analysis
   finds an adjacent skip — so a K-split correctly reads both operands (the two
   K blocks have different `ptr_b`), matching the measured K-split residency
   miss. The flags are never optimistic.

3. **`AiTensorLinear` (`torch_backend.py`).** The `quant` modes implement the
   narrow codecs entirely host-side: `_quantize_groups` computes
   `scale = group abs-max / qmax` per *(row, K-group)* — INT8 `qmax=127` with
   round-clamp; FP8 via `encode_fp8` RNE-saturating — returning
   `codes[rows,K]` plus `scales[rows,groups]`. The invariant that makes it
   free is `group_k = min(group_k, k_block)`: the scale group boundary **is**
   the island K block, so each group is one ordinary island job — the finer
   scales cost zero device work beyond the K-split that already exists. The
   static/dynamic split is the right one: weights quantise once per *(channel,
   K-group)* at construction (resident-panel candidates), activations quantise
   per *(row, K-group)* at call time. i32 accumulation stays **on the island**;
   only the `a_scale × w_scale` dequant and fp32 group sum run on host — no new
   instruction was needed.

4. **Dual-path `_island_matmul` + accmode 01 (`torch_backend.py`,
   `device.py` `gemm_native`).** Ungrouped float jobs take `k_block =
   max_k(m, n, elem_bytes)` — the largest K the banks admit *for that m* — and
   chain blocks with `flags.accmode=01`: the device seeds each block's ordered
   reduction from the previous C, so a K-chained product is **bit-identical** to
   one long ordered reduction (`+review_flat`: equals the `k/2+k/2` accumulate
   pair bit for bit) with no host-side float re-summation. Grouped jobs instead
   run one job per K group and sum in fp32 on host — the honest trade, since
   quantisation breaks bit-exactness anyway. `gemm_native(c_init=)` is refused
   unless `Caps.accumulate` (`CAP_ACCMODE` bit 0) grants it — the request is
   never silently dropped to plain mode.

5. **Calibrated cost model (`cost_model.py`).** `IslandModel` holds measured
   constants only — 8 B/cycle port, 1.005 cycles/beat, 512 lanes, ~70-cycle job
   overhead — calibrated on the live `g6lc64_ai` SoC bench records, and
   `from_caps` derives the same shape from `dram_gbps`/`clock`/`macs_cycle` for
   other SKUs. `gemm_cycles` decomposes a job into `la`/`lb` (operand loads,
   zeroed on residency), `mac` (`m·n·⌈k·eb/lanes⌉`), and the exposed
   `store_tail` after the overlapped trail store. `archetype` maps the shape to
   a class — A1 decode (`m≤4`, bytes-bound), A2 prefill (MAC-bound), A3 conv
   (K-group sensitive), A4 K-chain — and `RECIPES`/`recipe_for` hand back the
   **measured-best** recipe per class (A1 INT8 g128+FP16 head; A3 INT8 g64 or
   BF16 when granted), refusing formats the caps don't grant. It decides
   *offload vs host* and *which recipe* — it never overrides a measured record
   and never turns a projection into a TOPS claim.

6. **Emulation/quality harness (`va_turbo.py`, `pipeline.py`,
   `va_turbo_net.py`, `policy.py`).** `pipeline.py` implements the cycle model
   as functions — `steps_for`, `beats_for`, `model_cycles` — where
   `beta = 1 + 9/row_bytes` is *exact* on all 49 measured points (7 formats × 4
   lane counts × 3 k values, residency matrix, decode shape), and carries the
   measured decode n-sweeps showing the residency ratio converge to its closed-
   form ceiling (FP32 resident-B: 1.859×→2.000× against the 2.141× ceiling).
   `va_turbo.py` emulates each recipe's *arithmetic* on host tensors to score
   quality against the FP32 reference — predicting what a consumer would be
   worth. `va_turbo_net.py` answers the compounding question: runs the whole
   transformer graph twice (recipe vs `native-fp32` emulation, with
   LN/softmax/GELU/residuals kept FP32 as the real island/host split) and
   measures output divergence — honestly flagged as *propagation through a real
   architecture* on random weights, not trained-model accuracy.
   `policy.py` `OperandReuse`/`reuse.bind` emulates the residency key and
   `last_read` verdicts, and is shared verbatim by the host simulator, soft
   island, QEMU, virtual card and TCP card agent — which is why one schedule
   produces one hit/miss verdict everywhere.

The deepest enabling decision is **fallback discipline everywhere**: an island
`_refusal` falls back to `nn.functional.linear`, a missing cap refuses the call,
an unfit recipe stays unlisted, an unarmed window stays unarmed — so the
aggressive paths degrade to exact, never to wrong. The standing limits stay in
force: all approximate recipes are `emulated-only` (`apply=false`, production
reuse tied off pending an ownership ABI); residency does not survive a K-split
on the single-slot key (order K-outer/N-panel-inner, or use flat panels);
derived cycle numbers below a measured SoC point at that geometry remain
projections.

`IslandFpEn` is **on** for `g6lc64_ai` since 2026-09-30 (the core-side T0 tile stays INT8);
`PolicyCodecEn`/`PolicyBenefitEn` and `VaTurboEn` remain off in production. Open on the
ladder: the V1 SoC measurement, full-geometry synthesis of a cluster SKU, cross-job B
prefetch (designed), the strict `g6lc64_smt2_ai` boot, and the SoC runs of the coherence /
multi-core / OoO discriminators on a clean remote model. Every ladder figure is derived
from measured per-beat/per-issue costs until a SoC point exists at that geometry; PDK
timing, DFT/ATPG and full-SoC compliance remain separate gates.

Start with the [scaling note](architecture/ai-matrix/scaling-100tops.md) (the 100-TOPS
definition, the plane split and the batch-1 trap), the running
[log](architecture/ai-matrix/log-2026-09.md) (every measured/derived/void result with its
instrument), the [island status](corev_apu/ai_island/README.md),
[ai-tensor](ai-tensor/README.md), the [B3 evaluation](g6lc_qemu/README.md#native-tensor-evaluation-and-optimization),
and the docs-site page [SI Island](https://etcimon.github.io/GSys-LibreCore/corev-apu/ai-island).
Local checks in minutes: `test ai-ops-bench` (8-lane bench, seven formats), `test ai-scale-ladder`,
`verify --formal` (flat-panel proof), `verif/regress/ai-matrix-directed.sh`; SoC runs use the
remote proxy with the oracle controls in the suite.

---

## The build platform

More than a CPU: this repository is the anchor of an **agentic-first, build-platform-led flow** that
carries a RISC-V design from *core* to *finished product* — CPU ⇄ uncore ⇄ motherboard ⇄ foundry.

A self-contained Bun + TypeScript platform ([`build-platform/`](build-platform/)) is the spine. One
typed control surface ([`.config.ts`](.config.ts)) parameterises the whole SoC; one command drives
every layer. It has **zero runtime dependencies** and works on Windows, Linux and macOS.

| Layer | Command | Guide |
|---|---|---|
| **Develop the CPU** | `g6lc-build verify` / `test` / `diag run` | [`AGENTS.md`](AGENTS.md) |
| **Static timing** | `g6lc-build timings` (Rust analyser in `sv-timing/`; FO4 estimates only — see [`sv-timing/ALGORITHMS-EXPERTS.md`](sv-timing/ALGORITHMS-EXPERTS.md)) | [`sv-timing/AGENTS.md`](sv-timing/AGENTS.md) |
| **Remote test harness** | `g6lc-build remote py -- <runner>` (isolated upload + artifact pull) | [`verif/regress/remote/`](verif/regress/remote/) |
| **Select / build a board** | `g6lc-build mb list` → `mb select <id>` | [`AGENTS-motherboard.md`](AGENTS-motherboard.md) |
| **Bring in uncore IP** | `g6lc-build vendor list` → `vendor sync <id>` | [`AGENTS-vendor.md`](AGENTS-vendor.md) |
| **Adapt to a foundry** | `g6lc-build tech status \| plan \| check` | [`AGENTS-technology.md`](AGENTS-technology.md) |

### `out_rtl` / FO4-optimization workspace

`out_rtl` is a tracked symlink to the gitignored
[`build-platform/workspace/hyp/`](build-platform/workspace/hyp/) directory. It
carries FO4-optimization copies/redesigns of the `core/` and `corev_apu/` RTL
(for example `hyp_redesign_core_8fo4/` and `hyp_redesign_corev_apu_8fo4/`) and
their analysis records. It is not the functional reference: Linux/OpenSBI
behavior remains anchored in `core/` and `corev_apu/`. Use the workspace for
caller-aware restructuring, pipeline windows and module splits that reduce
structural FO4 while preserving OoO/SMT2 retirement and protocol semantics; an
sv-timing screen is not STA, mapped synthesis, or boot qualification.

A representative deep-redesign prompt is:

> "Can you analyze the code base at build-platform/workspace/hyp/ and its analysis/ files regarding redesign with consideration for the core/ and corev_apu/ RTL as a sound linux-bootable reference, with the most particular focus along the methodological inferences made from the reasoning patterns rooted in AGENTS-code-philosophy.md (in which AGENTS-code-philosophy.md, AGENTS-SMT2-opensbi-reasoning-pattern-workflow.md, AGENTS-g6lc-opensbi-dev-heuristics.md is described) and top-level AGENTS-rt-learning-philosophy.md reading everything in its entirety, to further analyze the code bases along ooocoh/L3 and ai_island and proceed comprehensively with reference to opensbi source and with a lessened focus on testing while validating as necessary in consideration with core configurability along a comprehensive elaboration using the capabilities inferred with more efficient methodology, in reducing FO4 in the hypotheticals while fixing opensbi/linux boot from underlying understanding of the implied systemverilog exactedness required inferring large pass aggregated updates on making the core retire instructions properly with OoO and smt2 in the new redesign while using sv-timing and understanding from ALGORITHMS-EXPERTS.md to measure calibrated pipeline stages and windows respective to solution flexibility with n-issues along carry_over caller reference search implementing solutions that reduce FO4 and latency with consideration for openroad synthesis without running it, going as far as splitting modules into files, functional redesigns and refactors with caller consideration, without constraints, which aims at an objective of 8 FO4 with functional separation of concerns on caller purpose leading up to solutions, while considering high fo4 execution paths as latency bubble-up/contention points that are not offset by OoO requiring a more structural 8 FO4 and completing with verilator opensbi boot test/debugging and/or preparing to be valid for it, and make a plan which iterates all changed modules and callers to evaluate all execution paths on the hyp-redesign for restoring valid opensbi/linux retiring from the systemverilog logical structuring and anticipated gating and flow through abstract tracing, implementing by first creating a task for each high fo4 execution path file/module to be reduced using the reasoning methodologies?"

Full command set: `status`, `doctor`, `probe`, `diag`, `man`, `setup`, `tools`,
`vendor`, `mb`, `tech`, `build`, `test`, `verify`, `timings`, `tensor`, `clean`,
`config`, `remote`, `g6q`, `g6b` — the registry is
[`build-platform/src/cli/registry.ts`](build-platform/src/cli/registry.ts).

All of it is **opt-in and additive** — the defaults leave the classic CVA6 core and flow exactly as
they were. SoC / tape-out readiness is a first-class rule, not an afterthought: see
[`AGENTS.md` §0](AGENTS.md).

The `AGENTS*.md` layer is unusual and worth knowing about if you use SI tooling: it routes a question
like *"where does branch prediction live, in the spec and in the code?"* to a small set of spec
anchors and exact `file:line` loci instead of a whole-repository scan.

---

## Commercial licence & contact

**You do not need to contact anyone to use LibreCore.** The open path requires no registration, no
notification and no fee. Please don't buy something you already have — read
[`LICENSE.GSys-Commercial` §2](LICENSE.GSys-Commercial), which lists what the free licence already
gives you.

Get in touch if you want to ship closed silicon, keep your modifications private, need warranty and
IP indemnification, or want support and roadmap influence.

<div align="center">

### 💬 [**cimons.com**](https://cimons.com) — live chat

### ✉️ [**etcimon@globecsys.com**](mailto:etcimon@globecsys.com) — commercial licensing

</div>

When emailing about a commercial licence, it speeds things up considerably if you say:

- which LibreCore version or commit you are building from;
- whether you intend to **modify** the Covered Source, and roughly where;
- whether the Product will contain **proprietary soft IP** on the same die;
- your target process / foundry, and whether PDK adaptation is under NDA;
- expected volume and whether you need indemnification.

Also use these channels for CLA submission, naming questions, and security reports.

> Royalties are payable to **Etienne Cimon**, who owns the **GSys** brand (**not** a trademark).
> Commercial relationships are administered through **Multimedia Protection Inc.**, the
> contracting entity. **GlobecSys Inc.** is a separate corporation and is not the contracting
> entity. The structure of the executed agreement is otherwise at the rights holder's discretion.
> [`LICENSE.GSys-Commercial`](LICENSE.GSys-Commercial) is an **offer document** — it grants nothing
> until a separate written agreement is signed, and it is pending counsel review
> ([`AGENTS-todo.md`](AGENTS-todo.md) B1).

---

## Contributing

**Most contributions need no paperwork.** The licensing split decides:

| You are changing | Licence | You sign |
|---|---|---|
| **Tooling, docs, verification scripting, reference software** (tier T) | MIT, inbound = outbound | **Nothing** — just `git commit -s` (DCO) |
| **RTL and reference device trees** (tier R) | `CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial` | A CLA — [`CLA/ICLA.md`](CLA/ICLA.md) or [`CLA/ECLA.md`](CLA/ECLA.md) |

The RTL needs a CLA because the commercial path cannot exist without the right to sublicense. We ask
for a **licence, not an assignment** — you keep your copyright — and §2.3 of the CLA binds us to keep
your contribution available under `CERN-OHL-S-2.0` forever. Your consideration is acknowledgement in
[`CONTRIBUTORS`](CONTRIBUTORS); there is no revenue share. That asymmetry is real, and
[`CONTRIBUTING.md` §2](CONTRIBUTING.md) states it plainly rather than leaving you to find out later.

Two hard rules when touching **upstream** files: never alter a copyright line, SPDX identifier or
attribution notice (retention is a *condition* of our licence — Apache-2.0 §4(c), Solderpad §4), and
prefer adding a new file over editing an upstream one. New code is named `g6lc_*`; see
[`AGENTS-branding.md`](AGENTS-branding.md).

Before opening a PR: read [`AGENTS.md` §0](AGENTS.md), then run `g6lc-build verify` and
`g6lc-build diag run`; for config-package changes also run the isolated archive gate
`g6lc-build verify --lint --synth --remote --target <pkg>`. Full detail in
[`CONTRIBUTING.md`](CONTRIBUTING.md).

---

## Repository layout

| Path | Contents |
|---|---|
| `core/` | the CPU IP — pipeline, frontend, `ooo/`, `smt/`, caches, MMU, `include/` config packages |
| `corev_apu/` | SoC / uncore — coherence, L2/L3, CLINT/PLIC, FPGA platform, bootrom, testbench |
| `build-platform/` | the Bun + TypeScript build platform (MIT) |
| `sv-timing/` | Rust static-timing analyser (MIT) |
| `corev-mb/` | motherboard layer around the die |
| `verif/` | verification — `regress/` suites (incl. `regress/remote/` isolated harness runners), `tb/`, `tests/`, `core-v-verif/` (vendored) |
| `software/` | OpenSBI / Linux reference software and payloads |
| `vendor/` | vendored third-party IP (Ara, PULP tech cells, …) |
| `architecture/` | design notes and non-compiled scaffolding |
| `optimization/` | measured-optimization ledger — tasks and applied notes behind `AGENTS-optimization-tool.md` |
| `g6lc_bios/` | BIOS / boot firmware work |
| `g6lc_qemu/` | vendored QEMU snapshot and native tensor evaluation notes |
| `ai-tensor/` | SI tensor software experiments |
| `quantum_ai/` | quantum-SI bridge notes and code |
| `monorepo-soak/` | monorepo soak tests |
| `spyglass/` | Spyglass lint/CDC collateral |
| `pd/` | physical-design collateral and the `pd/pdk/` foundry drop-in seam (gitignored) |
| `tools/` | helper scripts and pinned tool sources (`spike`, `verilator-v5.008`) |
| `specs/` | hardware specification documents |
| `riscv-compilers/`, `riscv-dev/` | agentic bootstrap scaffolds for third-party submodules (see below) |
| `agents/`, `AGENTS*.md` | the agent-facing guide layer |
| `docs/`, `docs/website/`, `tutorials/` | documentation — [`docs/heritage.md`](docs/heritage.md) and the Next.js + Nextra docs site, published to [etcimon.github.io/GSys-LibreCore](https://etcimon.github.io/GSys-LibreCore/) by `.github/workflows/deploy-docs.yml` |

Files and directories under `core/` are for the core **only** and must not depend on the APU.

### Agentic bootstrap for submodules — `riscv-compilers/` and `riscv-dev/`

Two optional scaffolds let you drop a third-party project in as a git submodule and get an **agent-legible
development surface for it**: `riscv-compilers/` for compilers and toolchain components, `riscv-dev/` for
libraries and runtimes. An agent reads the checkout, writes architectural notes addressed to the next change —
loci, invariants, extension points, open questions — into `<submodule>/architecture/`, derives a self-contained
`AGENTS.md` family and queue beside them, and records the project's *own* build-and-test command as the gate for
"done". After that the submodule is developed through its own in-tree documents and the scaffold is out of the
picture.

By default nothing is committed: the surface is written into the checkout and left **untracked**, excluded
through the submodule's own local exclude file, so you can harness it privately without adding anything to that
project's history or to this repository. Advancing a project's **RISC-V support** — codegen, ABI, capability
detection, porting — is one supported use, engaged only when a submodule's recorded affinity or your prompt asks
for it; nothing is target-driven by default. Start at
[`riscv-compilers/README.md`](riscv-compilers/README.md) or [`riscv-dev/README.md`](riscv-dev/README.md), each
of which carries a ready-to-run promotion prompt.

---

## Tutorials

* **[Running Simulations](tutorials/running_sim.md)**
* **[ASIC Implementation](tutorials/asic.md)**
* **[FPGA Implementation and running an OS](tutorials/fpga.md)**
* **[Instruction Tracing](corev_apu/instr_tracing/README.md)**

---

## Acknowledgements

LibreCore exists because a large number of people published serious engineering work under licences
that permitted it: the **OpenHW Group**, **ETH Zurich** and the **University of Bologna** (the CVA6
and Ariane cores), **Thales DIS design services SAS**, **CEA** and **Univ. Grenoble Alpes / Inria /
TIMA Laboratory** (HPDcache), **PlanV Technologies**, the **PULP Platform**, **lowRISC**, **SiFive**,
and the **Regents of the University of California**. Full attribution is in [`NOTICE`](NOTICE) §4 and
in the files themselves.

"CVA6", "CORE-V" and "OpenHW" are marks of the OpenHW Group; "RISC-V" is a registered trademark of
RISC-V International. No affiliation or endorsement is claimed — see
[`TRADEMARKS.md`](TRADEMARKS.md) and [`docs/heritage.md`](docs/heritage.md).
