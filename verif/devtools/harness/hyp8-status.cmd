for d in hyp8-zicclsm-all-t4 hyp8-witness-zicclsm-all4 hyp8-witness-zicclsmfix hyp8-witness-zicclsm-all3; do
  echo "===$d"
  ls -lta "/opt/testharness/runs/$d/output" 2>/dev/null | head -35
done
echo '===PROCS'
ps -eo pid,ppid,etime,pcpu,pmem,args | grep Variane_testharness | grep -v grep || true
