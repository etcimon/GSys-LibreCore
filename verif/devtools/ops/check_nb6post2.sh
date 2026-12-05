ps -eo pid,etime,args | grep '/opt/testharness/runs/netboot6-postbuild.sh' | grep -v grep || echo no-postbuild-process
ls -l /opt/testharness/runs/netboot6-postbuild.log /opt/testharness/runs/netboot6-postbuild.nohup 2>&1 || true
