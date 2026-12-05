#!/bin/bash
echo "=== STORAMIC BUILD ==="
pgrep -af "run_hyp8_integration|make -C.*storamic-aggregate" | grep -v pgrep | wc -l
stat -c "%y" /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json
python3 -c "import json;print('status:',json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json')).get('status'))" 2>/dev/null
tail -2 /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/build.log 2>/dev/null | head -2
echo "=== BRFIX ==="
for f in /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log; do echo "lines=$(wc -l <$f)"; grep -vE "rob\]|boot\]|l2-stall|hang\]|stall-census|smt-drain|lsq-ev|equiv" $f | tail -5; done
ls /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc-directed-results.json 2>/dev/null && python3 -c "import json;d=json.load(open('/opt/testharness/runs/mc-pipefix-brfix-t1/output/mc-directed-results.json'));[print(k,v.get('state'),v.get('cycles')) for k,v in d.get('tests',{}).items()]"
echo "=== BOOT WITNESS ==="
grep cycprog /opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log | tail -6 | sed -E 's/.*gen_core\[([0-9])\].*hart=([0-9]) retired=([0-9]+) last_pc=([0-9a-f]+).*/core\1 hart\2 ret=\3 pc=\4/'
grep -cE "OpenSBI|sbi|SBI|linux|Linux|boot hart|hart.*boot" /opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log 2>/dev/null
