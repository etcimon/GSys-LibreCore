ps -eo pid,etime,pcpu,pmem,rss,args | grep -E 'Variane_testharness .*localmc-stage' | grep -v grep || true
