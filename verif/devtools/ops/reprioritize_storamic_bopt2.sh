date -u +%FT%TZ
for t in hyp8-bootwitness-camref-storamicbopt2500 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
kill -STOP 1299106 2>/dev/null || true
taskset -pc 3,4 1342810 || true
echo orig_state $(awk '/^State:/{print $2,$3}' /proc/1299106/status 2>/dev/null)
taskset -pc 1342810 2>/dev/null || true
