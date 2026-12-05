kill -TERM 1882621 2>/dev/null || true
sleep 2
ps -o pid,stat,args -p 1882621 2>/dev/null || echo imcr8_stopped
