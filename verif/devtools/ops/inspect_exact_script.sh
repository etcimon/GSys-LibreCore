sed -n '1,220p' /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/watch_exactness.py 2>/dev/null | grep -n -E 'PASS|TARGET|LIMIT|65|69|mismatch|maxcycle|reference|ref' | head -80
ls -l /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/watch_exactness.py
ps -o pid,stat,etime,args -p $(pgrep -f watch_exactness.py | tr '\n' ',' | sed 's/,$//') 2>/dev/null | head -8
