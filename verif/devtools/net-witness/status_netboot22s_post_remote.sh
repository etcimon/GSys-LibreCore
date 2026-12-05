echo POST
tail -80 /opt/testharness/runs/netboot22s-gbxtrain-postfinal.log 2>/dev/null || echo no-postfinal
echo PROCS
pgrep -af 'netboot22s-gbxtrain' | head -10 || true
