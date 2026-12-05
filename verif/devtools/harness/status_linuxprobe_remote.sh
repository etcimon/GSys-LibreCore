echo PROCS
pgrep -af 'netprobe|linux|Variane' | head -20 || true
echo LOGS
for f in /opt/testharness/runs/*netprobe*/output/run.log /opt/testharness/runs/*netprobe*/*.log; do
  test -f "$f" || continue
  echo "--- $f"
  ls -l "$f"
  grep -aE 'random MAC|virtio|eth0|login|Kernel panic|Oops|BUG:' "$f" | tail -12 || true
  tail -3 "$f" | tr -d '\000'
done
