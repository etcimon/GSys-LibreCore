#!/usr/bin/env bash
set -euo pipefail
OUT=/tmp/clkskip-work/perf_cand
rm -rf "$OUT" && mkdir -p "$OUT"
cd "$OUT"
taskset -c 2,4 perf record -e instructions:u,cycles:u -F 999 -o "$OUT/perf.data" -- \
  /tmp/clkskip-work/mux-ab/Variane_testharness \
  +tohost_addr=0x80001000 +debug_disable +max-cycles=200000 \
  /tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf \
  > "$OUT/sim.log" 2>&1
perf report -i "$OUT/perf.data" --stdio --no-children --sort=symbol --percent-limit=0.15 > "$OUT/report.txt" 2>&1
echo DONE > "$OUT/DONE"
