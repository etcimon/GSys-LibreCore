kill 1367740 2>/dev/null || true
echo watcher_cleanup_rc=$?
ps -p 1367740 -o pid,stat,args 2>/dev/null || echo bopt4-exactness-watcher-stopped
