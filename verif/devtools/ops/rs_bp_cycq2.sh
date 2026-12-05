echo "=== bootprobe cycq2 ==="
L=/opt/testharness/runs/hyp8-bootprobe-cycq2-t1/output/run-hyp8.log
if [ -f "$L" ]; then
  grep -E "^\[cycprog\].*gen_core\[0\]" "$L" | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -25
  grep -E "SUCCESS|FAILED|OpenSBI|Platform Name|Boot HART|\[hang\] cyc=.*gen_core\[0\]" "$L" | head -8 | cut -c1-180
else
  echo "(no log yet)"
fi
echo "=== mini_l2_hot_scan ==="
f=/opt/testharness/runs/mc-cycq2-l2hot-t1/output/mini_l2_hot_scan.log
grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -4
grep -E "SUCCESS|FAILED|mc_verdict|mc_cache\]" $f | tail -4 | cut -c1-260
