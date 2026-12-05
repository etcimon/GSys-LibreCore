echo BEFORE; ps -p 2352109,2395778,2416409,2510661,2510666 -o pid,etime,pcpu,args --no-headers 2>/dev/null | cut -c1-140
kill 2352109 2395778 2510661 2>/dev/null || true
sleep 1
echo AFTER; ps -p 2352109,2395778,2416409,2510661,2510666 -o pid,etime,pcpu,args --no-headers 2>/dev/null | cut -c1-140
uptime
