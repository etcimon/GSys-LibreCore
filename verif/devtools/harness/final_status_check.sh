echo BOPT2
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json 2>/dev/null || echo building
ps auxww | grep 'hyp8-integ-poshead-camref2-storamic-bopt2' | grep -v grep | sed -n '1,3p' || true
echo WITNESS_CYCLES
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute("select tag,verdict,last_cycle from run where tag in ('hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-storamicbopt2500') order by tag"):
 print(row)
PY
echo STORAMIC_UART_TAIL
tail -12 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null || true
echo ERRORS
for f in /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt; do grep -E 'Kernel panic|Oops|BUG:|%Error|STORAMIC_CKPT_STATE.*error=1' "$f" 2>/dev/null | tail -3; done
