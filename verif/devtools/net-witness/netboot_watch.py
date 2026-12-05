#!/usr/bin/env python3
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
