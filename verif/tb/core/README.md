## Experimental Stand-alone testbench for the CVA6
This do-nothing TB supports experiments with the CVA6 to develop a standalone testbench for the CVA6.
It uses a "core-only" manifest file `Flist.cva6`.

### Current status:
Compiles and runs without errors for a few thousand clock cycles under either Verilator, Metrics DSIM or Cadence Xcelium (xrun).

### Give it a try:
```
$ make help
```

## hyp8 focused leaf regressions

`run-rvfi-n1n2-hyp8.sh` builds the isolated `tb_g6lc_rvfi_n1n2_hyp8` leaf with
Verilator. It checks wrong-path commit-drop suppression, LR read-mask reporting,
idle-LSU non-pollution, zero-latency same-cycle store physical-address
visibility, and suppression of stale write masks when a transaction ID is
reused by a non-store. It also builds the three targeted review mutants and
requires each to fail with its dedicated checker or assertion evidence. The
script skips cleanly when Verilator or the hyp8 timing workspace is unavailable.
Set `VERILATOR_MAKE_ROOT` only when generation and C++ runtime headers come
from separate pinned Verilator installations; normally it must remain unset.

`run-stq-zicclsm-hyp8.sh` builds the isolated `tb_g6lc_stq_zicclsm_hyp8`
leaf. It covers multi-beat equal-transaction commit drain, commit/flush
interaction, back-to-back commits, pending-store forwarding, and the RVFI
completion-visibility seam. Its targeted mutants include the historical
beat-1 overwrite, hidden flush arrival, and insertion-only RVFI capture
hazards.

`tb_g6lc_cfg_check.sv` (driven by `verif/regress/remote/hyp8/run_hyp8_cfg_check.sh`)
elaborates `build_config_pkg::build_config` and runs `config_pkg::check_cfg`
across the `scalar`, `smt2`, and `mc` `hyp8` configuration packages.

`tb_g6lc_loop_buffer_rearm_hyp8.sv` (driven by
`verif/regress/remote/hyp8/run_loop_buffer_leaf.sh`) verifies post-`ov2` epoch
re-arm, `II = 1.0` wrap-around streaming replay across 64-bit and 128-bit fetch
parcels, and clean disarm on loop exit.

`tb_g6lc_icache_atrans_hyp8.sv` (driven by
`verif/regress/remote/hyp8/run_icache_atrans_leaf.sh`) verifies `READ_V` early
translation launch across 4 KiB page crossings, sub-line PMP execute fences,
`+oracle_negative`, and `-DG6LC_MUT_ICACHE_LATE_ATRANS`.
