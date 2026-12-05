d=/opt/testharness/runs/hyp8-pipefix-aggregate-t1/output
ls -la $d 2>/dev/null | head -15
for f in lint-scalar.log lint-smt2.log; do
  [ -f "$d/$f" ] && echo "$f: err=$(grep -c "%Error" "$d/$f" || true) lines=$(wc -l < "$d/$f")"
done
[ -f "$d/build-harness.log" ] && tail -8 "$d/build-harness.log" | cut -c1-180
