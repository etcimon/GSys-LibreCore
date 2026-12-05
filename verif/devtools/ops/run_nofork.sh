#!/usr/bin/env bash
# wait for nofork build binary then measure full ue_* arm
BIN=/home/etcim/apu-out/vgtop-nofork/sim/tb_g6lc_apu_vgtop
for i in $(seq 1 240); do
  if [ -x "$BIN" ]; then break; fi
  sleep 10
done
if [ ! -x "$BIN" ]; then echo "BUILD TIMEOUT"; exit 1; fi
echo "binary ready, measuring"
bash /mnt/e/cva6/.devin-tmp/arm_measure3.sh nofork /mnt/e/cva6/.devin-tmp/sessions.txt
