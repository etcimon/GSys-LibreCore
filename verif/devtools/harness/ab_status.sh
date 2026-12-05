#!/usr/bin/env bash
for d in /home/etcim/apu-out/vgtop-prev/sim /home/etcim/apu-out/vgtop-impr/sim; do
  n=$(basename "$(dirname "$d")")
  cpp=$(ls "$d"/*.cpp 2>/dev/null | wc -l)
  o=$(ls "$d"/*.o 2>/dev/null | wc -l)
  bin=$([ -x "$d/tb_g6lc_apu_vgtop" ] && echo DONE || echo building)
  echo "$n: cpp=$cpp obj=$o $bin"
done
echo "verilator_bin procs: $(pgrep -fc verilator_bin || true)  cc1plus: $(pgrep -fc cc1plus || true)"
free -g | awk 'NR==2{print "mem used="$3"G avail="$7"G"}'
