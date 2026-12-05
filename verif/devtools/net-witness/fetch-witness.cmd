python3 - <<'PY'
from pathlib import Path
root=Path('/opt/testharness/runs')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
    for name in ['witness.json','run-hyp8.log']:
        p=root/tag/'output'/name
        print(f'=====BEGIN {tag}--{name}=====')
        if p.exists():
            print(p.read_bytes().decode('utf-8','replace'), end='')
        print(f'\n=====END {tag}--{name}=====')
PY
