#!/usr/bin/env bash
# launch both A/B vgtop builds in parallel, -j4 each
mkdir -p /home/etcim/apu-out
nohup bash /mnt/e/cva6/.devin-tmp/build_vgtop_ab.sh prev     > /home/etcim/apu-out/build-prev.log     2>&1 &
echo "prev pid $!"
nohup bash /mnt/e/cva6/.devin-tmp/build_vgtop_ab.sh improved > /home/etcim/apu-out/build-improved.log 2>&1 &
echo "improved pid $!"
sleep 2
echo "--- early log tails ---"
tail -5 /home/etcim/apu-out/build-prev.log 2>/dev/null
tail -5 /home/etcim/apu-out/build-improved.log 2>/dev/null
