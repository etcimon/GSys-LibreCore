#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot46-fastprobe-pgo-build/output
log=/opt/testharness/runs/netprobe10-fastprobe-afterwatch.log
echo NETPROBE10_WAIT_START $(date -Is) >>$log
for i in $(seq 1 720); do
  grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null && test -x $base/model/Variane_testharness && break
  sleep 10
done
if ! grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null || ! test -x $base/model/Variane_testharness; then echo NETPROBE10_NO_MODEL $(date -Is) >>$log; exit 1; fi
export TAG=hyp8-net-netprobe10-fastprobe
export MODEL=$base/model/Variane_testharness
export FW=/opt/testharness/runs/hyp8-net-netprobe-packetfw/fw_payload.elf
export MAX_CYCLES=150000000
export EXTRA_ARGS=''
bash $base/source/verif/net/launch_netprobe.sh >>$log 2>&1
rc=$?
echo NETPROBE10_LAUNCH_RC=$rc $(date -Is) >>$log
exit $rc
