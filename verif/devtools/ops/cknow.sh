#!/bin/bash
echo "=== runners alive ==="
pgrep -af run_hyp8_storamic_ckpt.py | grep -v pgrep
echo "=== sims alive ==="
pgrep -af "Variane_testharness.*storamic-ckpt" | grep -v pgrep | grep -oE "ckpt-[a-z]+-t1/output/elf/[a-z-]+"
echo "=== results.json freshness ==="
for t in boot flow neg cold mh; do
  f=/opt/testharness/runs/hyp8-storamic-ckpt-$t-t1/output/storamic-ckpt-results.json
  [ -f "$f" ] && echo "$t: $(stat -c %y "$f" | cut -d. -f1) $(python3 -c "import json;d=json.load(open('$f'));print('cases:',list(d.get('cases',{}).keys()),'incomplete:',d.get('incomplete'))" 2>/dev/null)"
done
