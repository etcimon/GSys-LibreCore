r=/opt/testharness/runs/hyp8-net-netboot22s-gbxtrain-pgo-build/output
echo BUILDLOG
if test -f "$r/build-harness.log"; then tail -30 "$r/build-harness.log"; else echo no-build-log; fi
echo LINT
for f in "$r/lint-scalar.log" "$r/lint-smt2.log"; do test -f "$f" && echo "$f errors=$(grep -ac '%Error' "$f")"; done
echo PROCS
pgrep -af 'hyp8-net-netboot22s-gbxtrain' | head -8 || true
