import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="""for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtblshj12-500 hyp8-bootwitness-camref-openwrtinitrngj12-800; do
 echo TAG:$t
 tail -4 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | sed 's/^/U:/'
 grep -a cycprog /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed 's/^/P:/'
 echo
done
ps aux | grep -E 'Variane_testharness|bootwatch|ingest' | grep -v grep | head -20"""
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
