import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
watch=r'''#!/usr/bin/env python3
import re,time,traceback
from pathlib import Path
TAG='hyp8-net-netboot2-linuxboot'
KEY=re.compile(r'(virtio|NET:|net_device|eth[0-9]|Memory:|SLUB:|clocksource|initcall|initramfs|Freeing unused|Run /init|as init process|/bin/sh|Console is alive|procd|press Enter|can.t access tty|random: crng|Kernel panic|Oops|BUG:|%Error|assert)',re.I)
seen=set();last=0
out=open('/opt/testharness/runs/netboot-watch.log','a',buffering=1)
print(time.strftime('%F %T'),'NETBOOT_WATCH_START',file=out)
while True:
    try:
        od=Path('/opt/testharness/runs')/TAG/'output'; cyc=0
        lp=od/'run-hyp8.log'
        if lp.is_file():
            lines=lp.read_text(errors='replace').splitlines()[-1000:]
            for ln in reversed(lines):
                m=re.search(r'\bcyc=(\d+)',ln)
                if m: cyc=int(m.group(1));break
        up=od/'uart.txt'
        if up.is_file():
            for ln in up.read_text(errors='replace').splitlines():
                if KEY.search(ln) and ln not in seen:
                    seen.add(ln);print(time.strftime('%F %T'),TAG,'MILESTONE',f'cyc={cyc}',ln,file=out)
        if cyc//10000000>last:
            last=cyc//10000000
            print(time.strftime('%F %T'),TAG,'CYC',cyc,file=out)
    except Exception:
        traceback.print_exc(file=out)
    time.sleep(180)
'''
ingest='''#!/bin/bash
for i in $(seq 1 240); do
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-net-netboot2-linuxboot >/dev/null 2>&1
  sleep 600
done
'''
from pathlib import Path
for path,data,name in [('/tmp/netboot_watch.py',watch,'netboot_watch.py'),('/tmp/netboot_ingest.sh',ingest,'netboot_ingest.sh')]:
    lp=Path('.devin-tmp')/name
    lp.write_text(data)
    r.push(lp,path)
cmd='''chmod +x /tmp/netboot_ingest.sh /tmp/netboot_watch.py
pgrep -af "netboot_watch.py|netboot_ingest.sh" || true
nohup python3 /tmp/netboot_watch.py >/tmp/netboot_watch.nohup 2>&1 & echo WATCH_PID=$!
nohup /tmp/netboot_ingest.sh >/tmp/netboot_ingest.nohup 2>&1 & echo INGEST_PID=$!
'''
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
