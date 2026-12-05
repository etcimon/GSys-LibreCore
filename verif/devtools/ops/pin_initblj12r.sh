echo procs
ps auxww | grep -E 'hyp8-bootwitness-camref-openwrtinitblj12r-800|fw1cpu-openwrt-initblj12r' | grep -v grep | head -8 || true
WPID=$(ps auxww | awk '/hyp8-integ-poshead-camref2\/output\/model\/Variane_testharness/ && /fw1cpu-openwrt-initblj12r/ && !/awk/ {print $2; exit}')
echo witness_pid=$WPID
if [ -n "$WPID" ]; then taskset -pc 2,8 "$WPID" 2>/dev/null || true; fi
ls -l /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r-800/output 2>/dev/null | head
cat /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r-800/output/witness.json 2>/dev/null || true
