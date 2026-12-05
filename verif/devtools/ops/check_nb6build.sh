base=/opt/testharness/runs/hyp8-net-netboot6-pgo-build/output
echo OUT; ls -la $base 2>/dev/null | head -12 || echo no-output
echo RESULT; cat $base/results.json 2>/dev/null | grep -E 'netDataWidth|status|rc' | head -10 || true
echo LINT; for f in $base/lint-*.log; do test -f $f || continue; echo $(basename $f) errors=$(grep -c '^%Error' $f 2>/dev/null); done
echo PROC; ps -eo pid,etime,args | grep -E 'hyp8-net-netboot6|run_hyp8_integration' | grep -v grep | head -8
echo POST; cat /opt/testharness/runs/netboot6-postbuild.log 2>/dev/null || true
