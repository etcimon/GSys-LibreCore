python3 - <<'PY'
import re
from pathlib import Path
for tag in ['netboot2','netboot3','netboot4','netboot5']:
    p=Path(f'/opt/testharness/runs/hyp8-net-{tag}-linuxboot/output/run-hyp8.log')
    print('===',tag,'===')
    if not p.exists():
        print('missing'); continue
    data=p.read_bytes()
    s=b''.join(m.group(1) for m in re.finditer(rb'\[uart\] (.)',data,re.DOTALL))
    print('uart_bytes',len(s))
    text=s.decode(errors='replace')
    lines=text.splitlines()
    hits=[ln for ln in lines if any(k in ln.lower() for k in ['virtio','eth0','eth1','network','panic','oops','bug:','net '] )]
    print('hits',len(hits))
    for ln in hits[-20:]: print(ln[:240])
    print('--tail--')
    for ln in lines[-12:]: print(ln[:240])
PY
