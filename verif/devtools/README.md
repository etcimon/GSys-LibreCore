# verif/devtools — development operations archive

This tree preserves the operational tooling accumulated during hyp8/LibreCore
development, organized by topic for reuse. These are *operations* scripts:
most were written to drive, monitor, or analyze remote-testharness simulation
runs (host `ovh_calltorch`, see `verif/regress/remote/testharness_proxy.py`)
or to dissect their logs. They are archival-quality — expect to read before
reuse; paths, tags, and run names are historical. Value is in the encoded
harness interaction patterns: UART reconstruction from `[uart]` per-char
records, cycprog PC histogramming against vmlinux symbols, page-table-walk
fault mining, witness-marker extraction, testdb ingestion and verdict
discrimination.

Each subfolder has its own README documenting scope and the most useful
files. Curated: capture outputs (.out/.log/.pid/.cmd), transfer artifacts
(.b64/.tgz), and superseded numbered variants were removed; what remains
is the script corpus.

## Categories

- `net-witness/` — virtio-net probe and OpenWrt witness campaign operations
  (the SPEED_DUPLEX qualification; see `verif/net/README.md`).
- `net-phy/` — PCS/PMA/XGMII/gearbox/scrambler physical-layer benches.
- `net-core/` — virtio/MAC/DMA/queue/loopback datapath validation.
- `boot-linux/` — Linux boot-flow tooling: entropy pathology, boot-phase
  cost analysis, pc-histogram livelock classification.
- `core-debug/` — core pipeline/memory-system debug (L1/L2, coherence,
  fetch/prefetch/store paths).
- `formal/` — formal-bench remote driving (sby/SMT2).
- `harness/` — remote-harness operations: the remote_capture driver,
  witness scanners, watchers, launchers, testdb query packs.
- `analysis/` — cross-cutting log/metric analysis (flowtrace, census,
  hit-rates, initcall costs).
- `ops/` — generic operations wrappers; includes kallsyms.py, the chunked
  upload transport, and the deepest testdb SQL research.

## The testdb (test-result database) pattern

Two databases carry campaign evidence on the harness:
`hyp8-trace.sqlite` (run inventory/census/verdicts, built up over months)
and `/tmp/witness_db.sqlite` (witness-campaign verdicts). Ingestion must
discriminate genuine verdicts from `(tohost = 0)` budget-timeout artifacts
— analysis of 270 ingested runs proved zero genuine tohost passes in the
historical probe corpus; see `verif/net/README.md`. Query-side examples:
`harness/wide-sql.remote.sh`, `ops/sql_12_novel.py`, `ops/deep_sql_research.py`,
`analysis/analyze_hitratios.py`, `core-debug/q_l2l3_hitrate.py`.

Build artifacts (Verilator objects, .vvp, .gch, large binaries) were
never committed; they remain untracked in `.devin-tmp/`.
