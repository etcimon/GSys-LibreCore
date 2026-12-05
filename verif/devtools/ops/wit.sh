#!/bin/bash
echo "=== pipefix int results ==="
ls -la /opt/testharness/runs/hyp8-pipefix-aggregate-t1/output/results.json 2>/dev/null
python3 -c "import json;d=json.load(open('/opt/testharness/runs/hyp8-pipefix-aggregate-t1/output/results.json'));print({k:d[k] for k in list(d)[:12]})" 2>/dev/null | head -5
echo "=== model binary ==="
ls -la /opt/testharness/runs/hyp8-pipefix-aggregate-t1/output/model/Variane_testharness 2>/dev/null
echo "=== fw payload candidates ==="
find /opt/testharness/runs/hyp8-pipefix-aggregate-t1 /opt/testharness/runs/hyp8-cycq2-aggregate-t1 -name "*fw*payload*" -o -name "*payload*elf*" 2>/dev/null | head -10
echo "=== previous witness run dirs ==="
ls -d /opt/testharness/runs/hyp8-bootprobe-* 2>/dev/null
