cat > /opt/testharness/runs/netboot15-noinval-memwatch.sh <<'EOF_WATCH'
#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot15-noinval-pgo-build/output
out=/opt/testharness/runs/hyp8-net-netboot15-noinval-l1line-memwatch/output
log=/opt/testharness/runs/netboot15-noinval-memwatch.log
echo MEMWATCH_WAIT $(date -Is) >$log
for i in $(seq 1 720); do
  if test -x $base/model/Variane_testharness && test -f $base/inputs/hyp8_net_virtio_l1line_coherence.elf; then break; fi
  sleep 10
done
if ! test -x $base/model/Variane_testharness || ! test -f $base/inputs/hyp8_net_virtio_l1line_coherence.elf; then echo MEMWATCH_NO_INPUT $(date -Is) >>$log; exit 1; fi
mkdir -p $out; cd $out
timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace +smt_mem_watch $base/inputs/hyp8_net_virtio_l1line_coherence.elf >run.log 2>&1
rc=$?
echo MEMWATCH_RC=$rc $(date -Is) >>$log
grep -aE "SUCCESS|FAILED|TERMINATED|l1_acc" run.log | tail -4 >>$log
grep -aE "wt_inv|wt_refill" run.log > watch-events.txt 2>/dev/null || true
python3 - <<'EOF_PARSE' >>$log 2>&1
from pathlib import Path
lines=Path("watch-events.txt").read_text(errors="ignore").splitlines()
print(f"MEMWATCH_COUNTS inv={sum('wt_inv' in x for x in lines)} refill={sum('wt_refill' in x for x in lines)} idx80={sum('idx=80' in x for x in lines)}")
print("MEMWATCH_FIRST_EVENTS")
for x in lines[:20]: print(x[:240])
print("MEMWATCH_LAST_EVENTS")
for x in lines[-20:]: print(x[:240])
EOF_PARSE
echo MEMWATCH_DONE $(date -Is) >>$log
EOF_WATCH
chmod +x /opt/testharness/runs/netboot15-noinval-memwatch.sh
nohup /opt/testharness/runs/netboot15-noinval-memwatch.sh >/opt/testharness/runs/netboot15-noinval-memwatch.nohup 2>&1 </dev/null & echo MEMWATCH_PID=$!
