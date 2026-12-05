set -x
# Preserve r2 state but prioritize the much further-advanced direct-shell control.
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitblj12r2-800 >/tmp/ingest-r2-park.out 2>&1
kill -STOP 1434616
taskset -pc 2,5 1178074
kill -CONT 1178074
sleep 2
ps -o pid,stat,%cpu,psr,args -p 1178074,1434616 | cut -c1-180
sed -i 's/hyp8-bootwitness-camref-openwrtinitblj12r2-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800/hyp8-bootwitness-camref-openwrtblshzmini64-500 hyp8-bootwitness-camref-openwrtinitxrdl7-800/' /tmp/auto-ingest-active.sh
kill 1829838 2>/dev/null || true
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 &
echo new_autoingest=$!
grep 'for tag' /tmp/auto-ingest-active.sh
