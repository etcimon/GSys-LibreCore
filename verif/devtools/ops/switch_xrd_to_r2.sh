set -x
# Capture the high-fidelity uncompressed control before parking it.
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitxrd64-800 >/tmp/ingest-xrd-park.out 2>&1
kill -STOP 1492471
kill -CONT 1434616
sleep 2
ps -o pid,stat,%cpu,psr,args -p 1492471,1434616 | cut -c1-180
# Replace reduced-rate ingestion membership: park xrd, add resumed r2.
sed -i 's/hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800/hyp8-bootwitness-camref-openwrtinitblj12r2-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800/' /tmp/auto-ingest-active.sh
kill 1759995 2>/dev/null || true
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 &
echo new_autoingest=$!
grep 'for tag' /tmp/auto-ingest-active.sh
