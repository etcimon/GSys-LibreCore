import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='for t in hyp8-bootwitness-iqkill-1cpu hyp8-bootwitness-iqkill-fasttime; do echo ==== $t; wc -c /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; tail -c 400 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | od -An -tx1c | tail -30; echo TEXT; tail -c 400 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; echo; done'
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()
