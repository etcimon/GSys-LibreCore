for p in 216539 1178074 1299106 1434616 1461096 1492471 1569250; do echo -n "$p ";taskset -pc $p 2>/dev/null|tail -1; done
echo topo;for c in 0 1 2 3 4 5 6 7 8 9 10 11; do printf "$c:";cat /sys/devices/system/cpu/cpu$c/topology/thread_siblings_list 2>/dev/null;done
