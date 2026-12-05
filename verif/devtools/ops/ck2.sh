#!/bin/bash
ls -la /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/hyp8_tb.o /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/Variane_testharness 2>/dev/null
echo "=== coh results ==="
python3 -c "import json; d=json.load(open('/opt/testharness/runs/mc-pipefix-coh-t1/output/mc-directed-results.json')); print(json.dumps(d,indent=1)[:3000])" 2>/dev/null || head -c 2000 /opt/testharness/runs/mc-pipefix-coh-t1/output/mc-directed-results.json
echo "=== cov results ==="
python3 -c "import json; d=json.load(open('/opt/testharness/runs/mc-pipefix-cov-t1/output/mc-directed-results.json')); print(json.dumps(d,indent=1)[:3000])" 2>/dev/null || head -c 2000 /opt/testharness/runs/mc-pipefix-cov-t1/output/mc-directed-results.json
