python3 - <<'PY'
from pathlib import Path
for tag in ['hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-openwrtinitxrdl7-800']:
 lines=Path('/opt/testharness/runs/'+tag+'/output/uart.txt').read_text(errors='ignore').splitlines()
 xs=[l.split('Kernel command line: ',1)[1] for l in lines if 'Kernel command line: ' in l]
 if xs:
  x=xs[0];print(tag,'len',len(x),'tail',repr(x[-100:]))
PY
