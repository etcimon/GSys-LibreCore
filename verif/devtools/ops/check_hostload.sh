uptime
nproc
ps -eo pid,etime,pcpu,args --sort=-pcpu | grep -E 'Variane_testharness|verilator|cc1plus' | grep -v grep | head -20
