import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote = r"""
import os,signal,subprocess,time
from pathlib import Path
lines = [
'#!/bin/bash',
'# Reduced-rate live boot ingestion. Paused/stopped witnesses are intentionally absent.',
'for i in $(seq 1 240); do',
'  for tag in hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800; do',
'    python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force "$tag" >/dev/null 2>&1',
'  done',
'  if [ $((i % 3)) -eq 1 ]; then',
'    python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical2500r >/dev/null 2>&1',
'  fi',
'  sleep 600',
'done',
]
script=Path('/tmp/auto-ingest-active.sh')
script.write_text('\n'.join(lines)+'\n')
os.chmod(script,0o755)
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if 'bash /tmp/auto-ingest-active.sh' in line:
  try:
   pid=int(line.strip().split(None,1)[0]);os.kill(pid,signal.SIGTERM);print('stopped_old_loop',pid)
  except Exception as e:print('stop_err',line,e)
watch_lines=[
'#!/bin/bash',
'while pgrep -f "tracedb/ingest.py.*hyp8-trace.sqlite" >/dev/null 2>&1; do sleep 15; done',
'nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 < /dev/null & echo $! >/tmp/auto-ingest-active.pid',
]
Path('/tmp/restart-auto-ingest-active.sh').write_text('\n'.join(watch_lines)+'\n')
os.chmod('/tmp/restart-auto-ingest-active.sh',0o755)
subprocess.Popen(['bash','/tmp/restart-auto-ingest-active.sh'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,stdin=subprocess.DEVNULL,start_new_session=True)
print('replacement_armed')
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
