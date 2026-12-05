echo FAST_BEGIN
date -Is; uptime
for t in netbootw17diag netbootw18full netbootw19faststrict netbootw20quietstrict; do
 d=/opt/testharness/runs/hyp8-netwitness-$t/output
 echo "== $t =="
 if [ -d "$d" ]; then
  ls -lh "$d/run-hyp8.log" "$d/uart.txt" "$d/output/uart.txt" 2>/dev/null || true
  echo witness; cat "$d/witness.json" 2>/dev/null | grep -E '"pid"|modelSha256|elfSha256' || true
  echo procs; ps -eo pid,etime,pcpu,pmem,cmd | grep -F "$t" | grep -v grep || true
  echo modelprocs; pid=$(python3 -c 'import json;print(json.load(open("'$d'/witness.json"))["pid"])' 2>/dev/null); [ -n "$pid" ] && ps -o pid,etime,pcpu,pmem,cmd -p "$pid" || true
  echo cycprog; grep -a 'cycprog' "$d/run-hyp8.log" 2>/dev/null | tail -2 || tail -4 "$d/run-hyp8.log" 2>/dev/null || true
  echo uart-tail; for u in "$d/uart.txt" "$d/output/uart.txt"; do [ -f "$u" ] && tail -c 5000 "$u" | tr '\r' '\n' | tail -35; done
 else echo missing; fi
done
echo FAST_END
