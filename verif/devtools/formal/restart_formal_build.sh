kill 1769831 1770621 1770622 2>/dev/null
pkill -P 1770622 2>/dev/null || true
sleep 1
nohup env FORMAL_INSTALL_DIR=/opt/testharness/toolchains/formal FORMAL_BUILD_DIR=$HOME/.cache/g6lc-formal FORMAL_YOSYS_SRC=$HOME/.cache/g6lc-formal/yosys FORMAL_SKIP_DEPS=1 NUM_JOBS=8 bash /opt/testharness/repo/build-platform/scripts/install-formal.sh >> /opt/testharness/runs/formal-provision-manual/build.log 2>&1 < /dev/null & echo PID:$!
sleep 2
ps aux | grep -E 'install-formal|cmake --build|ninja -j|cc1plus' | grep -v grep | head -8
