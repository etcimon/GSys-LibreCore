nohup /opt/testharness/runs/netboot6-postbuild.sh >/opt/testharness/runs/netboot6-postbuild.nohup 2>&1 & echo POSTBUILD_PID=$!
sleep 1
ps -p $! -o pid,args || true
