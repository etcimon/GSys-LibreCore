echo ALLTAIL_BEGIN
python3 - <<'PYEOF'
import json, re, subprocess
from pathlib import Path

def tail(p,n):
    try:
        with open(p,'rb') as f:
            f.seek(0,2); sz=f.tell(); f.seek(max(0,sz-n)); return sz,f.read()
    except FileNotFoundError: return 0,b''
for t in ['netbootw17diag','netbootw18full','netbootw19faststrict','netbootw20quietstrict']:
    d=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output'
    print('==',t,'==')
    if not d.is_dir(): print('missing'); continue
    rsz,rb=tail(d/'run-hyp8.log',120000)
    usz,ub=tail(d/'uart.txt',50000)
    print('sizes',rsz,usz)
    try:
        w=json.loads((d/'witness.json').read_text())
        print('pid',w.get('pid'),'model',str(w.get('modelSha256'))[:16],'elf',str(w.get('elfSha256'))[:16])
        ps=subprocess.run(['ps','-o','pid,etime,pcpu,pmem,stat,cmd','-p',str(w.get('pid'))],capture_output=True,text=True,timeout=3)
        print((ps.stdout.strip() or 'process-not-found').splitlines()[-1])
    except Exception as e: print('witnesserr',repr(e))
    cyc=re.findall(rb'\[cycprog\].*?cyc=(\d+).*?retired=(\d+).*?last_pc=([0-9a-f]+)', rb)
    print('lastcyc',cyc[-3:])
    print('markers-tail',sorted(set(x.decode(errors='replace') for x in re.findall(rb'NETWIT_[A-Z0-9_]+|Run /init[^\r\n]*|Kernel panic[^\r\n]*|virtio[^\r\n]*',ub))))
    print('uarttail',repr(ub[-1200:]))
    print('runtexttail',rb[-1800:].decode(errors='replace'))
print('LOAD',open('/proc/loadavg').read().strip())
PYEOF
echo ALLTAIL_END
