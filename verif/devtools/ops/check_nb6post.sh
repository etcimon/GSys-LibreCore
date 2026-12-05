pgrep -af 'netboot6-postbuild' || echo no-postbuild-process
cat /opt/testharness/runs/netboot6-postbuild.log 2>/dev/null || true
