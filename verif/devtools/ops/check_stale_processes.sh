echo watchers
ps auxww | grep -E 'watch_launch|storamicbopt4|storamicbopt2500|openwrtblshzmini64' | grep -v grep | head -30 || true
echo stopped
ps -o pid,stat,etime,args -e | awk '$2 ~ /T/ && /Variane_testharness/' | head -20
echo load
uptime
