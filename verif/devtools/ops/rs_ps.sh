ps -eo pid,ppid,lstart,etimes,pcpu,args | grep -E "Variane_testharness" | grep -v grep | cut -c1-330
echo "--- parents ---"
for p in $(pgrep -f "Variane_testharness .*tohost"); do pp=$(ps -o ppid= -p $p | tr -d ' '); echo "pid=$p cwd=$(readlink /proc/$p/cwd) ppid=$pp :: $(tr '\0' ' ' < /proc/$pp/cmdline 2>/dev/null | cut -c1-200)"; gp=$(ps -o ppid= -p $pp 2>/dev/null | tr -d ' '); [ -n "$gp" ] && echo "   gp=$gp :: $(tr '\0' ' ' < /proc/$gp/cmdline 2>/dev/null | cut -c1-200)"; done
echo "--- bootprobe ---"
ls -la /opt/testharness/runs/hyp8-bootprobe-xbar-t1/output/ 2>/dev/null | head; tail -c 600 /opt/testharness/runs/hyp8-bootprobe-xbar-t1/output/run_hyp8_witness.log 2>/dev/null
