echo procs; pgrep -af 'exact_watch.py' || echo none
echo file; ls -l /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact_watch.py
echo manual; python3 /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact_watch.py >/tmp/exact2manual.out 2>/tmp/exact2manual.err & mp=$!; sleep 2; echo mp=$mp; cat /tmp/exact2manual.err 2>/dev/null; ps -p $mp -o pid,stat,args 2>/dev/null | cut -c1-120; kill $mp 2>/dev/null || true
echo exactlog; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact-watch.log 2>/dev/null || echo none
