python3 - <<'PY'
from pathlib import Path
import json,re,os
root=Path('/opt/testharness/runs')
for tag in ['hyp8-zicclsm-all-t4','hyp8-witness-zicclsm-all4','hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3']:
    out=root/tag/'output'
    print(f'=== {tag} ===')
    if not out.exists():
        print('missing')
        continue
    for name in ['results.json','mc-directed-results.json','smokes-results.json','witness.json']:
        p=out/name
        if p.exists():
            try:
                j=json.loads(p.read_text(errors='replace'))
                print(name, json.dumps(j, indent=2)[:5000])
            except Exception as e: print(name,'unparsed',e)
    for name in ['hyp8_zicclsm.log','mc_store_load_new_line.log','mc_zicclsm_ooo_overlap.log','build_driver.log','run-hyp8.log','uart.txt']:
        p=out/name
        if not p.exists(): continue
        b=p.read_bytes()
        text=b.decode('utf-8','replace')
        print(f'--- {name}: bytes={len(b)} lines={text.count(chr(10))} mtime={p.stat().st_mtime}')
        pats=[]
        for pat in [r'\*\*\*[^\n]*', r'program exit code \d+', r'tohost\s*=\s*\S+', r'cycle budget reached', r'stopped retiring[^\n]*', r'retired no instruction[^\n]*', r'\[cycprog\][^\n]*', r'\[hang\][^\n]*', r'\[uart\][^\n]*', r'Linux version[^\n]*', r'OpenWrt[^\n]*', r'login:[^\n]*']:
            ms=re.findall(pat,text,re.M)
            if ms: pats.append((pat,ms[-5:]))
        for pat,ms in pats:
            print('PAT',pat)
            for m in ms: print(' ',m[:500])
        print('TAIL')
        print(text[-2500:])
print('=== processes ===')
os.system("ps -eo pid,ppid,etime,pcpu,pmem,args | grep Variane_testharness | grep -v grep || true")
PY
