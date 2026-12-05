echo ===integ2
ps -eo pid,stat,etime,args | grep 'hyp8-integ-poshead-camref2-stqloopfix2' | grep -v grep | head -8
ls -ld /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2 /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output 2>/dev/null || true
echo ===topo
lscpu -e=CPU,CORE,SOCKET,NODE,ONLINE 2>/dev/null | head -30
echo ===siblings
for c in 0 1 2 3 4 5 6 7 8 9 10 11; do printf "$c:"; cat /sys/devices/system/cpu/cpu$c/topology/thread_siblings_list 2>/dev/null || echo na; done
echo ===first training
ps -eo pid,stat,etime,pcpu,args | grep 'hyp8-integ-poshead-camref2-stqloopfix/output/model/Variane' | grep -v grep | head -3
