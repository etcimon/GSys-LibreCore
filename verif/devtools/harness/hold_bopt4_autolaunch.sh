WPID=$(cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt4-2500/output/watch.pid 2>/dev/null || true)
echo watcher=$WPID
kill $WPID 2>/dev/null || true
sleep 1
ps -p $WPID 2>/dev/null || echo watcher-stopped
