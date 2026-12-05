ps -o pid,lstart,etime,%cpu,args -p 1440243 2>/dev/null || pgrep -af 'storamic-bopt5/output/model/Variane' | head -3
stat -c '%y %n' /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/bopt5.r1.log /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/state.txt 2>/dev/null
