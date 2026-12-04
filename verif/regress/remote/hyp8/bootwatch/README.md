# hyp8 boot-witness automation (`bootwatch/`)

Promoted, configuration-driven consolidation of the boot-witness daemons that
previously lived in the testharness `/tmp` (`bootwatch_active.py`,
`autostop-diag.py`, `auto-ingest-active.sh`) and were edited in place by dozens
of one-off `.devin-tmp` patch scripts. All run-specific knowledge now lives in
JSON configs; the tooling is committed and versioned.

| file | role |
|------|------|
| `bootwatch.py` | single daemon with `watch` / `autostop` / `ingest` / `once` modes |
| `run_bootwatch.sh` | push config+tool to the testharness and start a mode detached (idempotent) |
| `specs-openwrt-bootwitness.json` | witness set and stop patterns for the OpenWrt boot campaign |

## Usage

```bash
CONFIG=verif/regress/remote/hyp8/bootwatch/specs-openwrt-bootwitness.json \
MODE=watch bash verif/regress/remote/hyp8/bootwatch/run_bootwatch.sh
```

Milestone lines land in `/opt/testharness/runs/bootwatch-active.log` on the
testharness. `autostop` mode additionally ingests a witness into the tracedb
and SIGTERMs it as soon as its stop regex (shell prompt or panic) matches —
long witnesses no longer burn host CPU after their evidence is complete.

## Boot-campaign analysis baseline (2026-12-04, tracedb evidence)

Facts established from the ingested witness corpus while promoting this
tooling; they shape how new boot variants should be budgeted and triaged:

- **Fault-event counts do not discriminate boot health.** The userspace-reaching
  `stqloopfix2mini64` witness shows *more* `ptw.data.null` wrong-path events
  (342) than the failing `blj12` boot (190). Null-PTE walks at `lvl=0` with
  tiny addresses are speculative early-boot noise present in every boot;
  treat them as diagnostic texture, not root cause.
- **Boot progress is dominated by wall-clock content, not hardware faults.**
  The mini64 full OpenWrt boot reaches `Run /bin/sh as init process` at
  ~133M cycles (kernel time 1.84 s) and userspace evidence near 200M cycles.
  The `-800`-family initramfs variants stopped at ~31.8M cycles never had the
  budget to reach userspace at all; `no-shell` verdicts at that cycle count
  are budget artifacts until proven otherwise.
- **`fail(tohost-memory-overwrite)` (blj12) is root-caused as a harness
  integration artifact, not hardware corruption** (analysis of run 5972):
  the fw_payload ELF carries no `tohost` symbol and no `.htif` section, yet
  the fesvr DTM layer terminated the sim at 209,112,209 cycles with
  `tohost = 859084595` (`0x33349733` — a data/instruction-looking word, not
  a test exit code). The kernel was healthy right up to termination (39.1M
  instructions retired, PCs in high-half kernel text). What happens: Linux
  freely allocates whatever memory the fesvr HTIF layer polls, because
  nothing in the DTB reserves it; ordinary copied kernel data there is
  misread as a test verdict. The witness launches deliberately pass
  `+tohost_addr=0`, but that only disables the RTL tracer's detection —
  the C++ fesvr DTM watches independently. Hardening directions (either
  suffices): strip/narrow HTIF polling in the harness for Linux witnesses,
  or reserve the watched page in the witness DTB once the poll address is
  instrumented. Until then every long Linux witness carries the risk of
  spurious early termination proportional to its memory churn.
- The xrd/zfast boot variants stall right after the kernel banner with PCs
  sampling in the firmware/early-kernel region; that family needs a
  like-for-like comparison against the mini64 content (same memory size,
  same initramfs compression) before hardware fault hypotheses are
  entertained — the netprobe campaign showed boot cost is dominated by
  rootfs decompression, memblock init, and entropy machinery, all of which
  differ across these images.

## Relation to the tracedb

Witnesses are ingested by this automation into
`/opt/testharness/tracedb/hyp8-trace.sqlite`; analysis then uses
`verif/regress/remote/hyp8/tracedb/tq.sh` (`classes`, `hangs`, `around`,
`uart`, `threads`, `profile`). See
`build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/tracedb.md`
for the schema and workflow.
