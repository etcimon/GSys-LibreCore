import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script='''#!/bin/bash
for i in $(seq 1 240); do
  for tag in hyp8-bootwitness-camref-openwrtfastuartdbg600 hyp8-bootwitness-camref-openwrtfastuartsh400 hyp8-bootwitness-camref-canonical2500r; do
    python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force "$tag" >/dev/null 2>&1
  done
  sleep 600
done
'''
r=th.Remote(th.HOST);r.start_master();b=base64.b64encode(script.encode()).decode();cmd='kill 234163 2>/dev/null || true;echo '+b+'|base64 -d >/tmp/auto-ingest-active.sh;chmod +x /tmp/auto-ingest-active.sh;nohup /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.log 2>&1 & echo ACTIVE_INGEST_PID=$!';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
