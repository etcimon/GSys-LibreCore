taskset -pc 8-9 1302240 2>&1 || true
ps -o pid,psr,stat,pcpu,cmd -p 1302240 2>/dev/null || true
