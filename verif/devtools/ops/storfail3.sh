#!/bin/bash
stat -c "%y %s %n" /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/build.log /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/build-harness.log 2>/dev/null
echo "=== script start time ==="
ps -o pid,lstart,cmd -p 4178223 2>/dev/null | tail -1
echo "=== results.json build section ==="
python3 -c "import json;d=json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json'));print(json.dumps(d.get('build',{}),indent=1)[:1500])"
