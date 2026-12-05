free -g
ps -eo pid,stat,rss,pcpu,args --sort=-rss | head -12
