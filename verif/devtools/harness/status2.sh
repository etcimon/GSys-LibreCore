#!/bin/bash
echo "=== RUNNING PROCS ==="
pgrep -af "Variane_testharness|max-cycles" | grep -vE "storamic-ckpt|grep" | head -8
echo "=== BRFIX results ==="
cat /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc-directed-results.json 2>/dev/null | python3 -m json.tool 2>/dev/null | head -40
echo "=== SMPFIX results ==="
cat /opt/testharness/runs/mc-pipefix-smpfix-t1/output/mc-directed-results.json 2>/dev/null | python3 -m json.tool 2>/dev/null | head -30
echo "=== WITNESS progress samples ==="
grep -E "cycprog.*core\[0\]" /opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log | awk '{print $3, $4, $5, $6}' | uniq -c | tail -15
