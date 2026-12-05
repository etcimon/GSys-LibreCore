import sys,json
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r"""echo DIRPROC; ps -eo pid,etime,args | grep mc-squashfix3-directed-t1 | grep Variane | grep -v grep | sed -E 's#.*elf/([^ ]+)\.elf.*#\1#' | head -3;
echo DIRRESULT; python3 - <<'PY2'
import json
p='/opt/testharness/runs/mc-squashfix3-directed-t1/output/mc-directed-results.json'
try:
 d=json.load(open(p)); print('sha',d.get('modelSha256'))
 for n,v in (d.get('tests') or {}).items(): print(n,'cyc',v.get('cycles'),'progExit',v.get('progExit'),'modelErr',v.get('modelErrors'))
except Exception as e: print('noparse',e)
PY2
echo CONTROL; tail -18 /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/uart.txt 2>/dev/null; echo CONTROL_CYC; tail -3 /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/run-hyp8.log 2>/dev/null;
echo SQUASHBOOT; ls -l /opt/testharness/runs/hyp8-bootwitness-squashfix3-1cpu/output/uart.txt 2>/dev/null; tail -3 /opt/testharness/runs/hyp8-bootwitness-squashfix3-1cpu/output/run-hyp8.log 2>/dev/null"""
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
