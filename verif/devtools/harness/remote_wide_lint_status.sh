base=/opt/testharness/runs/hyp8-net-wide-soc-lint
echo STATUS; cat $base/status.txt 2>/dev/null || echo running-no-status
echo PID; cat $base/pid 2>/dev/null; ps -p $(cat $base/pid 2>/dev/null) -o pid,etime,cmd 2>/dev/null | tail -1
echo LOGS; ls -l $base/lint-*.log 2>/dev/null || true
for f in $base/lint-*.log; do test -f $f || continue; echo ===$(basename $f)===; grep '^%Error' $f | head -12; echo errors=$(grep -c '^%Error' $f); tail -3 $f; done
