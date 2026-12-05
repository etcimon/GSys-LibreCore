base=/opt/testharness/runs/hyp8-net-netboot7-pgo-build
find $base -maxdepth 2 -type f -printf '%p %s\n' 2>/dev/null | head -30
echo RUNNER; cat $base/__th_py_runner__.py 2>/dev/null | tail -80
echo LOGS; for f in $base/*.log $base/output/*.log; do [ -f $f ] && echo ===$f && tail -50 $f; done
