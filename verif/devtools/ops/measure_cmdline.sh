python3 - <<'PY'
import re
p='/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt'
s=open(p,'rb').read().decode('utf-8','ignore')
m=re.search(r'Kernel command line: (.*?)\n',s)
if m:
 x=m.group(1);print('len',len(x));print(x);print('tailrepr',repr(x[-100:]))
PY
