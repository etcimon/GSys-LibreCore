import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""echo '---build-procs'
ps -eo pid,ppid,etime,pcpu,args | grep -E 'hyp8-witness-l3pf-(wfifo|l3pf2)|verilator_bin|Variane_testharness' | grep -v grep | tail -30
echo '---build-files'
for t in hyp8-witness-l3pf-wfifo hyp8-witness-l3pf2; do
  echo ===$t
  ls -l /opt/testharness/runs/$t/output/model/Variane_testharness 2>/dev/null || echo no_binary
  echo driver; tail -8 /opt/testharness/runs/$t/output/build_driver.log 2>/dev/null
  echo model; tail -12 /opt/testharness/runs/$t/output/model/build.log 2>/dev/null
done"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
