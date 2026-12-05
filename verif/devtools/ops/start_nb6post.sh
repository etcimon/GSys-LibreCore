if ! pgrep -f '[n]etboot6-postbuild.sh' >/dev/null; then
  nohup /opt/testharness/runs/netboot6-postbuild.sh >/opt/testharness/runs/netboot6-postbuild.nohup 2>&1 & echo POSTBUILD_PID=$!
else
  echo ALREADY_RUNNING
fi
