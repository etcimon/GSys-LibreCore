ps -eo pid,stat,etime,%cpu,psr,args|grep Variane_testharness|grep -v grep
for p in $(pgrep -f 'openwrt-initblj12r2|fw1cpu-openwrt-initblj12r2' | head -5); do echo PID$p; taskset -pc $p 2>/dev/null; done
