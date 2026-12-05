#!/usr/bin/env bash
# Interleaved A/B cycles/sec: alternate prev/improved runs of one ue_* session.
# usage: ab_measure.sh <session> [runs_per_arm]
set -uo pipefail
VEC="$1"; N="${2:-12}"
cd /mnt/e/cva6/verif/tb/apu || exit 2
PREV=/home/etcim/apu-out/vgtop-prev/sim/tb_g6lc_apu_vgtop
IMPR=/home/etcim/apu-out/vgtop-impr/sim/tb_g6lc_apu_vgtop
: > /tmp/ab_prev.txt; : > /tmp/ab_impr.txt
for i in $(seq 1 "$N"); do
  for arm in prev improved; do
    sim=$PREV; [ "$arm" = improved ] && sim=$IMPR
    out=$(/usr/bin/time -f '%e' "$sim" +vec="$VEC" +xf_ok 2>&1)
    c=$(printf '%s\n' "$out" | grep -oE 'cycles=[0-9]+' | tail -1 | cut -d= -f2)
    t=$(printf '%s\n' "$out" | grep -oE '^[0-9]+\.[0-9]+$' | tail -1)
    ok=$(printf '%s\n' "$out" | grep -c '^PASS tb_g6lc_apu_vgtop')
    [ -n "$c" ] && [ -n "$t" ] && echo "$c $t $ok" >> "/tmp/ab_$arm.txt"
    printf '  %s run%d pass=%s cyc=%s wall=%s\n' "$arm" "$i" "$ok" "${c:-?}" "${t:-?}"
  done
done
python3 - <<'PY'
def load(p):
    rows=[]
    for ln in open(p):
        c,t,ok=ln.split(); rows.append((float(c),float(t),int(ok)))
    return rows
for arm in ('prev','improved'):
    rows=load(f'/tmp/ab_{arm}.txt')
    good=[r for r in rows if r[2]==1]
    if not good: print(arm,'NO PASS'); continue
    # best (min wall) and median wall
    ws=sorted(r[1] for r in good); med=ws[len(ws)//2]
    best=min(good,key=lambda r:r[1])
    tot_c=sum(r[0] for r in good); tot_t=sum(r[1] for r in good)
    print(f"{arm}: n={len(good)} medwall={med:.3f}s bestwall={best[1]:.3f}s "
          f"cycles={int(best[0])} agg_cps={tot_c/tot_t:,.0f} best_cps={best[0]/best[1]:,.0f}")
PY
