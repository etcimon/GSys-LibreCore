ps -o pid,user,group,comm,args -p 1569250
ls -l /proc/1569250/mem /proc/1569250/task 2>&1|head
cat /proc/1569250/status|grep -E 'Uid|Gid|Dumpable'
