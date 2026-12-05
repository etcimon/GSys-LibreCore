#!/usr/bin/env bash
set -u
export SSH_ASKPASS=$HOME/.ssh/askpass-th SSH_ASKPASS_REQUIRE=force DISPLAY=:0
eval $(ssh-agent -s) >/dev/null 2>&1
ssh-add ~/.ssh/id_ed25519 </dev/null >/dev/null 2>&1
while true; do
  if timeout 15 ssh -o BatchMode=yes ovh_calltorch "grep -aq 'BUILD OK' /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build/output/build-harness.log 2>/dev/null" 2>/dev/null; then
    echo "$(date -Is) netboot17 build complete; launching netboot18" >> /mnt/e/cva6/.devin-tmp/auto-netboot18.log
    cd /mnt/e/cva6 && nohup bash .devin-tmp/launch_netboot18_pcs_uploadonly.sh >.devin-tmp/netboot18_upload.log 2>&1 &
    echo "$(date -Is) launcher pid $!" >> /mnt/e/cva6/.devin-tmp/auto-netboot18.log
    break
  fi
  sleep 60
done
ssh-agent -k >/dev/null 2>&1
