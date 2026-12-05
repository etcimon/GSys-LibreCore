echo HOST_STATUS_BEGIN
date -Is
echo '-- load --'
uptime
echo '-- relevant processes --'
ps -eo pid,ppid,etime,pcpu,pmem,cmd --sort=-pcpu | grep -E 'hyp8-netwitness|speedcfg|Vg6lc|z3|smt|netbootw' | grep -v grep | head -40 || true
echo '-- run dirs --'
ls -ld /opt/testharness/runs/hyp8-netwitness-netbootw* /opt/testharness/runs/hyp8-net-speedcfg1-pgo-build 2>/dev/null || true
for t in netbootw17diag netbootw18full netbootw19faststrict netbootw20quietstrict; do
  d=/opt/testharness/runs/hyp8-netwitness-$t
  echo "== $t =="
  [ -f "$d/witness.json" ] && cat "$d/witness.json" | tr '\n' ' ' | head -c 1200 && echo
  echo '-- procs --'
  ps -eo pid,ppid,etime,pcpu,pmem,cmd | grep "$t" | grep -v grep || true
  echo '-- progress --'
  grep -aE 'cycprog|cycles' "$d/run-hyp8.log" 2>/dev/null | tail -4 || true
  echo '-- markers --'
  grep -aE 'NETWIT_|Run /init|virtio|Kernel panic|BUG:|Oops|Freeing unused|login:|Welcome' "$d/output/uart.txt" 2>/dev/null | tail -60 || true
  echo '-- uart tail --'
  tail -c 2500 "$d/output/uart.txt" 2>/dev/null | tr '\r' '\n' | tail -25 || true
done
echo '-- verify/formal candidates --'
ls -ld /opt/testharness/runs/*verify* /opt/testharness/runs/*formal* /opt/testharness/runs/*g6lc*formal* 2>/dev/null | tail -30 || true
echo HOST_STATUS_END
