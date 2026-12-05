from pathlib import Path
p=Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/rfix131a/worklog.md')
text = """

## 2026-11-26 — Directed L3 prefetch evidence: useful but under-covered; bind leaf-verified 2/2 operating point

### 1. Directed SQL/log evidence (`mc-directed-l3pf-r704fix`, current run707)

- `mc_boot_sanity`: pass in 525 cycles.
- `mc_l2_write_read`: pass in **372,480 cycles** versus the nearest prior directed reference run601 at **375,932 cycles** (-3,452 cycles, about -0.9%).
- Cache/hub counters moved exactly in the intended direction but with low coverage: `l3_hit=283`, `l3_miss=1,768`, `l3_pf_issue=283`, `l3_pf_useful=283`, `l3_pf_drop=0`; run601 had `l3_hit=0`, `l3_miss=2,051`, and zero PF activity. L2 behavior stayed essentially unchanged (`l2_hit=6,040` vs 6,047; `l2_miss=2,051` both).
- The same run still shows the single-outstanding WT D$ read miss as the dominant serialized memory exposure: `dc_req=220,409` versus only `dc_gnt=8,192` completed load grants, with the scalar WT MSHR occupied for 166,638 cycles. This is not a PF regression; it is the demand bottleneck that prefetching must hide.
- Interpretation: the non-inclusive eWT L3 prefetch mechanism is functionally correct and perfectly selective in this workload (283/283 useful, zero drops), but the conservative system binding (`PF_DISTANCE=2` with `PF_MAX_OUT=1`, `PF_QUIET=8`) prevents the already-designed two-line lookahead from operating. `PEND_CAP=min(MAX_OUT,PF_DISTANCE)` flattened the distance to one, and the long quiet window rearmed after nearly every demand training event.

### 2. Minimal configuration change

- `core/include/g6lc64_hyp8_mc_config_pkg.sv` hyp mirror now binds the exact operating point already covered by the isolated warm-set eWT leaf `verif/tb/l2/tb_g6lc_l3_pf_ewt_hyp8.sv`: `L2PfMaxOutstanding=2` and `L2PfQuiet=2` (with `L2PfDistance=2`, four streams, and one demand MSHR reserve unchanged).
- No RTL logic was changed for this step; the leaf was already written for `PF_MAX_OUT=2/PF_QUIET=2` and previously passed with 28/32 warm-stream hits and zero redundant drops.
- Remote A/B builds launched: `hyp8-witness-l3pf-wfifo` (PF 1/8 plus W-owner FIFO) and `hyp8-witness-l3pf2` (PF 2/2 without W FIFO) for directed comparison before combining further changes.
- Note: directed evidence is workload-specific and isolated remote build/leaf evidence does not waive repository-level aggregate verification gates (`./build.sh verify`).
"""
with p.open('ab') as f:
    f.write(text.encode('utf-8'))
print('appended', len(text))
