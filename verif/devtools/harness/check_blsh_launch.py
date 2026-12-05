import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-openwrt-blsh/output/fw_payload.elf').read_bytes()
for s in [b'initcall_blacklist=inet_init',b'console=hvc0',b'earlycon=sbi',b'maxcpus=2']:
 print(s.decode(),b.count(s),b.find(s))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1;sleep 5;ps -eo pid,pcpu,etime,args|grep Variane_testharness|grep -v grep;tail -3 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblsh300/output/run-hyp8.log 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout[-7000:]);r.close()
