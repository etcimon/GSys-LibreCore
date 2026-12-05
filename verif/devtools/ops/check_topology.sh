for c in 0 1 2 3 4 5 6 7 8 9 10 11; do echo -n cpu$c:; cat /sys/devices/system/cpu/cpu$c/topology/thread_siblings_list 2>/dev/null; done
lscpu -e=CPU,CORE,SOCKET,NODE,ONLINE 2>/dev/null | head -20
