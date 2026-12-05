import json, re, subprocess
from pathlib import Path

def tail(path,n):
    with open(path,'rb') as f:
        f.seek(0,2); sz=f.tell(); f.seek(max(0,sz-n)); return sz,f.read()

print('STATUS_BEGIN')
for t in ['netbootw17diag','netbootw18full','netbootw19faststrict','netbootw20quietstrict']:
    d=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output'
    print('TAG',t)
    if not d.is_dir():
        print('MISSING'); continue
    try:
        w=json.loads((d/'witness.json').read_text())
        ps=subprocess.run(['ps','-o','pid,etime,pcpu,pmem,stat','-p',str(w['pid'])],capture_output=True,text=True,timeout=3)
        print('PROC',w['pid'],repr(ps.stdout))
    except Exception as e: print('PROCERR',repr(e))
    rsz,rb=tail(d/'run-hyp8.log',100000)
    usz,ub=tail(d/'uart.txt',20000)
    print('SIZES',rsz,usz)
    cyc=[]
    for line in rb.splitlines():
        if line.startswith(b'[cycprog]'):
            vals={}
            for x in line.decode(errors='replace').split():
                if '=' in x:
                    k,v=x.split('=',1); vals[k]=v
            cyc.append((vals.get('cyc'),vals.get('retired'),vals.get('last_pc')))
    print('CYC',cyc[-4:])
    print('UART_REPR',repr(ub))
print('STATUS_END')
