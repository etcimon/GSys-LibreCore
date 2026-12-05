#!/bin/bash
# shell watcher: wait for hwpfcensus witness binary, then launch directed measurement
cd /e/cva6
LOG=.devin-tmp/watch_hwpfcensus.log
echo "watcher start $(date -u +%H:%M:%S)" > $LOG
for i in $(seq 1 70); do
  OUT=$(PYTHONUTF8=1 python verif/regress/remote/testharness_proxy.py shell "test -x /opt/testharness/runs/hyp8-witness-hpdautopf-hwpfcensus/output/model/Variane_testharness && echo READY || echo WAIT" 2>/dev/null | grep -aE 'READY|WAIT' | tail -1)
  echo "poll $i $(date -u +%H:%M:%S): $OUT" >> $LOG
  if [ "$OUT" = "READY" ]; then
    echo "BINARY READY - launching measurement" >> $LOG
    python .devin-tmp/run_directed_model.py hyp8-witness-hpdautopf-hwpfcensus mc-directed-hwpfcensus-t1 >> $LOG 2>&1
    echo "measurement launcher returned rc=$?" >> $LOG
    exit 0
  fi
  sleep 90
done
echo "TIMEOUT waiting for binary" >> $LOG
