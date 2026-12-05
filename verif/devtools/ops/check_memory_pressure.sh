free -g
ps -o pid,stat,rss,vsz,args -p 1178074,1299106,216539,1342810,1434616 2>/dev/null
swapon --show 2>/dev/null || true
