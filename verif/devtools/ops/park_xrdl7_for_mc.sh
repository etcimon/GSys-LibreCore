set -x
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitxrdl7-800 >/tmp/ingest-xrdl7-park.out 2>&1 || true
tail -5 /tmp/ingest-xrdl7-park.out 2>/dev/null
kill -STOP 1569250
sleep 1
ps -o pid,stat,%cpu,psr,args -p 1569250 | cut -c1-170
