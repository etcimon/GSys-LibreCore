#!/bin/bash
for t in boot flow neg cold mh; do
  d=/opt/testharness/runs/hyp8-storamic-ckpt-$t-t1/output
  echo "=== $t ==="
  ls -la $d/*.log 2>/dev/null | awk '{print $5, $9}' | head -4
  for f in $d/*.log; do
    [ -f "$f" ] || continue
    n=$(basename $f .log)
    last=$(tail -1 "$f" 2>/dev/null | head -c 120)
    echo "  $n: $last"
  done
done
echo "=== branchy tail ==="
tail -3 /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log 2>/dev/null
