#!/usr/bin/env bash
# Measure sim throughput (RTL cycles / wall-second) for a ue_* session.
# usage: measure_cps.sh <sim_binary> <session> [runs]
set -uo pipefail
SIM="$1"; VEC="$2"; RUNS="${3:-5}"
cd /mnt/e/cva6/verif/tb/apu || exit 2
cyc=""
for i in $(seq 1 "$RUNS"); do
  out=$( { /usr/bin/time -f '%e' "$SIM" +vec="$VEC" +xf_ok ; } 2>&1 )
  rc=$?
  c=$(printf '%s\n' "$out" | grep -oE 'cycles=[0-9]+' | tail -1 | cut -d= -f2)
  t=$(printf '%s\n' "$out" | grep -oE '^[0-9]+\.[0-9]+$' | tail -1)
  ok=$(printf '%s\n' "$out" | grep -c '^PASS tb_g6lc_apu_vgtop')
  printf 'run%d rc=%d pass=%s cycles=%s wall=%ss\n' "$i" "$rc" "$ok" "${c:-?}" "${t:-?}"
  [ -n "$c" ] && [ -n "$t" ] && echo "$c $t" >> /tmp/cps_samples.txt
done
if [ -s /tmp/cps_samples.txt ]; then
  python3 - <<'PY'
import sys
tot_c=tot_t=0.0; n=0; best=0
for ln in open('/tmp/cps_samples.txt'):
    c,t=ln.split(); c=float(c); t=float(t); tot_c+=c; tot_t+=t; n+=1
    if c/t>best: best=c/t
print(f"n={n} total_cycles={int(tot_c)} total_wall={tot_t:.3f}s")
print(f"aggregate cycles/s = {tot_c/tot_t:,.0f}")
print(f"best-run    cycles/s = {best:,.0f}")
PY
fi
