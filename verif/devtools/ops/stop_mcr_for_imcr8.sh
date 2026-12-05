kill -TERM 1869037 2>/dev/null || true
sleep 2
ps -o pid,stat,args -p 1869037 2>/dev/null || echo mcr_stopped
