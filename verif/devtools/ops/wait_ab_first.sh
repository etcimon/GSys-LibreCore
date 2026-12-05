sleep 120
date -u +%FT%TZ
for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time; do echo ===$(basename $f); cat "$f"; done 2>/dev/null
for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.log; do echo -n "$(basename $f) "; grep '\[cycprog\]' "$f" 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; done
echo state $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null)
