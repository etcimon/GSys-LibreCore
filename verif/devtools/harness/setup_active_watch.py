import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=r'''#!/usr/bin/env python3
import re,time,traceback
from pathlib import Path
TAGS=['hyp8-bootwitness-camref-openwrtfastuartdbg600','hyp8-bootwitness-camref-openwrtfastuartsh400','hyp8-bootwitness-camref-canonical2500r']
KEY=re.compile(r'(Memory:|SLUB:|clocksource|Switched to clocksource|initcall|initramfs|Freeing unused|Run /init|as init process|Console is alive|procd|press Enter|can.t access tty|Kernel panic|Oops|BUG:|%Error|assert)',re.I)
last={t:0 for t in TAGS};seen={t:set() for t in TAGS}
out=open('/opt/testharness/runs/bootwatch-active.log','a',buffering=1)
print(time.strftime('%F %T'),'ACTIVE_WATCH_START',file=out)
while True:
    try:
        for tag in TAGS:
            od=Path('/opt/testharness/runs')/tag/'output'
            cyc=0
            lp=od/'run-hyp8.log'
            if lp.is_file():
                lines=lp.read_text(errors='replace').splitlines()[-500:]
                for ln in reversed(lines):
                    m=re.search(r'\bcyc=(\d+)',ln)
                    if m: cyc=int(m.group(1));break
            up=od/'uart.txt'
            if up.is_file():
                for ln in up.read_text(errors='replace').splitlines():
                    if KEY.search(ln) and ln not in seen[tag]:
                        seen[tag].add(ln);print(time.strftime('%F %T'),tag,'MILESTONE',f'cyc={cyc}',ln,file=out)
            if cyc//10000000>last[tag]:
                last[tag]=cyc//10000000
                print(time.strftime('%F %T'),tag,'CYC',cyc,file=out)
    except Exception:
        traceback.print_exc(file=out)
    time.sleep(180)
'''
r=th.Remote(th.HOST);r.start_master();b=base64.b64encode(script.encode()).decode();cmd='echo '+b+'|base64 -d >/tmp/bootwatch_active.py;chmod +x /tmp/bootwatch_active.py;nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.nohup 2>&1 & echo ACTIVE_WATCH_PID=$!';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
