#!/usr/bin/env bash
# Interleaved A/B cycles/sec using CPU time (user+sys) — less scheduling noise.
# usage: ab_measure_cpu.sh <session> [runs_per_arm]
set -uo pipefail
VEC="$1"; N="${2:-15}"
cd /mnt/e/cva6/verif/tb/apu || exit 2
PREV=/home/etcim/apu-out/vgtop-prev/sim/tb_g6lc_apu_vgtop
IMPR=/home/etcim/apu-out/vgtop-impr/sim/tb_g6lc_apu_vgtop
: > /tmp/abc_prev.txt; : > /tmp/abc_impr.txt
for i in $(seq 1 "$N"); do
  for arm in prev improved; do
    sim=$PREV; [ "$arm" = improved ] && sim=$IMPR
    # %U=user %S=sys %e=elapsed ; use user+sys as compute-time proxy
    out=$(/usr/bin/time -f '%U %S %e' "$sim" +vec="$VEC" +xf_ok 2>&1)
    c=$(printf '%s\n' "$out" | grep -oE 'cycles=[0-9]+' | tail -1 | cut -d= -f2)
    cpu=$(printf '%s\n' "$out" | grep -oE '^[0-9]+\.[0-9]+ [0-9]+\.[0-9]+ [0-9]+\.[0-9]+$' | tail -1 | awk '{print $1+$2}')
    el=$(printf '%s\n' "$out" | grep -oE '^[0-9]+\.[0-9]+ [0-9]+\.[0-9]+ [0-9]+\.[0-9]+$' | tail -1 | awk '{print $3}')
    ok=$(printf '%s\n' "$out" | grep -c '^PASS tb_g6lc_apu_vgtop')
    [ -n "$c" ] && [ -n "$cpu" ] && echo "$c $cpu $el $ok" >> "/tmp/abc_$arm.txt"
  done
done
python3 - <<'PY'
def load(p):
    rows=[]
    for ln in open(p):
        c,cpu,el,ok=ln.split(); rows.append((float(c),float(cpu),float(el),int(ok)))
    return rows
res={}
for arm in ('prev','improved'):
    rows=[r for r in load(f'/tmp/abc_{arm}.txt') if r[3]==1]
    if not rows: print(arm,'NO PASS'); continue
    cpus=sorted(r[1] for r in rows); best=min(rows,key=lambda r:r[1])
    tot_c=sum(r[0] for r in rows); tot_cpu=sum(r[1] for r in rows)
    res[arm]=(tot_c/tot_cpu, best[0]/best[1])
    print(f"{arm}: n={len(rows)} medcpu={cpus[len(cpus)//2]:.3f}s "
          f"bestcpu={best[1]:.3f}s cycles={int(best[0])} "
          f"agg_cps={tot_c/tot_cpu:,.0f} best_cps={best[0]/best[1]:,.0f}")
if len(res)==2:
    a=res['prev'][0]; b=res['improved'][0]
    print(f"\nAGG cycles/s ratio improved/prev = {b/a:.4f}  ({(b/a-1)*100:+.2f}%)")
    a=res['prev'][1]; b=res['improved'][1]
    print(f"BEST cycles/s ratio improved/prev = {b/a:.4f}  ({(b/a-1)*100:+.2f}%)")
PY
