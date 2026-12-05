# ops — generic operations archive

One-off operational wrappers without a dominant topic: check/inspect/run/
query fragments written for specific historical runs. Reuse happens by
grep, not by execution — paths, pids, and run tags are historical. Files
under 300 bytes (pure one-liner fragments) were pruned during curation.

## Files worth knowing

- `kallsyms.py` (68 KB) — the vmlinux-to-elf kallsyms extraction library:
  reconstructs kernel symbol tables from stripped images. Used with the
  witness-kernel PC-histogram analysis; pairs with
  `/opt/testharness/v2e-min/openwrt.kallsyms.fixed2` on the harness.
- `upload_chunks.sh` (20 KB) — chunked base64 upload transport that
  survives Windows-ssh command-length limits.
- `updiff2.sh`, `upcfg.sh`, `upsc.sh` — the upload/sync wrapper family for
  harness file transfer.
- `sql_12_novel.py`, `sql_11_novel_v2.py`, `deep_sql_research.py`,
  `eval_tracedb.py` — testdb query research: the richest SQL examples for
  the trace database (joins across run inventory, census, verdicts).
- `run_sentinel_ab.py`, `run_sentinel_r4.py`, `finish_sentinel_ab.py` —
  sentinel A/B validation pattern.
- `check_assert_cone.py` — assertion-cone analysis.

Everything else: grep before rewriting — many "new" tools already exist
here in some form.
