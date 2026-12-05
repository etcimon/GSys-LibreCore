echo ALLSTATUS_BEGIN
python3 - <<'PYEOF'
import json, os, re, subprocess
from pathlib import Path
for t in ['netbootw17diag','netbootw18full','netbootw19faststrict','netbootw20quietstrict']:
    d=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output'
    print('==',t,'==')
    if not d.is_dir(): print('missing'); continue
    for f in ['run-hyp8.log','uart.txt']:
        p=d/f
        print(f, p.stat().st_size if p.exists() else 'missing')
    try:
        w=json.loads((d/'witness.json').read_text())
        print('pid',w.get('pid'),'model',str(w.get('modelSha256'))[:16],'elf',str(w.get('elfSha256'))[:16])
        ps=subprocess.run(['ps','-o','pid,etime,pcpu,pmem,stat,cmd','-p',str(w.get('pid'))],capture_output=True,text=True)
        print(ps.stdout.strip() or 'process-not-found')
    except Exception as e: print('witnesserr',repr(e))
    rb=(d/'run-hyp8.log').read_bytes() if (d/'run-hyp8.log').exists() else b''
    ub=(d/'uart.txt').read_bytes() if (d/'uart.txt').exists() else b''
    print('lastcyc', re.findall(rb'\[cycprog\].*?cyc=(\d+).*?retired=(\d+).*?last_pc=([0-9a-f]+)', rb[-200000:])[-3:])
    print('markers', sorted(set(x.decode(errors='replace') for x in re.findall(rb'NETWIT_[A-Z0-9_]+|Run /init[^\r\n]*|Kernel panic[^\r\n]*|virtio[^\r\n]*', ub))))
    print('uarttail',repr(ub[-2000:]))
    print('runtexttail')
    print(rb[-2500:].decode(errors='replace'))
print('LOAD')
print(open('/proc/loadavg').read().strip())
PYEOF
echo ALLSTATUS_END
