date -u '+utc %F %T'
for t in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200 hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800; do echo ===$t; grep -a '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null|tail -1; tail -3 /opt/testharness/runs/$t/output/exact-watch.log 2>/dev/null; grep -a -E 'Active region|%Error|Kernel panic|Oops|BUG:' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null|tail -2; done
echo procs; ps -o pid,stat,pcpu,etime,cmd -p 1940854,1956262,216539,1904683,1998181,2013045,2013053 2>/dev/null
echo canonuart; tail -c 1000 /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/uart.txt|tr '\r' '\n'|tail -8
