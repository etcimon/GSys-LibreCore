echo POST; ps -eo pid,etime,args | grep '/opt/testharness/runs/netboot6-postbuild.sh' | grep -v grep || echo no-postbuild; cat /opt/testharness/runs/netboot6-postbuild.log 2>/dev/null || true
echo BUILD; ls -la /opt/testharness/runs/hyp8-net-netboot6-pgo-build/output 2>/dev/null | head -10 || echo no-output; ps -eo pid,etime,args | grep 'hyp8-net-netboot6-pgo-build' | grep -v grep | head -5
