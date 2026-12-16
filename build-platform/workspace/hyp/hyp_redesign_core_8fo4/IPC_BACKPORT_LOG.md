# IPC Implementation Backport Log

Tracks every **structural** change made to the hyp8 core RTL (`core/`) in service of
raising per-core IPC past the ~1.0 wall. Each entry records the bottleneck it attacks,
the files touched, the config gate, area/timing notes, and verification status, so the
change set can be reviewed, backported, and kept in sync.

Context: the OoO backend is already 8-wide (`NrIssuePorts=8` drives dispatch/IQ/rename/
ROB/issue/writeback; decode s1–s3 is 8 lanes). The measured walls are **memory-side**:
- L1I$ is a Piton-era single-outstanding, miss-serialized fetch path (no MSHR);
  `empty` ≈ 50 % of retire slots = I-fetch stalls. IPC 0.40 @ DRAM lat0 → 0.10 @ lat120.
- WT write-through `wbusy` ≈ 1 store / 160 cyc fills wbuf → load replays → SMT stalls.

Design rule for this log: **correctness before performance**; every change is
config-gated (`g6lc_user_cfg_t` → `g6lc_cfg_t` via `build_config_pkg`), optional, and
must leave minimal configs elaborating. Prefetches are speculative/droppable — they
never fault and never write architectural state.

---

## Change log

### IPC-001 — Instruction-fetch prefetch into L2/L3 (Fix A) — IMPLEMENTED, pending sim

**Bottleneck:** L1I$ + frontend track ONE outstanding fetch; every I$ miss serializes
through the single-miss FSM to DRAM (~120 cyc). At realistic latency this is the dominant
`empty` bucket.

**Approach:** inject I$-miss-trained speculative read requests as a **third read port** on
`g6lc_hpdcache_subsystem_axi_arbiter`, so they travel the same `noc_req_o`/`axi_req_o`
path as real fills and warm L2/L3 (deep MSHRs). The L1I$ demand miss then hits L2
(~15 cyc) instead of DRAM. L1I$ FSM, frontend token logic, and the OoO backend are
untouched.

**Prefetcher:** `g6lc_ifetch_pf` (new, `core/cache_subsystem/`) — the proven
`g6lc_l2_pf` stream/stride engine copied and renamed (self-contained leaf; the core's
`Flist.g6lc_hyp8` does not compile `corev_apu`). Trained on physical I$-miss line
addresses; emits ≤1 candidate line/cycle; `NR_STREAMS` covers the SMT fetch interleave.

**Response routing (correctness-critical):** the read-response demux routes purely by
tid. Used read tids = {D$ MSHR ids `< 2^(W-1)`} ∪ {I$ `ICACHE_RDTXID = 2^(W-1)`} ∪
{D$ uncached `all-ones`}. Prefetch tid = `2^(W-1)+1` (= 9 @ W=4) — provably free.
Port-2 responses are drained and discarded (the L2/L3 fill is the point; data is not
needed by the core).

**PMA gate:** candidates are issued only when
`is_inside_execute_regions && is_inside_cacheable_regions && !is_inside_nonidempotent_regions`
on the physical address — speculative fills can never touch MMIO/non-cacheable regions.

**Files:**
- `core/cache_subsystem/g6lc_ifetch_pf.sv` — NEW (copy of `corev_apu/l2_cache/g6lc_l2_pf.sv`,
  module renamed; body identical = proven timing/stride logic). R-tier licensed.
- `core/cache_subsystem/g6lc_hpdcache_subsystem_axi_arbiter.sv` — read arbiter + demux N=2→3,
  `IPF_RDTXID` route, port-2 drain, prefetch skid/throttle (`ipf_skid_ff`, `ipf_out_ff`,
  `ipf_req_comb`, `gen_ifetch_pf`/`gen_no_ifetch_pf`)
- `core/include/config_pkg.sv` — `IFetchPfEn/Streams/Distance/MaxOut` in `g6lc_user_cfg_t`
  + `g6lc_cfg_t` + `check_cfg` legality asserts (streams≥NrHarts, pow2, MaxOut≤16,
  MEM_TID_WIDTH≥3)
- `core/include/build_config_pkg.sv` — user→resolved field mapping
- `core/include/g6lc64_hyp8_mc_config_pkg.sv` — enable + tune (Streams=4, Distance=16,
  MaxOut=8)
- `core/include/g6lc64_hyp8_config_pkg.sv` — same fields present but **disabled**
  (literal completeness; scalar/smt2 stay bit-identical)
- `core/Flist.g6lc_hyp8` — add `g6lc_ifetch_pf.sv`
- `verif/regress/remote/hyp8/Flist.hyp8_mc_sim` + `Flist.hyp8_sim` — add module (remote build inputs)
- `hyp_redesign_corev_apu_8fo4/Flist.hyp8_apu` — add module (combined APU build)
- `.licensing-tiers` — register `g6lc_ifetch_pf.sv` as R (LibreCore, derived from R-tier `g6lc_l2_pf`)

**Config gate:** `IFetchPfEn` (default 0 → off). Only `g6lc64_hyp8_mc` enables it
(`IFetchPfEn:1, Streams:4, Distance:16, MaxOut:8`). Base `g6lc64_hyp8_config_pkg`
carries the fields **disabled** (`En:0, rest:0`) — added in r2 after remote lint
showed Verilator rejects `'{...}` literals that omit struct members
("Assignment pattern missed initializing elements"), so every literal-building
config must name the new fields. `g6lc_cfg_empty` (`g6lc_cfg_t'(0)` cast) and
`check_cfg` (all asserts gated on `IFetchPfEn`) are unaffected when disabled.

**tid proof (MEM_TID_WIDTH=4):** read-response demux routes by tid. D$ read ids =
{miss `{way,set}` `<8`} ∪ {uncached `all-ones`=15}; I$ = `ICACHE_RDTXID`=8. Prefetch
`IPF_RDTXID = 2^(W-1)+1` = 9 — above the MSHR bound, distinct from icache/uncached,
free for W≥3 (asserted). No AMO/PTW read source exists on this channel (hpdcache read
port is a strict 2-way miss+uncached merge).

**Burst:** one L2 line = `L2LineWidth`/`AxiDataWidth` beats = 64 B / 8 B = 8 beats,
`len=7 size=3`, 64 B-aligned → never crosses an L2 line. Covers 4× the 16 B L1I$ line.

**Verified locally:** `g6lc_ifetch_pf` verilator `--lint-only` clean (only pre-existing
width warnings inherited from `g6lc_l2_pf`). Arbiter reviewed: field names `.nc`/`.paddr`
match existing `icache_miss_i` usage; skid serializes candidate→request; `ipf_out_q`
throttles outstanding vs `IFetchPfMaxOut`; port-2 responses always-ready drain.

**Verification status:**
- `g6lc_ifetch_pf` verilator `--lint-only` clean (only pre-existing width warnings
  inherited from `g6lc_l2_pf`).
- Remote `run_hyp8_integration.py` (tag `hyp8-ifp-mc-r3`, closure r1): **mc lint
  rc=0 / %Error=0** — arbiter port-2 + `g6lc_ifetch_pf` + mc config
  (`IFetchPfEn=1`) fully elaborate under `Flist.hyp8_mc_sim`. scalar/smt2 lint
  failed only on the base-config literal completeness (fixed in r2).
- r4 (closure r2, fixed base config) running full lint + `g6lc64_hyp8_mc` build;
  then `run_hyp8_mc_directed.py` for `empty`-bucket/IPC measurement at DRAM lat~120.
- Note: remote toolchain pins moved — `verilator-causal` + private runtime were
  GC'd; runs now use `HYP8_VERILATOR_DIR`/`HYP8_RUNTIME_DIR` =
  `toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo`(+`/runtime`),
  digest `1248bcd5…` (validated fixed-header). `MSYS2_ARG_CONV_EXCL='*'` needed
  on Windows so `/opt/...` env values aren't mangled to `C:/Program Files/Git/…`.

---

## Queued (not yet started)

- **IPC-002 — Store path (`wbusy`)**: WT write-through ≈1 store/160 cyc → wbuf fills →
  load replays → SMT drain stalls. Structural fix = write-back L2 or deeper
  `WTRK_DEPTH`/posted-write tracking. Larger change; queue after IPC-001 measurement.
- **IPC-003 — FetchWidth 64→128**: currently BLOCKED — `assert(FETCH_ALIGN_BITS==3)` at
  `g6lc_icache.sv` + "hardened 64-bit path" config note. `INSTR_PER_FETCH` 4→8 would match
  `NrIssuePorts=8`, but needs icache address/offset rework. Do only if a compute-bound
  ceiling remains after IPC-001/002.
- **NOT doing:** widening the OoO backend — already 8-wide, ≈60 % of core area, no gain
  while memory stalls dominate.
