import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
Ds=['hyp8-bootwitness-camref-openwrt64sbi1m','hyp8-bootwitness-camref-openwrt64sbi1mup','hyp8-bootwitness-camref-openwrt64sbi1msh']
r=th.Remote(th.HOST);r.start_master()
for d in Ds:
 p=r.run('grep cycprog /opt/testharness/runs/'+d+'/output/run-hyp8.log 2>/dev/null | tail -1; echo UBYTES:$(wc -c < /opt/testharness/runs/'+d+'/output/uart.txt 2>/dev/null); echo UTAIL; tail -c 500 /opt/testharness/runs/'+d+'/output/uart.txt 2>/dev/null | cat -v; echo ERR; grep -E "%Error|panic|Oops|BUG:|assert" /opt/testharness/runs/'+d+'/output/run-hyp8.log /opt/testharness/runs/'+d+'/output/uart.txt 2>/dev/null | tail -3',capture=True,check=False,timeout=20)
 print('===',d);print(p.stdout[-1800:])
p=r.run('echo LOAD;uptime;echo INGEST;cat /tmp/auto-ingest-diag.pid 2>/dev/null;ps -p $(cat /tmp/auto-ingest-diag.pid 2>/dev/null) -o pid=,stat= 2>/dev/null',capture=True,check=False,timeout=15)
print(p.stdout)
r.close()
