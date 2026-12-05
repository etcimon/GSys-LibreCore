#!/bin/bash
set -u
watchlog=/opt/testharness/runs/netboot39-rvficpl-postfinal.log
log=/opt/testharness/runs/netprobe7-afterwatch.log
echo NETPROBE7_WAIT_START $(date -Is) >>$log
for i in $(seq 1 360); do
  grep -aq '^FINAL_DONE' $watchlog 2>/dev/null && break
  sleep 10
done
if ! grep -aq '^FINAL_DONE' $watchlog 2>/dev/null; then echo NETPROBE7_NO_WITNESS_DONE $(date -Is) >>$log; exit 1; fi
if grep -aEq '^RUN_RC_.*=([1-9][0-9]*)' $watchlog 2>/dev/null; then echo NETPROBE7_WITNESS_FAIL $(date -Is) >>$log; exit 1; fi
base=/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output
export TAG=hyp8-net-netprobe7-rvficpl
export MODEL=$base/model/Variane_testharness
export FW=/opt/testharness/runs/hyp8-net-netprobe6-fastfw/fw_payload.elf
export MAX_CYCLES=150000000
bash $base/source/verif/net/launch_netprobe.sh >>$log 2>&1
echo NETPROBE7_LAUNCH_RC=$? $(date -Is) >>$log
