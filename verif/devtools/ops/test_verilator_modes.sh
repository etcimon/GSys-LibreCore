V=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
echo direct; $V/bin/verilator_bin --version 2>&1 | head -2; echo rc=$?
echo unset; env -u VERILATOR_ROOT $V/bin/verilator --version 2>&1 | head -2; echo rc=$?
echo rootruntime; VERILATOR_ROOT=$V/runtime $V/bin/verilator --version 2>&1 | head -2; echo rc=$?
