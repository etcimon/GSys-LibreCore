import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd=r'''
echo PROCS
ps -eo pid,stat,%cpu,etime,cmd | grep -E "Variane_testharness|hyp8-witness-l3pf4xpgqr-l2pfm4.*(make|cc1plus|g\+\+)" | grep -v grep | head -12 || true
echo SCANLOG
f=/opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/mc_l3_stride_scan.log
ls -l "$f" 2>/dev/null || true
tail -3 "$f" 2>/dev/null | cut -c1-240 || true
echo DRIVER
tail -5 /opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/driver.log 2>/dev/null || true
echo BUILD
printf objs=; find /opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model -name '*.o' 2>/dev/null | wc -l
printf bin=; test -f /opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model/Variane_testharness && echo yes || echo no
'''
r=th.Remote(th.HOST)
try:
 r.start_master(); p=r.run(cmd,check=False,capture=True,timeout=45); print(p.stdout); print(p.stderr,file=sys.stderr)
finally:r.close()
