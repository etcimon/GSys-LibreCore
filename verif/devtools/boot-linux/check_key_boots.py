import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import re
from pathlib import Path
tags=['hyp8-bootwitness-camref-openwrtblshzfast500','hyp8-bootwitness-camref-openwrtinitzfast800','hyp8-bootwitness-camref-openwrtblshzsstc12-500','hyp8-bootwitness-camref-openwrtinitxsstc12-800','hyp8-bootwitness-camref-openwrtinitfastsstc12-800','hyp8-bootwitness-camref-openwrtinitblsstc12-800','hyp8-bootwitness-camref-openwrtinitrngsstc12-800','hyp8-bootwitness-camref-canonical2500r']
for tag in tags:
 base=Path('/opt/testharness/runs')/tag/'output'
 try:run=(base/'run-hyp8.log').read_text(errors='replace');uart=(base/'uart.txt').read_text(errors='replace')
 except Exception as e:print(tag,'missing');continue
 ms=re.findall(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',run)
 tail=[x.strip() for x in uart.splitlines() if x.strip()][-2:]
 print(tag,'cyc',int(ms[-1][0])/1e6 if ms else 0,'ret',int(ms[-1][1])/1e6 if ms else 0,'pc',ms[-1][2] if ms else '-', 'marks', ''.join(['U' if 'Unpacking initramfs' in uart else '-','R' if 'Run /init' in uart else '-','S' if 'access tty' in uart else '-','T' if 'sstc extension' in uart else '-','E' if 'Please press Enter' in uart else '-']),'tail',tail)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
