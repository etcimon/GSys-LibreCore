for p in 1178074 1434616 1492471 1569250; do echo -n "$p ";taskset -pc $p 2>/dev/null|tail -1; done
