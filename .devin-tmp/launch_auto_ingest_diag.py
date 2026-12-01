import base64,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script='''#!/bin/bash
for i in $(seq 1 120); do
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrt64sbi1m >/dev/null 2>&1
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrt64sbi1mup >/dev/null 2>&1
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrt64sbi1mupzr >/dev/null 2>&1
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrt64sbi4mupzrnlvc1 >/dev/null 2>&1
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrt64sbi1msh >/dev/null 2>&1
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical800r >/dev/null 2>&1
  sleep 600
done
'''
b64=base64.b64encode(script.encode()).decode()
r=th.Remote(th.HOST);r.start_master()
cmd='printf %s '+b64+' | base64 -d >/tmp/auto-ingest-diag.sh; chmod +x /tmp/auto-ingest-diag.sh; if [ -f /tmp/auto-ingest-diag.pid ]; then kill $(cat /tmp/auto-ingest-diag.pid) 2>/dev/null || true; fi; nohup /tmp/auto-ingest-diag.sh >/tmp/auto-ingest-diag.log 2>&1 </dev/null & echo $! >/tmp/auto-ingest-diag.pid; echo restarted-$(cat /tmp/auto-ingest-diag.pid)'
p=r.run(cmd,capture=True,check=False,timeout=20)
print(p.stdout)
r.close()
