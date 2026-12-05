#!/usr/bin/env bash
# Full ue_* compute-arm throughput: run every session, sum cycles + CPU-time.
# usage: arm_measure.sh <prev|improved> <sessions_file>
set -uo pipefail
ARM="$1"; LIST="$2"
case "$ARM" in
  prev)     SIM=/home/etcim/apu-out/vgtop-prev/sim/tb_g6lc_apu_vgtop ;;
  improved) SIM=/home/etcim/apu-out/vgtop-impr/sim/tb_g6lc_apu_vgtop ;;
  noflags)  SIM=/home/etcim/apu-out/vgtop-noflags/sim/tb_g6lc_apu_vgtop ;;
  nofork)   SIM=/home/etcim/apu-out/vgtop-nofork/sim/tb_g6lc_apu_vgtop ;;
esac
cd /mnt/e/cva6/verif/tb/apu || exit 2
OUT=/tmp/arm_${ARM}.txt; : > "$OUT"
np=0; nf=0
while read -r v; do
  [ -z "$v" ] && continue
  xok=(); case "$v" in ue_cpos_*) xok=(+xf_ok);; esac
  out=$(/usr/bin/time -f '%U %S' "$SIM" +vec="$v" "${xok[@]}" 2>&1)
  c=$(printf '%s\n' "$out" | grep -oE 'cycles=[0-9]+' | tail -1 | cut -d= -f2)
  cpu=$(printf '%s\n' "$out" | grep -oE '^[0-9]+\.[0-9]+ [0-9]+\.[0-9]+$' | tail -1 | awk '{print $1+$2}')
  ok=$(printf '%s\n' "$out" | grep -c '^PASS tb_g6lc_apu_vgtop')
  [ -n "$c" ] && [ -n "$cpu" ] && echo "$v $c $cpu $ok" >> "$OUT"
  [ "$ok" = 1 ] && np=$((np+1)) || nf=$((nf+1))
done < "$LIST"
echo "$ARM done: pass=$np fail=$nf  -> $OUT"
python3 - "$OUT" <<'PY'
import sys
tc=tt=0.0;n=0;bad=0
for ln in open(sys.argv[1]):
    v,c,cpu,ok=ln.split();c=float(c);cpu=float(cpu)
    if int(ok)!=1: bad+=1; continue
    tc+=c;tt+=cpu;n+=1
print(f"  sessions_pass={n} fail={bad} total_cycles={int(tc)} total_cpu={tt:.2f}s cycles/s={tc/tt:,.0f}")
PY
