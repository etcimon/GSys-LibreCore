mkdir -p /tmp/stq2exact
cp /tmp/incoming/exact_watch_stq2.py /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact_watch.py
chmod +x /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact_watch.py
nohup /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact_watch.py >/dev/null 2>&1 & echo exactpid=$!
sleep 1; pgrep -af exact_watch.py
