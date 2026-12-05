# verif/devtools — development operations archive

This tree preserves the operational tooling accumulated during hyp8/LibreCore
development, organized by topic for reuse. These are *operations* scripts:
most were written to drive, monitor, or analyze remote-testharness simulation
runs (host `ovh_calltorch`, see `verif/regress/remote/testharness_proxy.py`)
or to dissect their logs. They are archival-quality — expect to read before
reuse; paths, tags, and run names are historical. Value is in the encoded
harness interaction patterns: UART reconstruction from `[uart]` per-char
records, cycprog PC histogramming against vmlinux symbols, page-table-walk
fault mining, witness-marker extraction, and budget/verdict discrimination.

## Categories

- `net-witness/` — virtio-net probe and OpenWrt witness campaign automation
  (netprobe/netboot builders, launchers, entropy-fix work, tohost tests,
  SPEED_DUPLEX qualification). Primary documentation: `verif/net/README.md`
  and `verif/openwrt/README.md`.
- `net-phy/` — PCS/PMA/XGMII/gearbox/scrambler physical-layer bench analysis.
- `net-core/` — virtio/MAC/DMA/queue/loopback datapath automation.
- `boot-linux/` — Linux boot-flow tooling (entropy pathology, boot phase
  analysis, sfence/iqkill boot-blocker campaigns, kmsg/UART extraction).
- `core-debug/` — core pipeline debug (IQ, L2, coherence, MMU/PTW, AMO,
  prefetch, fetch/decode).
- `formal/` — formal-bench driving (sby/SMT).
- `harness/` — remote-harness operations: watchers, launchers, scanners,
  runners, deploy/monitor automation.
- `analysis/` — cross-cutting log/metric analysis and reporting.
- `ops/` — generic one-off operations wrappers (check/inspect/run/query)
  without a dominant topic; grep before rewriting anything.

Files are organized as a flat-per-category archive of small scripts. Build
artifacts (Verilator objects, .vvp, .gch, large binaries >2 MB) were
deliberately excluded and remain untracked in `.devin-tmp/`.
