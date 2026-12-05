f=/opt/testharness/runs/hyp8-net-netboot10-netprobe/output/run-hyp8.log
ls -l "$f"
echo key evidence
grep -aE 'random MAC|virtio|eth0|login:|Kernel panic|Oops|BUG:' "$f" | tail -30 || true
echo progress
grep -aE '\[smt-progress\]|\[cyc' "$f" | tail -8 || true
echo tail
tail -10 "$f" | tr -d '\000' | tail -10
