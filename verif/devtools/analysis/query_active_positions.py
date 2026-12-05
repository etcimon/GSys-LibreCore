import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
tags=['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8-800']
remote='''
import json,re
from pathlib import Path
for tag in '''+repr(tags)+''':
 out=Path('/opt/testharness/runs')/tag/'output'
 w=json.load(open(out/'witness.json')) if (out/'witness.json').exists() else {}
 log=(out/'run-hyp8.log').read_text(errors='replace') if (out/'run-hyp8.log').exists() else ''
 ms=re.findall(r'\[cycprog\].*?cyc=(\d+).*?retired=(\d+).*?last_pc=([0-9a-f]+)',log)
 print(tag,'pid',w.get('pid'),'pos',ms[-1] if ms else None,'uart',len((out/'uart.txt').read_bytes()) if (out/'uart.txt').exists() else 0)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3',capture=True,check=False,timeout=20);print(p.stdout)
# inspect mini witness json/files
p=r.run('ls -la /opt/testharness/runs/fw1cpu-openwrt-blshzmini64/output 2>/dev/null | tail -15; cat /opt/testharness/runs/fw1cpu-openwrt-blshzmini64/output/firmware.sha256 2>/dev/null; ls /opt/testharness/smt2pkg/lean/*mini* 2>/dev/null | tail -30',capture=True,check=False,timeout=20);print('MINIASSETS');print(p.stdout)
r.close()
