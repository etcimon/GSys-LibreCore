base=/opt/testharness/runs/hyp8-net-wide-harness-lint
echo STATUS; cat $base/status.txt 2>/dev/null || echo running-no-status
echo PID; ps -p $(cat $base/pid 2>/dev/null) -o pid,etime,cmd 2>/dev/null | tail -1
for f in $base/lint-*.log; do test -f $f || continue; echo ===$(basename $f)===; grep '^%Error' $f | head -15; echo errors=$(grep -c '^%Error' $f); tail -3 $f; done
