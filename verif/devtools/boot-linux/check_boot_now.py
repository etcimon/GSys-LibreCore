import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tags=['hyp8-bootwitness-camref-openwrtfastuartdbgnh600','hyp8-bootwitness-camref-openwrtblsh300','hyp8-bootwitness-camref-openwrtleaninit600','hyp8-bootwitness-camref-openwrtminscan600','hyp8-bootwitness-camref-canonical2500r']
r=th.Remote(th.HOST);r.start_master()
for tag in tags:
 cmd='echo ==='+tag+';tail -30 /opt/testharness/runs/'+tag+'/output/run-hyp8.log 2>/dev/null | grep cycprog | tail -1;wc -c /opt/testharness/runs/'+tag+'/output/uart.txt 2>/dev/null;tail -10 /opt/testharness/runs/'+tag+'/output/uart.txt 2>/dev/null'
 p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout[-3500:])
p=r.run('date -u;uptime',capture=True,check=False,timeout=10);print(p.stdout);r.close()
