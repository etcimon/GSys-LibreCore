# analysis — cross-cutting log and metric analysis

Log/metric analysis tooling spanning campaigns: flowtrace disassembly,
census/verdict extraction, hit-ratio analysis, initcall cost measurement.

## Most useful files

- `analyze_flowtrace2_test.py` — smt-flow trace analyzer: extracts
  allocation/flow events from multi-GB traces using cheap prefilters. The
  reference for trace-mining at scale.
- `extract_census_verdict.py` — verdict extraction from census data.
- `analyze_initcall_cycles_hex.py` / `analyze_late_initcalls.py` — boot
  initcall cost analysis: correlating cycle counts with initcall symbols —
  the technique behind the witness boot-cost reduction work.
- `analyze_hitratios.py` — cache hit-ratio extraction from the testdb.
- `query_trap_symbols.py` — resolving trap PCs to symbols (vmlinux
  addr2line pattern).
- `analyze_stall_census_intervals.py` — stall-interval analysis against
  the testdb.
- `ab_compare_mc_results.py` — deterministic cycle-delta, IPC, and state-mismatch
  comparator across `mc-directed-results.json` or `ipc_suite_results.json`.
- `harvest_ipc_census.py` — extracts core-0 `[stall-census]`, `[fe-supply]`,
  `[disp-supply]`, `[mc_cache]`/`[mc_hub]`, and `[stchk]` store-throughput slopes
  across remote benchmark logs.
- `aggregate_ckpt_shards.py` — aggregates per-case verdicts across sharded
  Storamic checkpoint suite runs (`storamic-ckpt-results.json`).
- `tdb_stall_census.py` — extracts per-window `[stall-census]` attribution
  (`empty`/`notissued`/`inflight`/`held` + WT D$ `mshr_occ`/`rtab_full`/`wbuf_full`)
  from `hyp8-trace.sqlite` for any ingested `run_id`.

## testdb pattern

The harness trace database (`hyp8-trace.sqlite` on the harness, witness
verdicts in `/tmp/witness_db.sqlite`) is the central evidence store.
Query-side examples live here and in `harness/wide-sql.remote.sh`,
`ops/sql_12_novel.py`, `ops/deep_sql_research.py`, `ops/eval_tracedb.py`.
Witness-verdict ingestion must discriminate `(tohost = 0)` timeout
artifacts from genuine verdicts — see `verif/net/README.md` for the
canonical analysis of why zero historical "passes" were real.
