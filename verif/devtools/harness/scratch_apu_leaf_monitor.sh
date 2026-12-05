#!/usr/bin/env bash
# Auto-discovering remote apu-leaf monitor: each poll lists apu-leaf-* run dirs
# touched in the last 12h and reports RC=<n> once rc.txt lands, else RUNNING.
# Catches CTS-1 and any future launch without hardcoded tags.
set -u
cd /mnt/e/cva6
seen_done=""
i=0
while true; do
  i=$((i+1))
  # remote: find run dirs modified in last 12h, report rc status
  out=$(python3 verif/regress/remote/testharness_proxy.py shell --allow-overlap --no-hang -- \
    'find /opt/testharness/runs -maxdepth 1 -type d -name "apu-leaf-*" -mmin -720 | while read d; do t=$(basename "$d"); if [ -f "$d/rc.txt" ]; then echo "$t DONE rc=$(cat $d/rc.txt)"; else echo "$t RUNNING"; fi; done' \
    2>/dev/null | grep -E 'DONE|RUNNING')
  # report only runs still RUNNING, plus DONE runs not seen before
  newdone=$(echo "$out" | grep ' DONE ' | awk '{print $1}' | while read t; do case " $seen_done " in *" $t "*) ;; *) echo "$t";; esac; done)
  running=$(echo "$out" | grep -c ' RUNNING' || true)
  echo "[$(date +%H:%M:%S)] poll $i  running=$running"
  echo "$out" | grep ' RUNNING' | sed 's/^/    /'
  [ -n "$newdone" ] && echo "$newdone" | sed 's/^/    NEW_DONE /'
  seen_done="$seen_done $(echo "$newdone" | tr '\n' ' ')"
  if [ "$running" -eq 0 ]; then echo "ALL_DONE"; break; fi
  sleep 300
done
