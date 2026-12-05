#!/bin/bash
for t in boot neg cold; do
  d=/opt/testharness/runs/hyp8-storamic-ckpt-$t-t1/output
  echo "########## $t ##########"
  cat $d/storamic-ckpt-results.json 2>/dev/null | python3 -m json.tool 2>/dev/null | head -50
  echo "--- gcc errors ---"
  for g in $d/*.gcc.log; do
    [ -s "$g" ] && { echo "== $(basename $g)"; tail -6 "$g"; }
  done
done
echo "===== boot.log tail ====="
tail -20 /opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/output/boot.log
