import base64,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=r'''
import time,re,os
from pathlib import Path
D=['hyp8-bootwitness-camref-openwrt64sbi1m','hyp8-bootwitness-camref-openwrt64sbi1mup','hyp8-bootwitness-camref-openwrt64sbi1mupzr','hyp8-bootwitness-camref-openwrtfastuartdbg600','hyp8-bootwitness-camref-openwrt64sbi1msh','hyp8-bootwitness-camref-canonical800r','hyp8-bootwitness-camref-canonical2500r']
PATS=[('MEMORY','Memory:'),('SLUB','SLUB:'),('SMP','smp:'),('CLKSRC','clocksource'),('TIMEKEEP','timekeeping'),('CRNG','crng init done'),('RUNINIT','Run /init'),('INITALIVE','init: Console is alive'),('PROCD','procd:'),('SHELL',"can't access tty"),('LOGIN','login'),('ENTER','press Enter'),('PANIC','panic'),('OOPS','Oops'),('BUG','BUG:')]
out=open('/opt/testharness/runs/bootwatch10-openwrt.log','a',buffering=1)
seen=set();last={}
out.write(time.strftime('%F %T')+' WATCH10_START\n')
for i in range(1200):
    for d in D:
        root=Path('/opt/testharness/runs')/d/'output'
        cyc='?'
        try:
            lines=(root/'run-hyp8.log').read_text(errors='replace').splitlines()
            for x in reversed(lines):
                m=re.search(r'\[cycprog\].*cyc=(\d+)',x)
                if m: cyc=m.group(1);break
        except Exception: pass
        try: uart=(root/'uart.txt').read_text(errors='replace')
        except Exception: uart=''
        try: runlog=(root/'run-hyp8.log').read_text(errors='replace')[-200000:]
        except Exception: runlog=''
        for key,pat in PATS:
            if (d,key) not in seen and pat in uart:
                line=next((x.strip() for x in reversed(uart.splitlines()) if pat in x),'')
                out.write(f'{time.strftime("%F %T")} {d} {key} cyc={cyc} {line[:180]}\n');seen.add((d,key))
        for key,pat in [('VERR','%Error'),('ASSERT','Assertion')]:
            if (d,key) not in seen and pat in runlog:
                out.write(f'{time.strftime("%F %T")} {d} {key} cyc={cyc}\n');seen.add((d,key))
        if int(cyc or 0) and (d not in last or int(cyc)-last[d]>=10000000):
            out.write(f'{time.strftime("%F %T")} {d} CYC cyc={cyc} uart={len(uart)}\n');last[d]=int(cyc)
    time.sleep(60)
out.write(time.strftime('%F %T')+' WATCH10_END\n')
'''
b64=base64.b64encode(script.encode()).decode()
r=th.Remote(th.HOST);r.start_master()
cmd='printf %s '+b64+' | base64 -d >/tmp/bootwatch10.py; if [ -f /tmp/watch10pid ]; then kill $(cat /tmp/watch10pid) 2>/dev/null || true; fi; nohup python3 /tmp/bootwatch10.py >/tmp/bootwatch10.err 2>&1 </dev/null & echo $! >/tmp/watch10pid; echo started-$(cat /tmp/watch10pid);'
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
