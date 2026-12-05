import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd=r'''
for tag in hyp8-witness-zicclsmfix hyp8-witness-zicclsm-all3 hyp8-witness-zicclsm-all4; do
 echo ---$tag---
 find /opt/testharness/runs/$tag -maxdepth 2 -type f -printf "%p %s %TY-%Tm-%TdT%TH:%TM:%TS\n" 2>/dev/null | sort | tail -15
 for f in /opt/testharness/runs/$tag/output/sim.log /opt/testharness/runs/$tag/output/run.log /opt/testharness/runs/$tag/output/run-hyp8.log; do
  [ -f $f ] && { echo FILE:$f; stat -c "size=%s mtime=%y" $f; tail -c 12000 $f | tr '\000' '?' | tail -30; }
 done
done
'''
r=th.Remote(th.HOST)
r.start_master()
p=r.run(cmd,check=False,capture=True,timeout=35)
print(p.stdout)
print(p.stderr,file=sys.stderr)
r.close()
sys.exit(p.returncode)
