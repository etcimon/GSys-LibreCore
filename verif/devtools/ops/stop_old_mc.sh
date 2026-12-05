kill -TERM 1858710 2>/dev/null || true
sleep 2
ps -o pid,stat,args -p 1858710 2>/dev/null || echo old_mc_stopped
