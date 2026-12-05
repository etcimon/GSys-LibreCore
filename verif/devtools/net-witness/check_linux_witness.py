import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
base='/opt/testharness/runs/hyp8-net-netboot2-linuxboot/output'
cmd=f'''if kill -0 2352109 2>/dev/null; then echo PROC=alive; else echo PROC=dead; fi
for f in {base}/run-hyp8.log {base}/uart.txt {base}/tracedb/events.jsonl; do echo ---$f; test -f $f && {{ ls -l $f; grep -aE "virtio|Virtio|eth[0-9]|net|NET:|%Error|panic|Oops|BUG" $f 2>/dev/null | tail -30; }} || echo missing; done
'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
