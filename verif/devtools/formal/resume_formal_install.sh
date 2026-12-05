nohup env FORMAL_INSTALL_DIR=/opt/testharness/toolchains/formal FORMAL_BUILD_DIR=$HOME/.cache/g6lc-formal FORMAL_YOSYS_SRC=$HOME/.cache/g6lc-formal/yosys FORMAL_SKIP_DEPS=1 NUM_JOBS=8 bash /opt/testharness/repo/build-platform/scripts/install-formal.sh >> /opt/testharness/runs/formal-provision-manual/build.log 2>&1 < /dev/null & echo PID:$!
sleep 5
tail -25 /opt/testharness/runs/formal-provision-manual/build.log
ps aux | grep -E 'install-formal|cmake --build|make -C' | grep -v grep | head -8
