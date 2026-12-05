#!/bin/bash
echo "=== smode_parallel verdict ==="
grep -vE "rob\]|boot\]|l2-stall|stall-census|smt-drain|lsq-ev|equiv" /opt/testharness/runs/mc-pipefix-smpfix-t1/output/mc_smode_parallel.log | tail -30
echo "=== results.json ==="
cat /opt/testharness/runs/mc-pipefix-smpfix-t1/output/mc-directed-results.json 2>/dev/null | python3 -c "import json,sys;d=json.load(sys.stdin);[print(k,'state=',v.get('state'),'cycles=',v.get('cycles'),'progExit=',v.get('progExit'),'verdict=',v.get('verdict')) for k,v in d.get('tests',{}).items()]" 2>/dev/null
