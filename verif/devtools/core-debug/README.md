# core-debug — core pipeline/memory-system debug automation

Tooling from core correctness and performance debug campaigns: L2/L1 cache
behavior, coherence, store-queue/prefetch analysis, instruction-queue and
branch-path isolation benches.

## Most useful files

- `setup_l2svc.sh` (50 KB) — the comprehensive L2 validation-environment
  setup: the most complete single example of harness-side bench assembly.
- `q_l2l3_hitrate.py` — testdb query for L2/L3 hit-rate metrics: the
  pattern for extracting performance counters into the trace database.
- `relaunch_hitmaxl2es_validation*.py`, `prepare_l1exact_hitmaxl2es.py` —
  the hitmax validation series: cache hit-rate maximization experiments
  with fast/notrace/quick variants — a template for validation-matrix
  launches.
- `run_alu_branch_probe_remote.py` — leaf-level probe execution pattern.
- `tb_g6lc_fetch_queue_soak.sv` — fetch-queue soak testbench (promoted
  from scratch).
- `probe_amocas_flow.py` — runs an `AMOCAS.W/D/Q` ELF under `+smt_flow_trace`
  and filters CAS/AMO/dual-write flow events for root-cause inspection.
- `reconstruct_socw_writes.py` — reconstructs AXI write beats and memory byte
  state from `[socw]` SoC write-trace logs (multi-beat `BURST_INCR` aware).
- `ab_st_stream_compare.py` — parallel 150k-cycle `st_stream` A/B runner across
  two Verilator model builds (`[stall-census]`, `[mc_hub]`, `[mc_cache]`).
- `dualld_mlp_ab.py`, `dualld_bench_ab.py`, `c3tx8_ab_benches.py` — WT D$
  dual-load-controller read-MLP (`mc_readmlp`), 9-bench MSHR occupancy/regression,
  and `MemTidWidth` store-TX A/B harness suites.

Coherence note: `run_l1line_coh.sh` and the `coh` scripts encode the
cache-coherence validation flow used with the tohost signaller.
