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

Coherence note: `run_l1line_coh.sh` and the `coh` scripts encode the
cache-coherence validation flow used with the tohost signaller.
