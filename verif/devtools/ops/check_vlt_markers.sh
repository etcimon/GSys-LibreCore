#!/usr/bin/env bash
# check fork markers in each verilator_bin
for H in /home/etcim/apu-vlt /home/etcim/apu-vlt-pgo-v1; do
  B="$H/bin/verilator_bin"
  echo "== $H  ($B)"
  if [ ! -f "$B" ]; then echo "  MISSING"; continue; fi
  for m in clock-skip-sink pack-bitwise-mux fuse-transpose; do
    if grep -q "$m" "$B" 2>/dev/null; then echo "  HAS $m"; else echo "  --  $m"; fi
  done
done
