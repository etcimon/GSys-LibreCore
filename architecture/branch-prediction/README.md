# Extension point: branch prediction

Authoritative playbook: `../../agents/guides/AGENTS-branch-prediction.md`. Spec grounding:
`../../agents/spec/` (`riscv-spec-I-2.1-rv32i.html`, `-I-4.1-zifencei.html`, `-I-4.17-cfi.html`).

## Intent
Grow predictors without disturbing the fetch/classification datapath: gshare, TAGE, loop, ITTAGE,
statistical corrector, checkpoints; improve BTB/RAS accuracy; observability.

## Current state (codebase — U1 landed)
| Component | Path | Config |
|-----------|------|--------|
| Legacy bimodal / 2-level | `core/frontend/bht.sv`, `bht2lvl.sv` | `BPType=BHT` / `PH_BHT` |
| BTB / RAS | `btb.sv`, `ras.sv` | `BTBEntries`, `RASDepth` |
| **U1 fabric** | `g6lc_bp_top.sv` + `cva6_bp_{gshare,tage,tage_table,loop,ittage,statcor,ghist,ckpt}.sv` | `BPType=GSHARE` \| `TAGE_LITE`, `BPGhistLen`, `BPTage*`, `BPLoopEn`, `BPIndirectEn`, `BPStatCorEn`, `BPCkptDepth` |
| Orchestration | `core/fetch_A/frontend/frontend.sv` | keeps `bht_prediction` / `btb_prediction` port contract |
| Resolve | `core/branch_unit.sv` → `resolved_branch_i` | |

Primary Linux target enables **TAGE_LITE** (and related knobs). `BPCkptDepth` supports U4 recovery.

## Sanctioned seam
Config-first: extend `bp_type_t` / sizing in `config_pkg.sv` + `check_cfg`, then modules under
`core/frontend/` behind `generate` on `CVA6Cfg.BPType`. Do not rewrite control-flow classification.

## Invariants
Prediction is transparent; only mispredict + `controller` flush correct architectural state.
Sizes power-of-two or 0; RAS only on consumed instructions.

## Status vs scaffold
**No longer scaffold-only for U1** — RTL is in `core/frontend/`. This directory remains the *map*
for further predictor growth (e.g. full TAGE-SC, multi-level BTB).

## Deferred `hyp` (`out_rtl/`) predictor & next-line backport queue
Validated in `build-platform/workspace/hyp/hyp_redesign_core_8fo4` and queued for canonical
`core/frontend/` + `core/fetch_B/` backport (full specification in
[`../hyp-ipc-deferred-backport-notes.md`](../hyp-ipc-deferred-backport-notes.md)):
- **`FeNextlineTagged` + 2-bit confidence hysteresis (`g6lc_fe_nextline.sv`, `g6lc_fe_override.sv`, `frontend.sv`):**
  24-bit PC tag array + 2-bit saturating confidence (`lconf_q`) locking `2'b11` immediately on
  unconditional `Jump`/`JumpR`/`Return` while requiring two confirmations on conditional `Branch`,
  with Stage-S `!ov2_valid_o` 1-cycle shadow suppression and `next_pc - 2` straddled-RVI training.
- **Scaled server TAGE / loop / statistical-corrector tables (`g6lc_bp_top.sv`, target `*_config_pkg.sv`):**
  4-table geometric-history TAGE (`BPGhistLen = 32`, `BPTageTableEntries = 128`, `BPTageTagBits = 9`),
  64-entry `BPIndirectEntries`, and capacity-scaled `g6lc_bp_loop` / `g6lc_bp_statcor` sizing.
