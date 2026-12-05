#!/bin/bash
set -u
log=/opt/testharness/runs/netboot32-chain.log
echo CHAIN_START $(date -Is) >>$log
for i in $(seq 1 720); do
  if grep -aq 'BUILD OK' /opt/testharness/runs/hyp8-net-netboot31-usedctr-pgo-build/output/build-harness.log 2>/dev/null; then break; fi
  sleep 10
done
if ! grep -aq 'BUILD OK' /opt/testharness/runs/hyp8-net-netboot31-usedctr-pgo-build/output/build-harness.log 2>/dev/null; then echo NETBOOT31_NO_BUILD $(date -Is) >>$log; exit 1; fi
echo NETBOOT31_DONE_LAUNCH32 $(date -Is) >>$log
cd /mnt/e/cva6
nohup bash .devin-tmp/launch_netboot32_usedctr_noinval_uploadonly.sh >/opt/testharness/runs/netboot32-launch-nohup.log 2>&1 &
echo NETBOOT32_LAUNCH_PID=$! $(date -Is) >>$log
