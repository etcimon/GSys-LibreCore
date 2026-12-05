OUT=/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output
ls -l "$OUT/watch_exactness.py" 2>/dev/null || echo missing-script
if ! pgrep -f '^python3 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/watch_exactness.py$' >/dev/null 2>&1; then
 nohup python3 "$OUT/watch_exactness.py" > "$OUT/watch_exactness.out" 2>&1 < /dev/null & echo $! > "$OUT/watch_exactness.pid"
fi
echo exactwatch_pid=$(cat "$OUT/watch_exactness.pid" 2>/dev/null || echo none)
cat "$OUT/exactness.log" 2>/dev/null | tail -3 || true
