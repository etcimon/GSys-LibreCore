echo FAST2_BEGIN
date -Is; uptime
for t in netbootw17diag netbootw18full netbootw19faststrict netbootw20quietstrict; do
 d=/opt/testharness/runs/hyp8-netwitness-$t/output
 echo "== $t =="
 if [ -d "$d" ]; then
  ls -lh "$d/run-hyp8.log" "$d/uart.txt" 2>/dev/null
  pid=$(sed -n 's/.*"pid": \([0-9][0-9]*\).*/\1/p' "$d/witness.json" 2>/dev/null | head -1)
  echo "pid=$pid"
  [ -n "$pid" ] && ps -o pid,etime,pcpu,pmem,stat,cmd -p "$pid" 2>&1 | head -3
  echo '-- run tail --'
  tail -c 12000 "$d/run-hyp8.log" 2>/dev/null | tr '\r' '\n' | tail -35
  echo '-- uart tail --'
  tail -c 8000 "$d/uart.txt" 2>/dev/null | tr '\r' '\n' | tail -35
 else echo missing; fi
done
echo FAST2_END
