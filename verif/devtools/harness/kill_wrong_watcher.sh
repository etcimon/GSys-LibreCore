kill 1934984 2>/dev/null || true
sleep 1
ps -eo pid,stat,args | grep 'stqloopfix.*mini64-200/output/watch_launch.py' | grep -v grep
