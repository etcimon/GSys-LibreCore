echo pgrep-any; pgrep -af 'postpass_capacity_watch.py' || true
echo pgrep-exact; pgrep -af '^python3 /tmp/postpass_capacity_watch.py' || true
if ! pgrep -f '^python3 /tmp/postpass_capacity_watch.py' >/dev/null; then nohup python3 /tmp/postpass_capacity_watch.py >/tmp/postpass_capacity_watch.out 2>&1 </dev/null & echo launched=$!; fi
sleep 1
echo after; pgrep -af '^python3 /tmp/postpass_capacity_watch.py' || true
echo log; tail -5 /opt/testharness/runs/postpass-capacity-watch.log 2>/dev/null || true
echo out; tail -5 /tmp/postpass_capacity_watch.out 2>/dev/null || true
