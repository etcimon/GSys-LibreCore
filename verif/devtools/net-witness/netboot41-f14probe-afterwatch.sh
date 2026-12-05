#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output
log=/opt/testharness/runs/netprobe8-f14trace-afterwatch.log
echo F14PROBE_WAIT_START $(date -Is) >>$log
for i in $(seq 1 720); do
  grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null && test -x $base/model/Variane_testharness && break
  sleep 10
done
if ! grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null || ! test -x $base/model/Variane_testharness; then echo F14PROBE_NO_MODEL $(date -Is) >>$log; exit 1; fi
export TAG=hyp8-net-netprobe8-f14trace
export MODEL=$base/model/Variane_testharness
export FW=/opt/testharness/runs/hyp8-net-netprobe6-fastfw/fw_payload.elf
export MAX_CYCLES=45000000
export EXTRA_ARGS='+rvfi_f14_trace +trace_from=38670000 +trace_to=38699000'
bash $base/source/verif/net/launch_netprobe.sh >>$log 2>&1
echo F14PROBE_LAUNCH_RC=$? $(date -Is) >>$log
