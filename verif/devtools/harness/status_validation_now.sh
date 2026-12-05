echo ===integrations
for t in hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do
 echo ---$t
 ps -eo pid,stat,etime,pcpu,args | grep "$t" | grep -v grep | head -6
 ls -l /opt/testharness/runs/$t/output/results.json /opt/testharness/runs/$t/output/model/Variane_testharness 2>/dev/null || true
 tail -6 /opt/testharness/runs/$t/output/build.log 2>/dev/null | sed 's/^/  /'
done
echo ===witnesses
ps -eo pid,stat,etime,pcpu,args | grep '/output/model/Variane_testharness' | grep -v grep | grep -v 'max-cycles=2000000' | sed -E 's/(.{220}).*/\1/' | head -12
echo ===watchers
ps -eo pid,stat,etime,args | grep watch_launch.py | grep -v grep
for w in /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/watch.log; do echo ---$w; cat "$w" 2>/dev/null || true; done
echo ===load
uptime
