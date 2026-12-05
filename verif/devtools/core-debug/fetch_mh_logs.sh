for d in /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/mh-oracle-peer-b /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/mh-dual-active; do
 echo ==$d
 ls -la "$d" 2>/dev/null | head -30
 for f in run.log output.log sim.log boot.log uart.txt results.json; do
   [ -f "$d/$f" ] && { echo --$f; tail -80 "$d/$f"; }
 done
done
echo TOPFILES
find /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output -maxdepth 2 -type f 2>/dev/null | head -80
