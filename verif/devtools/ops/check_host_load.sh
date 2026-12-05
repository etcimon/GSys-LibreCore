echo mem;free -h|head -3
echo load;cat /proc/loadavg
echo procs;ps -eo pid,stat,%cpu,rss,comm,args --sort=-%cpu | grep -E 'Variane|testharness' | head -12
