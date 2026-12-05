import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd = r'''
echo ===PROCS===
ps -eo pid,etimes,pcpu,cmd | grep -E "Variane_testharness.*localmc-stage|run_hyp8|mc_smode" | grep -v grep | head -30 || true
echo ===WITNESS_LOG_STATUS===
for tag in hyp8-witness-zicclsmfix hyp8-witness-zicclsm-all3 hyp8-witness-zicclsm-all4; do
  d=/opt/testharness/runs/$tag
  echo ---$tag---
  if [ -f $d/run-hyp8.log ]; then
    ls -l $d/run-hyp8.log
    tail -100 $d/run-hyp8.log | grep -E "\[cycprog\]|\[hang\]|\[mc_verdict\]|\[uart\]|OpenSBI|Linux version|TERMINATED|Error|Warning" | tail -14 || true
  fi
done
echo ===SMODE_RUNS===
for d in /opt/testharness/runs/*smode* /opt/testharness/runs/mc-smode*; do
  [ -d "$d" ] || continue
  echo ---$(basename $d)---
  ls -lt "$d" | head -8
  find "$d" -maxdepth 1 -type f -name "*.log" -printf "%f %s %TY-%Tm-%Td %TH:%TM:%TS\n" | head -10
done
echo ===TRACEDB_RUNS===
python3 /opt/testharness/tracedb/query.py "select id,tag,test,verdict,last_cycle,n_events,n_uart from run where tag like '%smode%' or tag like '%zicclsm%' order by id desc limit 30" 2>/dev/null || true
'''
rem=th.Remote(th.HOST)
try:
    rem.start_master()
    p=rem.run(cmd,check=False,capture=True,timeout=45)
    print(p.stdout)
    if p.stderr: print(p.stderr,file=sys.stderr)
    sys.exit(p.returncode)
finally:
    rem.close()
