echo NETBOOT5
base=/opt/testharness/runs/hyp8-net-netboot5-pgo-build/output
ls -la $base 2>/dev/null | head -12
cat $base/result.json 2>/dev/null | head -20 || true
for f in $base/lint-scalar.log $base/lint-smt2.log; do echo LOG:$f; test -f $f && { echo errors=$(grep -c '^%Error' $f 2>/dev/null); tail -3 $f; } || echo missing; done
echo POST; cat /opt/testharness/runs/netboot5-postbuild.log 2>/dev/null || true
echo PROCS; ps -eo pid,etime,cmd | grep -E 'run_hyp8_integration|netboot5|Variane_testharness' | grep -v grep | head -12
echo VLT; ls /opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator 2>&1
