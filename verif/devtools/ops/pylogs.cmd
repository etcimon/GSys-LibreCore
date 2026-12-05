python3 - <<'PY'
from pathlib import Path
import re,json,os
root=Path('/opt/testharness/runs')
print('=== directed summaries ===')
out=root/'hyp8-zicclsm-all-t4/output'
for name in ['hyp8_zicclsm.log','mc_store_load_new_line.log','mc_zicclsm_ooo_overlap.log','build_driver.log']:
    p=out/name
    print(f'--- {name} ---')
    if not p.exists(): print('missing'); continue
    text=p.read_bytes().decode('utf-8','replace')
    for pat in [r'\*\*\*[^\n]*',r'program exit code \d+',r'HELD:[^\n]*',r'cycle budget reached',r'stopped retiring[^\n]*',r'retired no instruction[^\n]*',r'fail[0-9a-zA-Z_]*[^\n]*',r'PASS[^\n]*',r'FAIL[^\n]*']:
        ms=re.findall(pat,text,re.M)
        if ms:
            print('PAT',pat,'count',len(ms),'last')
            for m in ms[-8:]: print(' ',m[:400])
    print('tail1200:')
    print(text[-1200:])
print('=== witness summaries ===')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
    out=root/tag/'output'
    print(f'--- {tag} witness.json ---')
    wp=out/'witness.json'
    print(wp.read_text(errors='replace') if wp.exists() else 'missing')
    p=out/'run-hyp8.log'
    print(f'--- {tag} run-hyp8.log ---')
    if not p.exists(): print('missing'); continue
    text=p.read_bytes().decode('utf-8','replace')
    lines=text.splitlines()
    print('lines',len(lines),'bytes',p.stat().st_size)
    for pat in [r'\[cycprog\].*',r'\[stall-census\].*',r'\[hang\].*',r'\[equiv\].*',r'\[smt-stats\].*',r'\[l[23][^\n]*',r'Response Errored',r'%Error[^\n]*',r'\*\*\*[^\n]*',r'program exit code \d+',r'cycle budget reached',r'stopped retiring[^\n]*',r'retired no instruction[^\n]*']:
        ms=[ln for ln in lines if re.search(pat,ln)]
        if ms:
            print('PAT',pat,'count',len(ms),'last')
            for m in ms[-8:]: print(' ',m[:500])
    print('tail lines:')
    for ln in lines[-30:]: print(ln[:700])
PY
