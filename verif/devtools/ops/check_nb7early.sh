base=/opt/testharness/runs/hyp8-net-netboot7-pgo-build/output
echo files; ls -l $base/lint-scalar.log $base/lint-smt2.log 2>/dev/null
echo errors; grep -a "%Error" $base/lint-scalar.log 2>/dev/null | head -10
echo tail; tail -5 $base/lint-scalar.log 2>/dev/null
