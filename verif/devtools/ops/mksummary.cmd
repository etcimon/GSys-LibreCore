python3 - <<'PY' >/tmp/hyp8-summary.txt
from pathlib import Path
import re,json,os
root=Path('/opt/testharness/runs')
print('DIRECTED')
out=root/'hyp8-zicclsm-all-t4/output'
for name in ['hyp8_zicclsm.log','mc_store_load_new_line.log','mc_zicclsm_ooo_overlap.log','build_driver.log']:
    p=out/name
    print(f'[{name}]')
    if not p.exists(): print('missing'); continue
    text=p.read_bytes().decode('utf-8','replace')
    hits=[]
    for pat in [r'\*\*\*[^\n]*',r'program exit code \d+',r'HELD:[^\n]*',r'cycle budget reached',r'stopped retiring[^\n]*',r'retired no instruction[^\n]*',r'fail[0-9a-zA-Z_]*[^\n]*']:
        ms=re.findall(pat,text,re.M)
        if ms: hits += [(pat,len(ms),ms[-3:])]
    if hits:
        for pat,n,ms in hits:
            print('pat',pat,'count',n)
            for m in ms: print(' ',m[:240])
    else:
        print('no verdict patterns')
    lines=text.splitlines()
    print('lastlines:')
    for ln in lines[-5:]: print(ln[:300])
print('WITNESSES')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
    out=root/tag/'output'
    print(f'[{tag}]')
    wp=out/'witness.json'
    if wp.exists():
        try:
            j=json.loads(wp.read_text(errors='replace'))
            print('pid',j.get('pid'),'model',str(j.get('modelSha256'))[:12],'budget',j.get('budget'),'wait',j.get('waitPids'))
            print('argv',' '.join(j.get('argv',[])[:12]))
        except Exception as e: print('witness json err',e)
    p=out/'run-hyp8.log'
    if not p.exists(): print('no run log'); continue
    b=p.read_bytes()
    text=b.decode('utf-8','replace')
    lines=text.splitlines()
    print('bytes',len(b),'lines',len(lines))
    pats=[r'\[cycprog\]',r'\[hang\]',r'Response Errored',r'%Error',r'\*\*\*',r'program exit code',r'cycle budget reached',r'stopped retiring',r'retired no instruction']
    for pat in pats:
        ms=[ln for ln in lines if re.search(pat,ln)]
        if ms:
            print('pat',pat,'count',len(ms))
            for m in ms[-4:]: print(' ',m[:260])
    print('lastlines:')
    for ln in lines[-12:]: print(ln[:300])
print('PROCS')
os.system("ps -eo pid,etime,pcpu,args | grep Variane_testharness | grep -v grep || true")
PY
echo wrote $(wc -c </tmp/hyp8-summary.txt) bytes
