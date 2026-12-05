#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot45-f14storeop-pgo-build/output
watchlog=/opt/testharness/runs/hyp8-net-netboot45-f14storeop-pgo-build-witnesses.log
log=/opt/testharness/runs/netprobe9-f14storeop-afterwatch.log
echo NETPROBE9_WAIT_START $(date -Is) >>$log
for i in $(seq 1 720); do
  grep -aq '^WITNESS_PASS' $watchlog 2>/dev/null && break
  grep -aq '^WITNESS_FAILED\|^NO_FINAL_MODEL\|^WITNESS_BUILD_FAILED' $watchlog 2>/dev/null && { echo NETPROBE9_WITNESS_FAIL $(date -Is) >>$log; exit 1; }
  sleep 10
done
if ! grep -aq '^WITNESS_PASS' $watchlog 2>/dev/null; then echo NETPROBE9_NO_WITNESS_PASS $(date -Is) >>$log; exit 1; fi
export TAG=hyp8-net-netprobe9-f14storeop
export MODEL=$base/model/Variane_testharness
export FW=/opt/testharness/runs/hyp8-net-netprobe6-fastfw/fw_payload.elf
export MAX_CYCLES=150000000
export EXTRA_ARGS='+rvfi_f14_trace +trace_from=38670000 +trace_to=38699000'
bash $base/source/verif/net/launch_netprobe.sh >>$log 2>&1
rc=$?
echo NETPROBE9_LAUNCH_RC=$rc $(date -Is) >>$log
exit $rc
