import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''for t in hyp8-bootwitness-1cpu hyp8-bootwitness-miswrap-1cpu hyp8-bootwitness-squashfix3-1cpu hyp8-bootwitness-1cpu-rvfi; do
 echo TAG:$t
 for pat in 6088a801 "Unable to handle" bootconsole "Linux version"; do
   printf '%s: ' "$pat"
   grep -a -m1 -n "$pat" /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | cut -c1-180
 done
done
find /opt/testharness/runs/hyp8-bootwitness-1cpu/output -maxdepth 1 -type f -printf "%f %s
" 2>/dev/null | sort | head -50'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
