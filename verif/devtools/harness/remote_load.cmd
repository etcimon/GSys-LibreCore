echo '--- load/cpu ---'
nproc; uptime
echo '--- top testharness processes ---'
ps -eo pid,pcpu,etime,cmd --sort=-pcpu | grep -E 'Variane_testharness|verilator|cc1plus|netboot18' | grep -v grep | head -25
